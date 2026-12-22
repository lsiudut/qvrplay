// Only pass fixed labels, counters, relative timings and parsed status codes.
// Never format requests, response text, errors from HTTP libraries or QML messages.
use std::{
    fs::{File, OpenOptions},
    io::Write,
    sync::{Mutex, OnceLock},
    time::Instant,
};

static LOG: OnceLock<(Instant, Mutex<File>)> = OnceLock::new();
pub fn init() {
    if !std::env::args().any(|a| a == "--debug") {
        return;
    }
    let mut options = OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    match options.open("qvrplay.log") {
        Ok(file) => {
            let _ = LOG.set((Instant::now(), Mutex::new(file)));
            eprintln!("Writing diagnostics to qvrplay.log");
            write(format_args!(
                "start version={} fixture={} software={}",
                env!("CARGO_PKG_VERSION"),
                *crate::demo::ENABLED,
                std::env::var_os("QVRPLAY_SOFTWARE").is_some()
            ));
        }
        Err(e) => eprintln!("Cannot open qvrplay.log: {e}"),
    }
}

pub fn write(args: std::fmt::Arguments<'_>) {
    if let Some((start, file)) = LOG.get()
        && let Ok(mut f) = file.lock()
    {
        let _ = writeln!(
            f,
            "+{:>7}ms {:?} {args}",
            start.elapsed().as_millis(),
            std::thread::current().id()
        );
    }
}

macro_rules! trace {
    ($($arg:tt)*) => { $crate::diagnostics::write(format_args!($($arg)*)) }
}
pub(crate) use trace;

#[unsafe(no_mangle)]
extern "C" fn video_delivery(id: i32, dmabuf: bool) {
    trace!("video delivery job={id} dmabuf={dmabuf}");
}
