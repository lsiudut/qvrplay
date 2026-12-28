//! Desktop and standalone client code. No dependency on a window system.
pub mod cameras;
pub mod pictures;
pub mod protocol;
pub mod sessions;
mod vault;

use anyhow::Result;
use std::{
    env, fs,
    path::{Path, PathBuf},
};

#[cfg(windows)]
pub fn directory(_variable: &str, _fallback: &str) -> Option<PathBuf> {
    env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("qvrplay"))
}

#[cfg(not(windows))]
pub fn directory(variable: &str, fallback: &str) -> Option<PathBuf> {
    let base = env::var_os(variable)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| {
            env::var_os("HOME")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .map(|p| p.join(fallback))
        })?;
    Some(base.join("qvrplay"))
}

pub fn create_private_directory(dir: &Path) -> Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.recursive(true).create(dir)?;
    Ok(())
}

pub fn write_json(dir: &Path, file: &str, value: &impl serde::Serialize) -> Result<()> {
    create_private_directory(dir)?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer_pretty(&mut temp, value)?;
    temp.persist(dir.join(file))?;
    Ok(())
}
// QVR and MPEG-TS supply Annex B. Inspect only NAL headers before the
// first slice. H.264 IDR and HEVC IRAP pictures are random access points.
pub fn random_access(packet: &qvrplay_core::Frame) -> bool {
    for h in packet.bytes.windows(4) {
        if h[..3] != [0, 0, 1] {
            continue;
        }
        if packet.hevc {
            let kind = (h[3] >> 1) & 63;
            if kind < 32 {
                return (16..=21).contains(&kind);
            }
        } else {
            let kind = h[3] & 31;
            if (1..=5).contains(&kind) {
                return kind == 5;
            }
        }
    }
    false
}
