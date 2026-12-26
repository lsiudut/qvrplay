//! Optional, local YOLO detection. The Qt worker serializes all access across
//! cameras. No runtime, model or camera frame is loaded at process startup.
use crate::{emit, trace};
use ort::{
    session::Session,
    value::{TensorElementType, TensorRef},
};
use serde::Serialize;
use serde_json::json;
use std::{
    ffi::{CStr, c_char, c_void},
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
};

const RUNTIME: &str = "Cannot initialize ONNX Runtime. See terminal output for details.";
#[cfg(windows)]
const LOAD: &str = "Cannot load ONNX Runtime. Extract the full Windows ZIP and install the Microsoft Visual C++ x64 Redistributable.";
#[cfg(not(windows))]
const LOAD: &str = "Cannot load ONNX Runtime 1.20+. See terminal output for details.";
const MODEL: &str = "Cannot open the YOLO model. Check the file in Settings.";
const FORMAT: &str = "Unsupported model. Choose a YOLO detection model exported as FP32 ONNX.";
const FRAME: &str = "YOLO could not read this video frame.";
const RUN: &str = "YOLO inference failed. Check the model and ONNX Runtime.";
type Result<T> = std::result::Result<T, &'static str>;

#[cfg(target_os = "linux")]
pub(crate) mod migraphx;

struct Active {
    cpu: Detector,
    requested: bool,
    #[cfg(target_os = "linux")]
    worker: Option<migraphx::Worker>,
}

impl Active {
    fn open(path: &str, requested: bool) -> Result<Self> {
        let cpu = Detector::open(path)?;
        #[cfg(target_os = "linux")]
        let worker = if requested {
            migraphx::Worker::start(path)
                .inspect_err(|e| eprintln!("MIGraphX startup: {e}"))
                .ok()
        } else {
            None
        };
        Ok(Self {
            cpu,
            requested,
            #[cfg(target_os = "linux")]
            worker,
        })
    }

    fn infer(
        &mut self,
        width: i32,
        height: i32,
        threshold: f32,
        filter: &str,
    ) -> Result<(Vec<Detection>, &'static str)> {
        let image = Letterbox::new(self.cpu.size, width, height)?;
        let stride = image.stride();
        #[cfg(target_os = "linux")]
        if let Some(worker) = &mut self.worker {
            match worker.infer(
                &self.cpu.rgb[..stride * image.h],
                width,
                height,
                threshold,
                filter,
            ) {
                Ok(Some(boxes)) => return Ok((boxes, "MIGraphX")),
                Ok(None) => {
                    return self
                        .cpu
                        .run(image, stride, threshold, filter)
                        .map(|boxes| (boxes, "warming"));
                }
                Err(error) => {
                    eprintln!("MIGraphX worker unavailable, using CPU: {error}");
                    trace!("MIGraphX worker failed, using CPU");
                    self.worker = None;
                }
            }
        }
        let backend = if self.requested { "fallback" } else { "CPU" };
        self.cpu
            .run(image, stride, threshold, filter)
            .map(|boxes| (boxes, backend))
    }
}

static DETECTOR: Mutex<Option<Active>> = Mutex::new(None);

unsafe extern "C" {
    fn sample_rgb(frame: *mut c_void, rgb: *mut u8, width: i32, height: i32, stride: i32) -> bool;
}

