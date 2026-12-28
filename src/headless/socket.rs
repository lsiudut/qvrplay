//! Same local endpoint as Qt. Accept the desktop adapter's one-shot tool
//! calls and persistent newline-delimited MCP clients on separate connections.
use super::Host;
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::{
        fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

fn path() -> Result<PathBuf> {
    let dir = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .context("Set XDG_RUNTIME_DIR to a private runtime directory (mode 0700)")?;
    ensure!(dir.is_absolute(), "XDG_RUNTIME_DIR must be absolute");
    let info = dir.symlink_metadata()?;
    ensure!(
        info.is_dir() && info.uid() == unsafe { libc::geteuid() } && info.mode() & 0o777 == 0o700,
        "XDG_RUNTIME_DIR must be an owned directory with mode 0700"
    );
    Ok(dir.join("qvrplay-mcp"))
}

// Flush every chunk, even when the pipe stays open between MCP calls.
fn relay(mut input: impl Read, mut output: impl Write) -> io::Result<()> {
    let mut buffer = [0; 16384];
    loop {
        let n = input.read(&mut buffer)?;
        if n == 0 {
            return Ok(());
        }
        output.write_all(&buffer[..n])?;
        output.flush()?;
    }
}

pub fn bridge() -> Result<()> {
    let mut socket = UnixStream::connect(path()?).context("Start qvrplay-mcp --listen first")?;
    let mut writer = socket.try_clone()?;
    thread::spawn(move || {
        let _ = relay(io::stdin().lock(), &mut writer);
        let _ = writer.shutdown(std::net::Shutdown::Write);
    });
    relay(&mut socket, io::stdout().lock())?;
    Ok(())
}

// QLockFile uses an exclusive .lock file starting with PID, process name
// and hostname. Hold its advisory lock too, including during stale cleanup.
struct Lock {
    file: File,
    path: PathBuf,
}
impl Lock {
    fn acquire(path: PathBuf) -> Result<Self> {
        for _ in 0..2 {
            match OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)
            {
                Ok(file) => {
                    let mut guard = Self { file, path };
                    guard.file.try_lock()?;
                    let exe = std::env::current_exe()?;
                    let name = exe.file_name().unwrap_or_default().to_string_lossy();
                    writeln!(guard.file, "{}\n{name}\n", std::process::id())?;
                    return Ok(guard);
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                    if !path.symlink_metadata()?.is_file() {
                        break;
                    }
                    let file = File::open(&path)?;
                    if file.try_lock().is_err() {
                        break;
                    }
                    let Some(pid) = BufReader::new((&file).take(64))
                        .lines()
                        .next()
                        .transpose()?
                        .and_then(|line| line.parse::<i32>().ok())
                    else {
                        break;
                    };
                    if pid <= 0
                        || unsafe { libc::kill(pid, 0) } == 0
                        || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
                    {
                        break;
                    }
                    drop(Self {
                        file,
                        path: path.clone(),
                    });
                }
                Err(e) => return Err(e.into()),
            }
        }
        bail!(
            "Local MCP socket already in use. Stop the other listener or disable desktop MCP access."
        )
    }
}
impl Drop for Lock {
    fn drop(&mut self) {
        if let (Ok(a), Ok(b)) = (self.file.metadata(), self.path.symlink_metadata())
            && (a.dev(), a.ino()) == (b.dev(), b.ino())
        {
            let _ = fs::remove_file(&self.path);
        }
    }
}

pub struct Listener {
    socket: UnixListener,
    path: PathBuf,
    _lock: Lock,
}
impl Listener {
    fn bind(path: PathBuf) -> Result<Self> {
        let lock = Lock::acquire(path.with_extension("lock"))?;
        if let Ok(meta) = path.symlink_metadata() {
            ensure!(
                meta.file_type().is_socket(),
                "Refusing to replace a non-socket file"
            );
            match UnixStream::connect(&path) {
                Err(e) if e.kind() == io::ErrorKind::ConnectionRefused => fs::remove_file(&path)?,
                _ => bail!("Local MCP socket already in use"),
            }
        }
        let socket = UnixListener::bind(&path)?;
        let listener = Self {
            socket,
            path,
            _lock: lock,
        };
        fs::set_permissions(&listener.path, fs::Permissions::from_mode(0o600))?;
        listener.socket.set_nonblocking(true)?;
        Ok(listener)
    }
}
impl Drop for Listener {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

fn handle(host: &Host, mut stream: UnixStream) -> Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(15)))?;
    let mut input = BufReader::new(stream.try_clone()?);
    let mut initialized = false;
    let mut first = true;
    loop {
        let mut line = Vec::new();
        let size = input.by_ref().take(65537).read_until(b'\n', &mut line)?;
        if size == 0 {
            return Ok(());
        }
        ensure!(
            size <= 65536 && line.ends_with(b"\n"),
            "Invalid request size"
        );
        let Ok(request) = serde_json::from_slice::<Value>(&line) else {
            writeln!(
                stream,
                "{}",
                json!({"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}})
            )?;
            return Ok(());
        };
        if first && request.get("jsonrpc").is_none() {
            let reply = host
                .call(&request)
                .unwrap_or_else(|e| json!({"error":e.to_string()}));
            stream.write_all(format!("{reply}\n").as_bytes())?;
            return Ok(());
        }
        first = false;
        if let Some(reply) = host
            .server
            .rpc(request, &mut initialized, &mut |p| host.call(p))
        {
            stream.write_all(format!("{reply}\n").as_bytes())?;
        }
        if initialized {
            stream.set_read_timeout(None)?;
        }
    }
}

static STOP: AtomicBool = AtomicBool::new(false);
extern "C" fn stop(_: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}

pub fn bind() -> Result<Listener> {
    Listener::bind(path()?)
}
pub fn serve(listener: Listener, host: Host) -> Result<()> {
    use std::os::fd::AsRawFd;
    let host = Arc::new(host);
    unsafe {
        libc::signal(libc::SIGINT, stop as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, stop as *const () as libc::sighandler_t);
    }
    eprintln!("Read-only MCP listening on {}", listener.path.display());
    let mut fd = libc::pollfd {
        fd: listener.socket.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    while !STOP.load(Ordering::Relaxed) {
        let ready = unsafe { libc::poll(&mut fd, 1, 250) };
        if ready == 0 {
            continue;
        }
        if ready < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e.into());
        }
        let stream = match listener.socket.accept() {
            Ok((s, _)) => s,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => continue,
            Err(e) => return Err(e.into()),
        };
        if Arc::strong_count(&host) > 16 {
            continue;
        }
        let host = host.clone();
        thread::Builder::new().spawn(move || {
            let _ = handle(&host, stream);
        })?;
    }
    Ok(())
}
