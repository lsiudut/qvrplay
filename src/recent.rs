// The recorder history deliberately has no access to the login request or session.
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
    if *crate::demo::ENABLED || (cfg!(feature = "smoke") && env::var_os("QVRPLAY_PROBE").is_some())
    {
        return None;
    }
    crate::settings::directory("XDG_STATE_HOME", ".local/state")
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
    crate::settings::write_json(dir, FILE, &list)?;
    Ok(list)
}

// Changing concurrency must not promote a recorder or save an unverified login.
pub fn set_limit(dir: &Path, host: &str, parallel: usize) -> Result<Option<Vec<Recorder>>> {
    let Some(target) = key(host) else {
        return Ok(None);
    };
    let mut rows = load(dir)?;
    let Some(row) = rows
        .iter_mut()
        .find(|row| key(&row.host).as_ref() == Some(&target))
    else {
        return Ok(None);
    };
    if row.parallel == parallel {
        return Ok(None);
    }
    row.parallel = parallel;
    crate::settings::write_json(dir, FILE, &rows)?;
    Ok(Some(rows))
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
    fn settings_only_update_known_recorders_in_place() {
        let dir = tempfile::tempdir().unwrap();
        update(dir.path(), "a.test:8443", Some(("alice", 4))).unwrap();
        update(dir.path(), "b.test", Some(("bob", 6))).unwrap();
        assert!(set_limit(dir.path(), "new.test", 9).unwrap().is_none());
        let rows = set_limit(dir.path(), "A.test", 2).unwrap().unwrap();
        assert_eq!(rows[0].parallel, 6);
        assert_eq!(rows[1].user, "alice");
        assert_eq!(load(dir.path()).unwrap()[1].parallel, 2);
    }

    #[test]
    fn malformed_history_recovers_and_evicts_oldest() {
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
