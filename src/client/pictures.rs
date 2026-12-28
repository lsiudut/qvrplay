//! Shared MCP image handling. Keep one native snapshot per session so a client
//! can examine several details of exactly the same instant, including live video.
use crate::protocol::{Cancel, now, text};
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use image::{
    ImageEncoder, RgbImage,
    codecs::{jpeg::JpegEncoder, png::PngEncoder},
    imageops,
};
use qvrplay_core::Qvr;
use serde_json::{Value, json};
use std::{
    ffi::c_void,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

mod enhance;
mod geometry;
pub mod scan;
pub type Frame = fn(&Qvr, &str, Option<i64>, &Cancel) -> Result<Picture>;
pub struct Picture(RgbImage);

// Both decoders supply a borrowed, possibly padded RGB24 buffer synchronously.
#[repr(C)]
pub struct Sink<'a> {
    output: *mut c_void,
    lifetime: std::marker::PhantomData<&'a mut Option<Picture>>,
    copy: unsafe extern "C" fn(*mut c_void, *const u8, i32, i32, i32) -> bool,
}

impl<'a> Sink<'a> {
    pub fn new(output: &'a mut Option<Picture>) -> Self {
        Self {
            output: (output as *mut Option<Picture>).cast(),
            lifetime: std::marker::PhantomData,
            copy: copy_rgb,
        }
    }
}

unsafe extern "C" fn copy_rgb(
    out: *mut c_void,
    pixels: *const u8,
    w: i32,
    h: i32,
    stride: i32,
) -> bool {
    if pixels.is_null()
        || w <= 0
        || h <= 0
        || i64::from(w) * i64::from(h) > 16_777_216
        || stride < w * 3
    {
        return false;
    }
    let mut image = RgbImage::new(w as u32, h as u32);
    for (y, row) in image.as_mut().chunks_exact_mut(w as usize * 3).enumerate() {
        let source =
            unsafe { std::slice::from_raw_parts(pixels.add(y * stride as usize), row.len()) };
        row.copy_from_slice(source);
    }
    unsafe {
        *out.cast::<Option<Picture>>() = Some(Picture(image));
    }
    true
}

impl Picture {
    pub fn dimensions(&self) -> (u32, u32) {
        self.0.dimensions()
    }

    pub(crate) fn overview(&self) -> Result<(String, u32, u32)> {
        let (w, h) = self.dimensions();
        let longest = w.max(h);
        let small;
        let rgb = if longest > 1280 {
            let fit = |n: u32| {
                ((u64::from(n) * 1280 + u64::from(longest) / 2) / u64::from(longest)).max(1) as u32
            };
            small = imageops::thumbnail(&self.0, fit(w), fit(h));
            &small
        } else {
            &self.0
        };
        let mut bytes = Vec::new();
        JpegEncoder::new_with_quality(&mut bytes, 86).encode_image(rgb)?;
        Ok((STANDARD.encode(bytes), rgb.width(), rgb.height()))
    }
}

const TTL: Duration = Duration::from_secs(120);

struct Snapshot {
    token: String,
    camera: String,
    requested: i64,
    live: bool,
    expires: Instant,
    picture: Picture,
}

#[derive(Clone, Default)]
pub struct Cache(Arc<Mutex<Option<Arc<Snapshot>>>>);

impl Cache {
    fn store(&self, snapshot: Snapshot) {
        let mut slot = self.0.lock().unwrap();
        if slot.is_none() {
            // One idle timer per active cache. Do not retain the session on logout.
            let weak = Arc::downgrade(&self.0);
            std::thread::spawn(move || {
                let mut wait = TTL;
                loop {
                    std::thread::sleep(wait);
                    let Some(cache) = weak.upgrade() else { break };
                    let mut slot = cache.lock().unwrap();
                    let Some(current) = slot.as_ref() else { break };
                    wait = current.expires.saturating_duration_since(Instant::now());
                    if wait.is_zero() {
                        *slot = None;
                        break;
                    }
                }
            });
        }
        *slot = Some(Arc::new(snapshot));
    }

    fn lookup(&self, camera: &str, token: &str) -> Result<Arc<Snapshot>> {
        self.0
            .lock()
            .unwrap()
            .as_ref()
            .filter(|s| s.camera == camera && s.token == token && s.expires > Instant::now())
            .cloned()
            .context("Frame expired, replaced or from another camera. Request a new snapshot.")
    }
}

