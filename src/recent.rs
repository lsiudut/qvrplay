// The cache deliberately has no access to the login request or session.
use crate::qvr::address;
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    env, fs,
    io::{ErrorKind, Read},
    path::{Path, PathBuf},
};

const LIMIT: usize = 8;
const FILE: &str = "recorders.json";

#[derive(Serialize, Deserialize)]
pub struct Recorder {
    pub host: String,
    pub user: String,
    #[serde(
        default = "default_parallel",
        skip_serializing_if = "is_default_parallel"
    )]
    pub parallel: usize,
}
fn default_parallel() -> usize {
    4
}
fn is_default_parallel(value: &usize) -> bool {
    *value == default_parallel()
}

pub fn directory() -> Option<PathBuf> {
    xdg_directory("XDG_CACHE_HOME", ".cache")
}

pub fn window_directory() -> Option<PathBuf> {
    #[cfg(feature = "smoke")]
    if *crate::demo::ENABLED {
        return env::var_os("QVRPLAY_SMOKE_DIR").map(PathBuf::from);
    }
    let dir = xdg_directory("XDG_STATE_HOME", ".local/state")?;
    create_private_directory(&dir).ok()?;
    Some(dir)
}

fn xdg_directory(variable: &str, fallback: &str) -> Option<PathBuf> {
    if *crate::demo::ENABLED || (cfg!(feature = "smoke") && env::var_os("QVRPLAY_PROBE").is_some())
    {
        return None;
    }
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

fn create_private_directory(dir: &Path) -> Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.recursive(true).create(dir)?;
    Ok(())
}

// Keep the last port for connecting, but key the entry by hostname alone.
fn key(host: &str) -> Option<String> {
    let url = address(host).ok()?;
    Some(url.host_str()?.trim_end_matches('.').to_owned())
}

pub fn load(dir: &Path) -> Result<Vec<Recorder>> {
    let file = match fs::File::open(dir.join(FILE)) {
        Ok(file) => file,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(vec![]),
        Err(e) => return Err(e.into()),
    };
    let mut list: Vec<Recorder> =
        serde_json::from_reader(file.take(128 * 1024)).unwrap_or_default();
    list.retain(|r| !r.user.is_empty() && key(&r.host).is_some());
    list.truncate(LIMIT);
    Ok(list)
}

pub fn update(dir: &Path, host: &str, login: Option<(&str, usize)>) -> Result<Vec<Recorder>> {
    let target = key(host).context("Invalid recorder address")?;
    let mut list = load(dir)?;
    list.retain(|r| key(&r.host).as_ref() != Some(&target));
    if let Some((user, parallel)) = login {
        list.insert(
            0,
            Recorder {
                host: host.to_owned(),
                user: user.to_owned(),
                parallel,
            },
        );
        list.truncate(LIMIT);
    }
    create_private_directory(dir)?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer_pretty(&mut temp, &list)?;
    temp.persist(dir.join(FILE))?;
    Ok(list)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn most_recent_login_replaces_host_and_port() {
        let d = tempfile::tempdir().unwrap();
        let dir = &d.path().join("qvrplay");
        update(dir, "NAS.test:8443", Some(("first", 4))).unwrap();
        update(dir, "192.0.2.1", Some(("other", 4))).unwrap();
        update(dir, "nas.test", Some(("second", 2))).unwrap();
        let rows = load(dir).unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].host, "nas.test");
        assert_eq!(rows[0].user, "second");
        assert_eq!(rows[0].parallel, 2);
        assert_eq!(rows[1].parallel, 4);
        assert_eq!(rows[1].host, "192.0.2.1");
        update(dir, "nas.test", None).unwrap();
        let saved: serde_json::Value =
            serde_json::from_slice(&fs::read(dir.join(FILE)).unwrap()).unwrap();
        assert_eq!(
            saved,
            serde_json::json!([{"host":"192.0.2.1","user":"other"}])
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for p in [dir.clone(), dir.join(FILE)] {
                assert_eq!(fs::metadata(p).unwrap().permissions().mode() & 0o077, 0);
            }
        }
    }

    #[test]
    fn malformed_cache_recovers_and_evicts_oldest() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path();
        fs::write(dir.join(FILE), b"[{").unwrap();
        assert!(load(dir).unwrap().is_empty());
        for i in 0..=LIMIT {
            update(dir, &format!("cam{i}"), Some(("viewer", 4))).unwrap();
        }
        let list = load(dir).unwrap();
        assert_eq!(list.len(), LIMIT);
        assert_eq!(list.last().unwrap().host, "cam1");
    }
}
