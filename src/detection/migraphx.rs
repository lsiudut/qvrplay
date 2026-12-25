//! Keep vendor libraries, the process-global ORT runtime, and GPU failures
//! outside the viewer. One private socket carries model-sized RGB and boxes.
use super::{Detection, Detector, Letterbox, trace};
use anyhow::{Result, ensure};
use std::{
    io::{Read, Write},
    os::{
        fd::{AsFd, OwnedFd},
        unix::net::UnixStream,
    },
    process::{Child, Command, Stdio},
    sync::atomic::{AtomicU32, Ordering},
    time::{Duration, Instant},
};

pub(crate) const ARG: &str = "--migraphx-worker";

static WORKER_PID: AtomicU32 = AtomicU32::new(0);

pub(crate) fn worker_pid() -> u32 {
    WORKER_PID.load(Ordering::Relaxed)
}

pub(super) struct Worker {
    child: Child,
    socket: UnixStream,
    started: Instant,
    ready: bool,
}

impl Drop for Worker {
    fn drop(&mut self) {
        if !self.ready {
            trace!(
                "MIGraphX stopped before ready after_ms={}",
                self.started.elapsed().as_millis()
            );
        }
        let _ =
            WORKER_PID.compare_exchange(self.child.id(), 0, Ordering::Relaxed, Ordering::Relaxed);
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn send(socket: &mut UnixStream, data: &[u8]) -> Result<()> {
    socket.write_all(&u32::try_from(data.len())?.to_le_bytes())?;
    socket.write_all(data)?;
    Ok(())
}

fn read_length(socket: &mut UnixStream) -> Result<usize> {
    let mut len = [0; 4];
    socket.read_exact(&mut len)?;
    Ok(u32::from_le_bytes(len) as usize)
}

fn receive(socket: &mut UnixStream, limit: usize) -> Result<Vec<u8>> {
    let len = read_length(socket)?;
    ensure!(len <= limit, "oversized inference message");
    let mut data = vec![0; len];
    socket.read_exact(&mut data)?;
    Ok(data)
}

impl Worker {
    pub(super) fn start(path: &str) -> Result<Self> {
        let (socket, peer) = UnixStream::pair()?;
        socket.set_write_timeout(Some(Duration::from_secs(5)))?;
        let mut command = Command::new(std::env::current_exe()?);
        // ORT's intra-op limit does not cover MIGraphX's GPU compiler.
        // Leave CPU capacity for playback and detection during a cache miss.
        if std::env::var_os("MIGRAPHX_GPU_COMPILE_PARALLEL").is_none() {
            command.env("MIGRAPHX_GPU_COMPILE_PARALLEL", "2");
        }
        if std::env::var_os("ORT_MIGRAPHX_MODEL_CACHE_PATH").is_none()
            && let Some(base) = crate::settings::directory("XDG_CACHE_HOME", ".cache")
        {
            let cache = base.join("migraphx");
            if crate::settings::create_private_directory(&cache).is_ok() {
                command.env("ORT_MIGRAPHX_MODEL_CACHE_PATH", cache);
            } else {
                trace!("MIGraphX model cache directory unavailable");
            }
        }
        let child = command
            .arg(ARG)
            .stdin(Stdio::from(OwnedFd::from(peer)))
            .stdout(Stdio::null())
            .env_remove("QVRPLAY_BUNDLED_ORT")
            .spawn()?;
        let mut worker = Self {
            child,
            socket,
            started: Instant::now(),
            ready: false,
        };
        send(&mut worker.socket, path.as_bytes())?;
        worker.socket.set_nonblocking(true)?;
        WORKER_PID.store(worker.child.id(), Ordering::Relaxed);
        trace!("MIGraphX worker started");
        Ok(worker)
    }

    pub(super) fn infer(
        &mut self,
        rgb: &[u8],
        width: i32,
        height: i32,
        threshold: f32,
        filter: &str,
    ) -> Result<Option<Vec<Detection>>> {
        if !self.ready {
            let mut ready = [0];
            match self.socket.read_exact(&mut ready) {
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    ensure!(
                        self.started.elapsed() < Duration::from_secs(600),
                        "GPU startup timeout"
                    );
                    return Ok(None);
                }
                result => result?,
            }
            ensure!(ready == [1], "provider startup failed");
            self.socket.set_nonblocking(false)?;
            self.socket.set_read_timeout(Some(Duration::from_secs(5)))?;
            self.ready = true;
            trace!(
                "MIGraphX worker ready after_ms={}",
                self.started.elapsed().as_millis()
            );
        }
        send(
            &mut self.socket,
            &serde_json::to_vec(&(width, height, threshold, filter))?,
        )?;
        send(&mut self.socket, rgb)?;
        Ok(Some(serde_json::from_slice(&receive(
            &mut self.socket,
            1024 * 1024,
        )?)?))
    }
}

// Resolve HIP through the provider already loaded by ORT so we use its exact
// runtime without loading ROCm into the viewer or requiring it at link time.
pub(super) fn configure_wait() -> Result<()> {
    use libloading::os::unix::Library;
    const SCHEDULE_MASK: u32 = 0x7;
    const BLOCKING_SYNC: u32 = 0x4;
    if std::env::var("QVRPLAY_HIP_WAIT").as_deref() == Ok("default") {
        return Ok(());
    }
    // SAFETY: RTLD_NOLOAD only gets an existing provider handle. Both signatures
    // match hip_runtime_api.h and the symbols are used within its lifetime.
    unsafe {
        let provider = Library::open(
            Some("libonnxruntime_providers_migraphx.so"),
            libc::RTLD_NOLOAD | libc::RTLD_LAZY,
        )?;
        let get = provider.get::<unsafe extern "C" fn(*mut u32) -> i32>("hipGetDeviceFlags")?;
        let set = provider.get::<unsafe extern "C" fn(u32) -> i32>("hipSetDeviceFlags")?;
        let mut flags = 0;
        let status = get(&mut flags);
        ensure!(status == 0, "hipGetDeviceFlags returned {status}");
        let status = set((flags & !SCHEDULE_MASK) | BLOCKING_SYNC);
        ensure!(status == 0, "hipSetDeviceFlags returned {status}");
    }
    Ok(())
}

pub(crate) fn serve() -> Result<()> {
    let mut socket = UnixStream::from(std::io::stdin().as_fd().try_clone_to_owned()?);
    socket.peer_addr()?;
    let path = String::from_utf8(receive(&mut socket, 4096)?)?;
    let mut detector = Detector::open_with(&path, true).map_err(|error| {
        let _ = socket.write_all(&[0]);
        anyhow::Error::msg(error)
    })?;
    socket.write_all(&[1])?;
    loop {
        let (width, height, threshold, filter): (i32, i32, f32, String) =
            serde_json::from_slice(&receive(&mut socket, 32768)?)?;
        let image = Letterbox::new(detector.size, width, height).map_err(anyhow::Error::msg)?;
        let stride = image.stride();
        let len = stride * image.h;
        ensure!(read_length(&mut socket)? == len, "model size changed");
        detector.rgb.resize(len, 0);
        socket.read_exact(&mut detector.rgb)?;
        let boxes = detector
            .run(image, stride, threshold, &filter)
            .map_err(anyhow::Error::msg)?;
        send(&mut socket, &serde_json::to_vec(&boxes)?)?;
    }
}
