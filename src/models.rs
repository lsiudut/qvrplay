//! Optional model library. No recorder client, credentials or camera frames
//! are passed to GitHub or the local exporter.
use crate::{detection, emit, settings};
use command_group::{CommandGroup, GroupChild};
use futures_util::future::{AbortHandle, Abortable};
use ring::digest::{Context, SHA256};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::LazyLock,
    thread,
    time::{Duration, Instant},
};

const RELEASE: &str = "https://github.com/ultralytics/assets/releases/download/v8.4.0";
const STORAGE: &str = "Cannot save the model. Check the models folder and free space.";
const NETWORK: &str = "Could not download from GitHub. Check your connection and retry.";
const CHECKSUM: &str = "Model verification failed. Check the file in the models folder.";
const EXPORT: &str = "Export failed. Check uv, internet access and free space.";
const UV: &str = "Custom sizes need uvx. Install uv or choose 640 px.";
type Result<T> = std::result::Result<T, &'static str>;

// Size and SHA-256 from the official release asset manifest. Never accept a
// URL, checksum, command or output path from the UI or recorder.
#[derive(Deserialize)]
struct Asset {
    bytes: u64,
    sha256: String,
}

#[derive(Deserialize)]
struct Model {
    name: String,
    onnx: Asset,
    pt: Asset,
}

static CATALOG: LazyLock<Vec<Model>> =
    LazyLock::new(|| serde_json::from_str(include_str!("models.json")).unwrap());

fn directory() -> Result<PathBuf> {
    #[cfg(feature = "smoke")]
    if *crate::demo::ENABLED
        && let Some(dir) = env::var_os("QVRPLAY_SMOKE_DIR")
    {
        return Ok(PathBuf::from(dir).join("models"));
    }
    settings::directory("XDG_DATA_HOME", ".local/share")
        .map(|p| p.join("models").join("ultralytics-v8.4.0"))
        .ok_or(STORAGE)
}

fn uvx() -> Option<PathBuf> {
    env::split_paths(&env::var_os("PATH")?)
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join(if cfg!(windows) { "uvx.exe" } else { "uvx" }))
        .find(|path| path.is_file())
}

pub fn list() {
    let catalog: Vec<_> = CATALOG
        .iter()
        .map(|m| {
            json!({
                "name": m.name, "onnx": m.onnx.bytes, "pt": m.pt.bytes
            })
        })
        .collect();
    let installed: Vec<_> = directory()
        .ok()
        .and_then(|dir| fs::read_dir(dir).ok())
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|name| name.ends_with(".onnx"))
        .collect();
    emit(json!({"type":"modelList","catalog":catalog,"installed":installed,"uv":uvx().is_some()}));
}

pub struct Job {
    token: i64,
    abort: AbortHandle,
    worker: thread::JoinHandle<()>,
}

impl Job {
    pub fn start(token: i64, request: Value) -> Self {
        let (abort, registration) = AbortHandle::new_pair();
        let worker = thread::spawn(move || {
            let mut event = json!({"type":"modelDone","token":token});
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build();
            match rt {
                Ok(rt) => {
                    let task = async {
                        let name = request["name"].as_str().unwrap_or_default();
                        let size = request["size"].as_u64().unwrap_or_default();
                        install(token, name, size, &directory()?).await
                    };
                    match rt.block_on(Abortable::new(task, registration)) {
                        Ok(Ok(path)) => event["path"] = json!(path),
                        Ok(Err(message)) => event["error"] = json!(message),
                        Err(_) => event["cancelled"] = json!(true),
                    }
                    rt.shutdown_background();
                }
                Err(_) => event["error"] = json!(NETWORK),
            }
            emit(event);
        });
        Self {
            token,
            abort,
            worker,
        }
    }

    pub fn cancel(&self, token: i64) {
        if self.token == token {
            self.abort.abort();
        }
    }

    pub fn shutdown(self) {
        self.abort.abort();
        let _ = self.worker.join();
    }
}