pub const MAX_CROP_PIXELS: u64 = 3_145_728; // RGB PNG + base64 fits the 16 MiB desktop socket.

fn rectangle(args: &Value) -> [u32; 4] {
    ["x", "y", "width", "height"].map(|k| args[k].as_u64().unwrap() as u32)
}

fn padded(args: &Value, w: u32, h: u32, count: usize) -> Result<[u32; 4]> {
    let [x, y, width, height] = rectangle(args);
    ensure!(
        x < w && y < h && width <= w - x && height <= h - y,
        "Crop outside {w}x{h} source. Only padding can extend past the edges."
    );
    let pad = args["padding"].as_f64().unwrap_or(0.2);
    let expand = |start: u32, len: u32, max: u32| {
        let extra = (len as f64 * pad).round() as u32;
        let left = start.saturating_sub(extra);
        (left, (start + len + extra).min(max) - left)
    };
    let (x, width) = expand(x, width, w);
    let (y, height) = expand(y, height, h);
    let mut pixels = u64::from(width) * u64::from(height);
    if let Some(options) = args.get("enhancement") {
        let warp = geometry::Warp::new(width, height, options)?;
        pixels += u64::from(warp.width) * u64::from(warp.height);
    }
    ensure!(
        pixels <= MAX_CROP_PIXELS / count as u64,
        "Padded images exceed 3,145,728 pixels total. Reduce upscale, padding, crop size or count."
    );
    Ok([x, y, width, height])
}

fn png(pixels: &RgbImage) -> Result<String> {
    let mut bytes = Vec::new();
    PngEncoder::new(&mut bytes).write_image(
        pixels,
        pixels.width(),
        pixels.height(),
        image::ExtendedColorType::Rgb8,
    )?;
    Ok(STANDARD.encode(bytes))
}

impl Snapshot {
    fn new(id: &str, requested: i64, live: bool, picture: Picture) -> Result<Self> {
        // Short opaque handles are easier to relay than a timestamp or a camera GUID.
        use ring::rand::{SecureRandom, SystemRandom};
        let mut random = [0; 6];
        SystemRandom::new()
            .fill(&mut random)
            .map_err(|_| anyhow::anyhow!("Cannot allocate frame ID"))?;
        Ok(Self {
            token: base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(random),
            camera: id.into(),
            requested,
            live,
            picture,
            expires: Instant::now() + TTL,
        })
    }

    fn render(&self, crop: Option<&Value>) -> Result<Value> {
        self.render_with_stack(crop, &[])
    }

    fn render_with_stack(&self, crop: Option<&Value>, extras: &[(i64, RgbImage)]) -> Result<Value> {
        let mut enhanced = None;
        let (w, h) = self.picture.dimensions();
        let mut meta = json!({"camera":self.camera,"requested_ms":self.requested,"live":self.live,
            "available":true,"frame_id":self.token,"source_width":w,"source_height":h});
        let (mime, data, width, height) = if let Some(args) = crop {
            let [x, y, width, height] = padded(args, w, h, 1)?;
            meta["padding"] = json!(args["padding"].as_f64().unwrap_or(0.2));
            meta["selection"] = json!("exact");
            let pixels = imageops::crop_imm(&self.picture.0, x, y, width, height).to_image();
            if let Some(options) = args.get("enhancement") {
                let [left, top, bw, bh] = rectangle(args);
                let (processed, details) = enhance::apply(
                    &pixels,
                    [left - x, top - y, bw, bh],
                    self.requested,
                    extras,
                    options,
                )?;
                meta["enhancement"] = details;
                enhanced = Some(png(&processed)?);
            }
            meta["x"] = json!(x);
            meta["y"] = json!(y);
            ("image/png", png(&pixels)?, width, height)
        } else {
            let (jpeg, width, height) = self.picture.overview()?;
            ("image/jpeg", jpeg, width, height)
        };
        meta["width"] = json!(width);
        meta["height"] = json!(height);
        let mut content = vec![
            text(meta.clone()),
            json!({"type":"image","mimeType":mime,"data":data}),
        ];
        if let Some(data) = enhanced {
            content.push(json!({"type":"image","mimeType":"image/png","data":data}));
        }
        Ok(json!({"content":content,"structuredContent":meta}))
    }
}