#[unsafe(no_mangle)]
extern "C" fn release_detector() {
    *DETECTOR.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

#[unsafe(no_mangle)]
extern "C" fn detect_objects(
    job: i32,
    model: *const c_char,
    classes: *const c_char,
    confidence: i32,
    hardware: bool,
    frame: *mut c_void,
    width: i32,
    height: i32,
) {
    let result = std::panic::catch_unwind(|| {
        // All pointers belong to the calling worker for the duration of this call.
        let filter = unsafe { CStr::from_ptr(classes) }
            .to_str()
            .map_err(|_| RUN)?;
        let path = unsafe { CStr::from_ptr(model) }
            .to_str()
            .map_err(|_| MODEL)?;
        let mut cache = DETECTOR.lock().unwrap_or_else(|e| e.into_inner());
        if cache
            .as_ref()
            .is_none_or(|d| d.cpu.path != path || d.requested != hardware)
        {
            *cache = None;
            *cache = Some(Active::open(path, hardware)?);
        }
        let active = cache.as_mut().unwrap();
        let detector = &mut active.cpu;
        let image = Letterbox::new(detector.size, width, height)?;
        let stride = image.stride();
        detector.rgb.resize(stride * image.h + 64, 0);
        if !unsafe {
            sample_rgb(
                frame,
                detector.rgb.as_mut_ptr(),
                image.w as i32,
                image.h as i32,
                stride as i32,
            )
        } {
            return Err(FRAME);
        }
        let start = std::time::Instant::now();
        let (boxes, backend) = active.infer(width, height, confidence as f32 / 100., filter)?;
        Ok((boxes, backend, start.elapsed().as_millis()))
    })
    .unwrap_or(Err(RUN));
    match result {
        Ok((boxes, backend, ms)) => {
            trace!("YOLO backend={backend} ms={ms}");
            emit(json!({"type":"detections","job":job,"boxes":boxes,"provider":backend,"ms":ms}));
        }
        Err(error) => {
            trace!("detection failed: {error}");
            emit(json!({"type":"detections","job":job,"error":error,"frameError":error==FRAME}));
        }
    }
}

fn runtime(gpu: bool) -> Result<&'static ort::environment::Environment> {
    // ORT permits one environment per process. Keep that small handle alive
    // when the last feed releases its session. Failed loads remain retryable.
    static ENV: OnceLock<ort::environment::Environment> = OnceLock::new();
    if let Some(env) = ENV.get() {
        return Ok(env);
    }
    // A custom export may be checked while another camera starts inference.
    static INIT: Mutex<()> = Mutex::new(());
    let _guard = INIT.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(env) = ENV.get() {
        return Ok(env);
    }
    let env = create_environment(gpu)?;
    Ok(ENV.get_or_init(|| env))
}

fn create_environment(gpu: bool) -> Result<ort::environment::Environment> {
    let builder = load_runtime(gpu)?;
    trace!("ONNX Runtime creating environment");
    builder.with_telemetry(false).build().map_err(runtime_error)
}

#[cfg(windows)]
pub fn check_runtime() -> Result<()> {
    // This one-shot probe can release ORT before Windows begins DLL teardown.
    trace!("ONNX Runtime loading DLL");
    let env = create_environment(false)?;
    trace!("ONNX Runtime creating session builder");
    let builder = Session::builder(&env).map_err(runtime_error)?;
    trace!("ONNX Runtime session builder ready");
    drop(builder);
    drop(env);
    trace!("ONNX Runtime check complete");
    Ok(())
}

fn runtime_error(error: impl std::fmt::Display) -> &'static str {
    eprintln!("ONNX Runtime initialization failed: {error}");
    RUNTIME
}