fn progress(token: i64, phase: &str, percent: u64) {
    emit(json!({"type":"modelProgress","token":token,"phase":phase,"percent":percent}));
}

fn verify(asset: &Asset, bytes: u64, hash: Context) -> Result<()> {
    let digest: String = hash
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    if bytes != asset.bytes || digest != asset.sha256 {
        return Err(CHECKSUM);
    }
    Ok(())
}

async fn download(token: i64, asset: &Asset, filename: &str, dir: &Path) -> Result<PathBuf> {
    progress(token, "Downloading", 0);
    let path = dir.join(filename);
    let mut file = fs::File::create_new(&path).map_err(|_| STORAGE)?;
    let mut response = reqwest::Client::builder()
        .https_only(true)
        .no_proxy()
        .user_agent("QVRPlay")
        .connect_timeout(Duration::from_secs(15))
        .read_timeout(Duration::from_secs(45))
        .build()
        .map_err(|_| NETWORK)?
        .get(format!("{RELEASE}/{filename}"))
        .send()
        .await
        .and_then(|r| r.error_for_status())
        .map_err(|_| NETWORK)?;
    let mut hash = Context::new(&SHA256);
    let mut bytes = 0;
    let mut last = Instant::now();
    while let Some(chunk) = response.chunk().await.map_err(|_| NETWORK)? {
        bytes += chunk.len() as u64;
        if bytes > asset.bytes {
            return Err(CHECKSUM);
        }
        hash.update(&chunk);
        file.write_all(&chunk).map_err(|_| STORAGE)?;
        if last.elapsed() >= Duration::from_millis(100) {
            progress(token, "Downloading", bytes * 100 / asset.bytes);
            last = Instant::now();
        }
    }
    verify(asset, bytes, hash)?;
    Ok(path)
}

async fn check_cached(path: &Path, asset: &Asset) -> Result<()> {
    let mut file = fs::File::open(path).map_err(|_| STORAGE)?;
    if file.metadata().map_err(|_| STORAGE)?.len() != asset.bytes {
        return Err(CHECKSUM);
    }
    let mut hash = Context::new(&SHA256);
    let mut buffer = vec![0; 256 * 1024];
    let mut bytes = 0;
    loop {
        let count = file.read(&mut buffer).map_err(|_| STORAGE)?;
        if count == 0 {
            break;
        }
        bytes += count as u64;
        hash.update(&buffer[..count]);
        tokio::task::yield_now().await;
    }
    verify(asset, bytes, hash)
}