pub fn snapshot(
    q: &Qvr,
    cancel: &Cancel,
    args: &Value,
    crop: bool,
    frame: Frame,
    scanner: scan::Scanner,
    cache: &Cache,
) -> Result<Value> {
    let id = args["camera"].as_str().context("Missing camera")?;
    let at = args["at"].as_i64();
    let region = crop.then_some(args);
    if args["selection"] == "sharpest" {
        ensure!(q.preview_delay().is_zero(), "Recorder busy. Retry shortly.");
        return scan::search(q, cancel, args, scanner, cache);
    }
    if let Some(token) = args["frame_id"].as_str() {
        return cache.lookup(id, token)?.render(region);
    }
    ensure!(q.preview_delay().is_zero(), "Recorder busy. Retry shortly.");
    let requested = at.unwrap_or_else(now);
    let picture = frame(q, id, at, cancel).map_err(|_| {
        anyhow::anyhow!(
            "No frame available. Check camera permissions, recording time and recorder load."
        )
    })?;
    let snapshot = Snapshot::new(id, requested, at.is_none(), picture)?;
    let result = snapshot.render(region)?;
    cache.store(snapshot);
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgb;

    fn sample(pixels: RgbImage) -> Snapshot {
        Snapshot {
            token: "sample".into(),
            camera: "front".into(),
            requested: 123,
            live: true,
            expires: Instant::now() + TTL,
            picture: Picture(pixels),
        }
    }

    #[test]
    fn padding_clips_only_the_margin_and_limits_the_combined_size() {
        let args = json!({"x":100,"y":100,"width":200,"height":120});
        assert_eq!(padded(&args, 320, 230, 1).unwrap(), [60, 76, 260, 154]);
        assert!(padded(&args, 299, 230, 1).is_err());
        let large = json!({"x":300,"y":300,"width":1000,"height":1000});
        assert!(padded(&large, 2000, 2000, 1).is_ok());
        assert!(padded(&large, 2000, 2000, 2).is_err());
    }

    #[test]
    fn native_crop_keeps_individual_pixels_after_overview() {
        let mut pixels = RgbImage::new(3840, 2160);
        for y in 500..700 {
            for x in 300..500 {
                pixels.put_pixel(x, y, Rgb([x as u8, y as u8, (x ^ y) as u8]));
            }
        }
        let source = sample(pixels);
        let overview = source.render(None).unwrap();
        let meta = &overview["structuredContent"];
        assert_eq!(
            (
                meta["source_width"].as_u64(),
                meta["source_height"].as_u64()
            ),
            (Some(3840), Some(2160))
        );
        assert_eq!(
            (meta["width"].as_u64(), meta["height"].as_u64()),
            (Some(1280), Some(720))
        );
        for (x, y, width, height) in [
            (300, 500, 200, 200),
            (301, 501, 197, 199),
            (37, 499, 1523, 207),
            (3839, 2159, 1, 1),
        ] {
            let result = source
                .render(Some(
                    &json!({"padding":0,"x":x,"y":y,"width":width,"height":height}),
                ))
                .unwrap();
            let bytes = STANDARD
                .decode(result["content"][1]["data"].as_str().unwrap())
                .unwrap();
            let crop = image::load_from_memory(&bytes).unwrap().to_rgb8();
            assert_eq!(crop.dimensions(), (width, height));
            for (dx, dy, pixel) in crop.enumerate_pixels() {
                assert_eq!(pixel, source.picture.0.get_pixel(x + dx, y + dy));
            }
        }
    }

    #[test]
    fn cache_does_not_cross_sessions_or_reuse_expired_frames() {
        let cache = Cache::default();
        let mut snapshot = sample(RgbImage::new(1, 1));
        snapshot.expires = Instant::now();
        cache.store(snapshot);
        assert!(cache.lookup("front", "sample").is_err());
        cache.store(sample(RgbImage::new(1, 1)));
        assert!(cache.lookup("front", "sample").is_ok());
        assert!(cache.lookup("other", "sample").is_err());
        assert!(Cache::default().lookup("front", "sample").is_err());
    }
}
