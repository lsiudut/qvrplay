pub use qvrplay_client::sessions::{Recorder, configure, forget, load, save};
#[cfg(feature = "smoke")]
use std::env;
use std::path::PathBuf;

pub fn window_directory() -> Option<PathBuf> {
    #[cfg(feature = "smoke")]
    if *crate::demo::ENABLED {
        return env::var_os("QVRPLAY_SMOKE_DIR").map(PathBuf::from);
    }
    let dir = directory()?;
    crate::settings::create_private_directory(&dir).ok()?;
    Some(dir)
}

pub fn directory() -> Option<PathBuf> {
    if *crate::demo::ENABLED
        || (cfg!(feature = "smoke") && std::env::var_os("QVRPLAY_PROBE").is_some())
    {
        return None;
    }
    crate::settings::directory("XDG_STATE_HOME", ".local/state")
}