fn load_runtime(_gpu: bool) -> Result<ort::environment::EnvironmentBuilder> {
    let absolute = |name| {
        std::env::var_os(name)
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
    };
    #[cfg(windows)]
    let default = std::env::current_exe()
        .map_err(runtime_error)?
        .with_file_name("onnxruntime.dll");
    #[cfg(not(windows))]
    let default = PathBuf::from("libonnxruntime.so");

    // A successful init_from pins the library process-wide. Only retry
    // loader failures, never mix providers after environment creation.
    let candidates = [
        ("override", absolute("ORT_DYLIB_PATH")),
        #[cfg(target_os = "linux")]
        ("bundled", absolute("QVRPLAY_BUNDLED_ORT").filter(|_| !_gpu)),
        // ort checks the executable directory before the system loader. Prefer
        // the system SONAME in the worker even if a CPU .so sits beside us.
        #[cfg(target_os = "linux")]
        ("system", _gpu.then(|| PathBuf::from("libonnxruntime.so.1"))),
        ("default", Some(default)),
    ];
    for (source, path) in candidates {
        let Some(path) = path else { continue };
        match ort::init_from(&path) {
            Ok(builder) => {
                trace!("ONNX Runtime loaded source={source}");
                return Ok(builder);
            }
            Err(error) => {
                // Loader errors may include local paths. Keep them out of shared logs.
                if let ort::LoadDynamicError::Dlopen { error: loader, .. } = &error
                    && let Some(reason) = std::error::Error::source(loader)
                {
                    eprintln!("ONNX Runtime ({source}): {error}: {reason}");
                    // libloading's WindowsError contains only the OS error code.
                    #[cfg(windows)]
                    trace!(
                        "ONNX Runtime source={source} dll_present={} Windows error={reason:?}",
                        path.is_file()
                    );
                } else {
                    eprintln!("ONNX Runtime ({source}): {error}");
                }
                trace!("ONNX Runtime load failed source={source}");
            }
        }
    }
    Err(LOAD)
}

pub fn check_export(path: &Path, size: usize) -> Result<()> {
    let detector = Detector::open(path.to_str().ok_or(MODEL)?)?;
    if detector.size != [size, size] || detector.labels.len() != 80 {
        return Err(FORMAT);
    }
    Ok(())
}

struct Detector {
    path: String,
    session: Session,
    size: [usize; 2],
    labels: Vec<String>,
    rgb: Vec<u8>,
    input: Vec<f32>,
}

impl Detector {
    fn open(path: &str) -> Result<Self> {
        Self::open_with(path, false)
    }

    fn open_with(path: &str, gpu: bool) -> Result<Self> {
        if !Path::new(path).is_file() {
            return Err(MODEL);
        }
        let mut builder = Session::builder(runtime(gpu)?)
            .map_err(runtime_error)?
            .with_intra_threads(2)
            .map_err(runtime_error)?
            .with_intra_op_spinning(false)
            .map_err(runtime_error)?;
        #[cfg(target_os = "linux")]
        if gpu {
            use ort::ep::{ExecutionProvider, MIGraphX};
            if !MIGraphX::is_available().map_err(runtime_error)? {
                return Err("MIGraphX unavailable");
            }
            MIGraphX::default()
                .register(&mut builder)
                .map_err(runtime_error)?;
            if let Err(error) = migraphx::configure_wait() {
                eprintln!("MIGraphX wait mode: {error}");
            }
        }
        #[cfg(test)]
        if gpu && std::env::var_os("QVRPLAY_PROFILE_GPU").is_some() {
            builder = builder
                .with_profiling("gpu-profile")
                .map_err(runtime_error)?;
        }
        let session = builder.commit_from_file(path).map_err(|error| {
            if gpu {
                eprintln!("MIGraphX session: {error}");
            }
            MODEL
        })?;
        if session.inputs().len() != 1 || session.outputs().len() != 1 {
            return Err(FORMAT);
        }
        let input = session.inputs()[0].dtype();
        if input.tensor_type() != Some(TensorElementType::Float32) {
            return Err(FORMAT);
        }
        let &[1 | -1, 3, h, w] = &input.tensor_shape().ok_or(FORMAT)?[..] else {
            return Err(FORMAT);
        };
        let dim = |v| match v {
            -1 => Ok(640),
            32..=2048 => Ok(v as usize),
            _ => Err(FORMAT),
        };
        let size = [dim(w)?, dim(h)?];
        let meta = session.metadata().map_err(|_| FORMAT)?;
        if meta.custom("task").is_some_and(|s| s != "detect") {
            return Err(FORMAT);
        }
        let labels = meta.custom("names").map_or_else(Vec::new, |s| labels(&s));
        drop(meta);
        trace!(
            "YOLO loaded {}x{} labels={}",
            size[0],
            size[1],
            labels.len()
        );
        Ok(Self {
            path: path.into(),
            session,
            size,
            labels,
            rgb: Vec::new(),
            input: vec![0.; size[0] * size[1] * 3],
        })
    }