// Abortable drops the future on cancellation. Stop both uvx and its children
// before the temporary checkpoint and any partial export are removed.
struct Exporter(GroupChild);
impl Drop for Exporter {
    fn drop(&mut self) {
        if !matches!(self.0.try_wait(), Ok(Some(_))) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

async fn export(uv: &Path, dir: &Path, name: &str, size: u64) -> Result<PathBuf> {
    let mut cmd = Command::new(uv);
    cmd.current_dir(dir)
        .env("YOLO_CONFIG_DIR", dir)
        .env("YOLO_AUTOINSTALL", "false")
        .env("YOLO_OFFLINE", "true")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .args([
            "--no-config",
            "--python",
            "3.11",
            "--torch-backend",
            "cpu",
            "--from",
            "ultralytics==8.4.254",
            "--with",
            "onnx==1.19.1",
            "--with",
            "torch==2.9.1",
            "--with",
            "torchvision==0.24.1",
            "yolo",
            "export",
            "format=onnx",
            "device=cpu",
            "batch=1",
            "dynamic=False",
            "simplify=False",
            "opset=17",
        ])
        .arg(format!("model={name}.pt"))
        .arg(format!("imgsz={size}"));
    if name.starts_with("yolo26") {
        cmd.arg("nms=False");
    }
    let mut group = cmd.group();
    #[cfg(windows)]
    group.creation_flags(0x08000000).kill_on_drop(true); // CREATE_NO_WINDOW
    let mut child = Exporter(group.spawn().map_err(|_| UV)?);
    let started = Instant::now();
    while started.elapsed() < Duration::from_secs(1800) {
        if let Some(status) = child.0.try_wait().map_err(|_| EXPORT)? {
            if status.success() {
                return Ok(dir.join(format!("{name}.onnx")));
            }
            return Err(EXPORT);
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    Err(EXPORT)
}

async fn install(token: i64, name: &str, size: u64, dir: &Path) -> Result<PathBuf> {
    let Some(model) = CATALOG.iter().find(|m| m.name == name) else {
        return Err(CHECKSUM);
    };
    if !(320..=2048).contains(&size) || !size.is_multiple_of(32) {
        return Err(CHECKSUM);
    }
    settings::create_private_directory(dir).map_err(|_| STORAGE)?;
    let path = dir.join(format!("{name}-{size}.onnx"));
    if path.try_exists().map_err(|_| STORAGE)? {
        progress(token, "Verifying model", 100);
        if !path.symlink_metadata().is_ok_and(|m| m.is_file()) {
            return Err(STORAGE);
        }
        if size == 640 {
            check_cached(&path, &model.onnx).await?;
        } else {
            detection::check_export(&path, size as usize)?;
        }
        return Ok(path);
    }

    let tmp = tempfile::tempdir_in(dir).map_err(|_| STORAGE)?;
    let ready = if size == 640 {
        download(token, &model.onnx, &format!("{name}.onnx"), tmp.path()).await?
    } else {
        let uv = uvx().ok_or(UV)?;
        download(token, &model.pt, &format!("{name}.pt"), tmp.path()).await?;
        progress(token, "Exporting ONNX…", 100);
        let file = export(&uv, tmp.path(), name, size).await?;
        progress(token, "Verifying model", 100);
        detection::check_export(&file, size as usize)?;
        file
    };
    tokio::task::yield_now().await;
    fs::hard_link(ready, &path).map_err(|_| STORAGE)?;
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn run<F: std::future::Future>(f: F) -> F::Output {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(f)
    }

    #[test]
    fn only_known_models_and_sizes_are_allowed() {
        let d = tempfile::tempdir().unwrap();
        assert_eq!(CATALOG.len(), 15);
        for (name, size) in [
            ("../bad", 640),
            ("yolo11n", 641),
            ("yolo11n", 0),
            ("yolo11n", 2080),
        ] {
            assert!(run(install(1, name, size, d.path())).is_err());
        }
        assert_eq!(d.path().read_dir().unwrap().count(), 0);
    }

    #[test]
    fn corrupt_cache_is_rejected_without_overwriting() {
        let d = tempfile::tempdir().unwrap();
        let path = d.path().join("yolo11s-640.onnx");
        fs::write(&path, "bad file").unwrap();
        assert_eq!(run(install(2, "yolo11s", 640, d.path())), Err(CHECKSUM));
        assert_eq!(fs::read(&path).unwrap(), b"bad file");
        let asset = Asset {
            bytes: 8,
            sha256: "00".repeat(32),
        };
        assert_eq!(run(check_cached(&path, &asset)), Err(CHECKSUM));
    }

    #[test]
    #[ignore = "downloads official ONNX models and requires ONNX Runtime"]
    fn download_official_models() {
        let d = tempfile::tempdir().unwrap();
        for name in ["yolov8n", "yolo11m", "yolo26n"] {
            let path = run(install(3, name, 640, d.path())).unwrap();
            detection::check_export(&path, 640).unwrap();
            assert_eq!(run(install(4, name, 640, d.path())).unwrap(), path);
        }
    }

    #[test]
    #[ignore = "downloads weights and runs the uvx exporter with ONNX Runtime"]
    fn export_custom_size() {
        let d = tempfile::tempdir().unwrap();
        let path = run(install(5, "yolo11s", 1280, d.path())).unwrap();
        assert_eq!(path, d.path().join("yolo11s-1280.onnx"));
        assert_eq!(d.path().read_dir().unwrap().count(), 1);
    }
}
