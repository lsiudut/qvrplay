//! Shared metadata only. Passwords never enter the serializable record.
use crate::vault;
use anyhow::{Context, Result, ensure};
use qvrplay_core::address;
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{ErrorKind, Read},
    path::Path,
};
use zeroize::Zeroizing;

const FILE: &str = "recorders.json";
fn parallel() -> usize {
    4
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Recorder {
    pub host: String,
    pub user: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "parallel")]
    pub parallel: usize,
    #[serde(default)]
    pub allow: bool,
    #[serde(default)]
    pub remembered: bool,
    #[serde(default)]
    pub(crate) sealed: bool,
}

impl Recorder {
    pub fn new(host: &str, user: &str) -> Result<Self> {
        address(host)?;
        ensure!(
            !user.is_empty() && !user.contains(char::is_control),
            "Invalid username"
        );
        Ok(Self {
            host: host.into(),
            user: user.into(),
            name: String::new(),
            parallel: 4,
            allow: false,
            remembered: false,
            sealed: false,
        })
    }
    pub fn matches(&self, host: &str, user: &str) -> bool {
        self.user == user
            && address(&self.host).is_ok_and(|url| address(host).is_ok_and(|other| url == other))
    }
    pub fn label(&self) -> String {
        if self.name.is_empty() {
            format!("{}/{}", self.host, self.user)
        } else {
            self.name.clone()
        }
    }
    pub fn password(&self) -> Result<Zeroizing<String>> {
        ensure!(self.remembered, "No stored password");
        vault::read(self)
    }
}

pub fn load(dir: &Path) -> Result<Vec<Recorder>> {
    let f = match fs::File::open(dir.join(FILE)) {
        Ok(f) => f,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(vec![]),
        Err(e) => return Err(e.into()),
    };
    ensure!(
        f.metadata()?.len() <= 1024 * 1024,
        "Recorder list too large"
    );
    let mut list: Vec<Recorder> =
        serde_json::from_reader(f.take(1024 * 1024)).context("Invalid recorder list")?;
    for row in &mut list {
        Recorder::new(&row.host, &row.user)?;
        row.parallel = row.parallel.clamp(1, 16);
    }
    Ok(list)
}

fn edit(
    dir: &Path,
    change: impl FnOnce(&mut Vec<Recorder>) -> Result<()>,
) -> Result<Vec<Recorder>> {
    crate::create_private_directory(dir)?;
    let guard = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join("sessions.lock"))?;
    guard.lock()?;
    let mut rows = load(dir)?;
    change(&mut rows)?;
    ensure!(
        serde_json::to_vec_pretty(&rows)?.len() <= 1024 * 1024,
        "Recorder list too large"
    );
    crate::write_json(dir, FILE, &rows)?;
    Ok(rows)
}

pub fn check_name(rows: &[Recorder], row: &Recorder) -> Result<()> {
    ensure!(
        row.name.len() <= 128
            && !row.name.contains(['/', '\\'])
            && !row.name.contains(char::is_control),
        "Invalid session name"
    );
    ensure!(
        row.name.is_empty()
            || !rows.iter().any(|other| !other.matches(&row.host, &row.user)
                && other.name.eq_ignore_ascii_case(&row.name)),
        "Session name already in use"
    );
    Ok(())
}

// Save only after authentication. An explicit opt-out removes the previous secret.
pub fn save(dir: &Path, mut row: Recorder, password: Option<&str>) -> Result<Vec<Recorder>> {
    edit(dir, |rows| {
        check_name(rows, &row)?;
        let old = rows.iter().find(|r| r.matches(&row.host, &row.user));
        row.sealed =
            cfg!(unix) && password.is_some() && std::env::var_os("QVRPLAY_KEY_FILE").is_some();
        if let Some(pw) = password {
            vault::store(&row, pw)?;
        }
        if let Some(old) = old
            && old.remembered
            && (password.is_none() || old.allow != row.allow || old.sealed != row.sealed)
        {
            vault::remove(old)?;
        }
        row.remembered = password.is_some();
        rows.retain(|r| !r.matches(&row.host, &row.user));
        rows.insert(0, row);
        Ok(())
    })
}

pub fn forget(dir: &Path, host: &str, user: &str) -> Result<Vec<Recorder>> {
    edit(dir, |rows| {
        if let Some(r) = rows.iter().find(|r| r.matches(host, user))
            && r.remembered
        {
            vault::remove(r)?;
        }
        rows.retain(|r| !r.matches(host, user));
        Ok(())
    })
}

pub fn configure(
    dir: &Path,
    host: &str,
    user: &str,
    parallel: usize,
    name: Option<&str>,
) -> Result<Vec<Recorder>> {
    edit(dir, |rows| {
        if let Some(i) = rows.iter().position(|r| r.matches(host, user)) {
            if let Some(name) = name {
                rows[i].name = name.trim().into();
            }
            check_name(rows, &rows[i])?;
            rows[i].parallel = parallel.clamp(1, 16);
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn credentials_are_scoped_to_origin_and_login() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path();
        for (host, user) in [
            ("nas.test", "bob"),
            ("nas.test", "alice"),
            ("NAS.test:8443", "bob"),
        ] {
            save(dir, Recorder::new(host, user).unwrap(), None).unwrap();
        }
        let rows = configure(dir, "NAS.TEST:443", "bob", 7, Some("Home")).unwrap();
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[2].name, "Home");
        assert_eq!(rows[2].parallel, 7);
        assert_eq!(rows[0].parallel, 4);
        assert!(configure(dir, "nas.test", "alice", 3, Some("home")).is_err());
        assert_eq!(forget(dir, "nas.test", "alice").unwrap().len(), 2);
        let text = fs::read_to_string(dir.join(FILE)).unwrap();
        assert!(!text.contains("password"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(dir.join(FILE)).unwrap().permissions().mode() & 0o077,
                0
            );
        }
    }
    #[test]
    fn old_history_loads_without_a_password() {
        let d = tempfile::tempdir().unwrap();
        fs::write(
            d.path().join(FILE),
            r#"[{"host":"nas.test","user":"viewer"}]"#,
        )
        .unwrap();
        let rows = load(d.path()).unwrap();
        assert!(!rows[0].remembered);
        assert_eq!(rows[0].parallel, 4);
    }
}