    fn run(
        &mut self,
        image: Letterbox,
        stride: usize,
        threshold: f32,
        filter: &str,
    ) -> Result<Vec<Detection>> {
        let [w, h] = self.size;
        self.input.fill(114. / 255.);
        for (row, src) in self.rgb.chunks_exact(stride).take(image.h).enumerate() {
            let start = (image.y + row) * w + image.x;
            for (channel, plane) in self.input.chunks_exact_mut(w * h).enumerate() {
                for (dst, pixel) in plane[start..start + image.w]
                    .iter_mut()
                    .zip(src.as_chunks::<3>().0)
                {
                    *dst = pixel[channel] as f32 / 255.;
                }
            }
        }
        let input = TensorRef::from_array_view(([1, 3, h, w], self.input.as_slice()))
            .map_err(|_| FORMAT)?;
        let output = self.session.run(ort::inputs![input]).map_err(|_| RUN)?;
        let (shape, data) = output[0].try_extract_tensor::<f32>().map_err(|_| FORMAT)?;
        decode(shape, data, &self.labels, image, threshold, filter)
    }
}

// Ultralytics writes a Python integer-keyed dictionary. Some exporters use
// JSON arrays or quoted keys. Never interpret model metadata as code or rich text.
fn labels(text: &str) -> Vec<String> {
    if let Ok(names) = serde_json::from_str::<Vec<String>>(text) {
        return names;
    }
    let mut names = Vec::new();
    for entry in text.trim_matches(['{', '}']).split(',') {
        let Some((id, name)) = entry.split_once(':') else {
            continue;
        };
        let Ok(id) = id.trim().trim_matches(['"', '\'']).parse::<usize>() else {
            continue;
        };
        if id < 4096 {
            if names.len() <= id {
                names.resize(id + 1, String::new());
            }
            names[id] = name.trim().trim_matches(['"', '\'']).to_owned();
        }
    }
    names
}

#[derive(Clone, Copy)]
struct Letterbox {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
}

impl Letterbox {
    fn stride(self) -> usize {
        (self.w * 3).next_multiple_of(64)
    }

    fn new([width, height]: [usize; 2], sw: i32, sh: i32) -> Result<Self> {
        if sw <= 0 || sh <= 0 {
            return Err(FRAME);
        }
        let scale = (width as f64 / sw as f64).min(height as f64 / sh as f64);
        let w = (sw as f64 * scale).round().max(1.) as usize;
        let h = (sh as f64 * scale).round().max(1.) as usize;
        Ok(Self {
            x: (width - w) / 2,
            y: (height - h) / 2,
            w,
            h,
        })
    }
}

#[derive(Debug, Serialize, serde::Deserialize)]
struct Detection {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    score: f32,
    label: String,
    #[serde(skip)]
    class: usize,
}

impl Detection {
    fn overlaps(&self, b: &Self) -> bool {
        let w = (self.x + self.w).min(b.x + b.w) - self.x.max(b.x);
        let h = (self.y + self.h).min(b.y + b.h) - self.y.max(b.y);
        let intersection = w.max(0.) * h.max(0.);
        intersection > 0.45 * (self.w * self.h + b.w * b.h - intersection)
    }
}

fn decode(
    shape: &[i64],
    data: &[f32],
    names: &[String],
    image: Letterbox,
    threshold: f32,
    filter: &str,
) -> Result<Vec<Detection>> {
    let &[1, a, b] = shape else {
        return Err(FORMAT);
    };
    // Standard YOLOv8/11 uses [1, 4+classes, anchors]. Also accept
    // transposed predictions and end-to-end [1, count, 6] xyxy/score/id.
    let finished = b == 6 && (names.len() != 2 || a <= 300);
    let transposed = !finished && a < b;
    let (cols, rows) = if transposed { (a, b) } else { (b, a) };
    if !(5..=4100).contains(&cols)
        || !(0..=200000).contains(&rows)
        || data.len() != (cols * rows) as usize
    {
        return Err(FORMAT);
    }
    let (cols, rows) = (cols as usize, rows as usize);
    let classes = cols - 4;
    if !finished && !names.is_empty() && names.len() != classes {
        return Err(FORMAT);
    }
    let filter: Vec<_> = filter
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_lowercase)
        .collect();
    let mut candidates = Vec::new();
    for i in 0..rows {
        let at = |j: usize| {
            if transposed {
                data[j * rows + i]
            } else {
                data[i * cols + j]
            }
        };
        let (class, score) = if finished {
            if !(0.0..4096.).contains(&at(5)) || at(5).fract() != 0. {
                continue;
            }
            (at(5) as usize, at(4))
        } else {
            let mut best = (0, 0.);
            for j in 0..classes {
                let score = at(4 + j);
                if score > best.1 {
                    best = (j, score);
                }
            }
            best
        };
        if !(threshold..=1.).contains(&score) {
            continue;
        }
        let (x, y, w, h) = (at(0), at(1), at(2), at(3));
        if ![x, y, w, h].iter().all(|v| v.is_finite()) {
            continue;
        }
        let (left, top, right, bottom) = if finished {
            (x, y, w, h)
        } else {
            (x - w / 2., y - h / 2., x + w / 2., y + h / 2.)
        };
        let u = |v: f32| ((v - image.x as f32) / image.w as f32).clamp(0., 1.);
        let v = |v: f32| ((v - image.y as f32) / image.h as f32).clamp(0., 1.);
        let (x, y) = (u(left), v(top));
        let (w, h) = (u(right) - x, v(bottom) - y);
        if w > 0. && h > 0. {
            candidates.push(Detection {
                x,
                y,
                w,
                h,
                score,
                class,
                label: String::new(),
            });
        }
    }
    candidates.sort_unstable_by(|a, b| b.score.total_cmp(&a.score));
    let mut kept: Vec<Detection> = Vec::new();
    for mut d in candidates {
        if !finished && kept.iter().any(|b| b.class == d.class && b.overlaps(&d)) {
            continue;
        }
        d.label = names.get(d.class).filter(|s| !s.is_empty()).map_or_else(
            || format!("#{}", d.class),
            |name| name.chars().take(64).collect(),
        );
        if !filter.is_empty() && !filter.contains(&d.label.to_lowercase()) {
            continue;
        }
        kept.push(d);
        if kept.len() == 32 {
            break;
        }
    }
    Ok(kept)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "linux")]
    #[test]
    #[ignore = "requires an extracted AppImage"]
    fn bundled_runtime() {
        let library =
            std::fs::canonicalize(std::env::var_os("QVRPLAY_BUNDLED_ORT").unwrap()).unwrap();
        Session::builder(runtime(false).unwrap()).unwrap();
        let maps = std::fs::read_to_string("/proc/self/maps").unwrap();
        assert!(
            maps.lines()
                .any(|line| line.ends_with(library.to_str().unwrap()))
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    #[ignore = "requires MIGraphX and a trusted QVRPLAY_TEST_MODEL"]
    fn benchmark_migraphx() {
        let path = std::env::var("QVRPLAY_TEST_MODEL").unwrap();
        for gpu in [false, true] {
            let start = std::time::Instant::now();
            let mut detector = Detector::open_with(&path, gpu).unwrap();
            eprintln!("gpu={gpu} open {:?}", start.elapsed());
            let image = Letterbox::new(detector.size, 1920, 1080).unwrap();
            let stride = image.w * 3;
            detector.rgb = vec![128; stride * image.h];
            let mut samples = Vec::new();
            for i in 0..15 {
                let start = std::time::Instant::now();
                detector.run(image, stride, 0.4, "").unwrap();
                if i >= 3 {
                    samples.push(start.elapsed());
                }
            }
            samples.sort();
            eprintln!("gpu={gpu} median {:?}", samples[samples.len() / 2]);
            if gpu && std::env::var_os("QVRPLAY_PROFILE_GPU").is_some() {
                eprintln!("Profile {}", detector.session.end_profiling().unwrap());
            }
        }
    }

    #[test]
    #[ignore = "set QVRPLAY_TEST_MODEL to a trusted local YOLO ONNX file"]
    fn reopen_and_run_model() {
        let path = std::env::var("QVRPLAY_TEST_MODEL").unwrap();
        for _ in 0..2 {
            let mut detector = Detector::open(&path).unwrap();
            let image = Letterbox::new(detector.size, 1920, 1080).unwrap();
            let stride = image.w * 3;
            detector.rgb = vec![128; stride * image.h];
            detector.run(image, stride, 0.4, "").unwrap();
        }
    }

    #[test]
    fn letterbox_and_class_aware_suppression() {
        let names = labels("{0: 'person', 1: 'car'}");
        let fit = Letterbox::new([640, 640], 1920, 1080).unwrap();
        let data = [
            320., 320., 320., 320., 320., 320., 320., 320., 320., 320., 320., 320., 320., 320.,
            320., 320., 320., 320., 320., 320., 320., 400., 400., 400., 400., 400., 400., 400.,
            0.8, 0.9, 0.1, 0., 0., 0., 0., 0.1, 0., 0.7, 0., 0., 0., 0.,
        ];
        let boxes = decode(&[1, 6, 7], &data, &names, fit, 0.4, "").unwrap();
        assert_eq!(boxes.len(), 2);
        let b = &boxes[0];
        assert_eq!((b.x, b.y, b.w, b.h, b.score), (0.25, 0., 0.5, 1., 0.9));
        assert_eq!(b.label, "person");
        assert_eq!(boxes[1].label, "car");
        let cars = decode(&[1, 6, 7], &data, &names, fit, 0.4, "dog, CAR").unwrap();
        assert_eq!(cars.len(), 1);
        assert_eq!(cars[0].label, "car");
    }
    #[test]
    fn final_boxes_and_invalid_shapes() {
        let fit = Letterbox::new([640, 640], 360, 640).unwrap();
        let data = [
            140., 100., 500., 420., 0.7, 1., 5., 1., 10., 5., 0.8, 0., 0., 0., 600., 600., 0.3, 1.,
        ];
        let boxes = decode(&[1, 3, 6], &data, &labels(r#"["dog","cat"]"#), fit, 0.4, "").unwrap();
        assert_eq!(boxes.len(), 1);
        assert_eq!((boxes[0].x, boxes[0].w, boxes[0].h), (0., 1., 0.5));
        assert_eq!(boxes[0].label, "cat");
        assert!(decode(&[2, 3, 6], &data, &[], fit, 0.4, "").is_err());
        assert!(decode(&[1, 1, 6], &data, &[], fit, 0.4, "").is_err());
    }

    #[test]
    fn transposed_and_unnamed() {
        let fit = Letterbox::new([640, 640], 640, 640).unwrap();
        let mut data = [0.; 50];
        data[..5].copy_from_slice(&[320., 320., 320., 160., 0.9]);
        let boxes = decode(&[1, 10, 5], &data, &[], fit, 0.4, "#0").unwrap();
        assert_eq!(boxes.len(), 1);
        assert_eq!(boxes[0].label, "#0");
        assert_eq!((boxes[0].x, boxes[0].y), (0.25, 0.375));
    }
}
