use crate::sessions::Recorder;
#[cfg(unix)]
use anyhow::Context;
use anyhow::{Result, ensure};
use ring::digest::{SHA256, digest};
use zeroize::Zeroizing;

fn key(row: &Recorder) -> Result<String> {
    // Bind the password to the full HTTPS origin, user and certificate policy.
    let scope = serde_json::to_vec(&(
        qvrplay_core::address(&row.host)?.as_str(),
        &row.user,
        row.allow,
    ))?;
    let hash = digest(&SHA256, &scope);
    Ok(hash.as_ref().iter().map(|b| format!("{b:02x}")).collect())
}

pub fn read(row: &Recorder) -> Result<Zeroizing<String>> {
    let id = key(row)?;
    #[cfg(unix)]
    if row.sealed {
        return file::read(&id);
    }
    platform::read(&id)
}
pub fn store(row: &Recorder, password: &str) -> Result<()> {
    ensure!(
        !password.is_empty() && password.len() <= 2560,
        "Invalid password length"
    );
    let id = key(row)?;
    #[cfg(unix)]
    if row.sealed {
        return file::store(&id, password);
    }
    platform::store(&id, password)
}
pub fn remove(row: &Recorder) -> Result<()> {
    let id = key(row)?;
    #[cfg(unix)]
    if row.sealed {
        return file::remove(&id);
    }
    platform::remove(&id)
}

#[cfg(unix)]
mod platform {
    use super::*;
    use std::{
        io::Write,
        process::{Command, Stdio},
    };
    const ERROR: &str = "Secret Service unavailable. Install secret-tool and unlock the keyring, or configure QVRPLAY_KEY_FILE for a headless server.";
    fn command(action: &str, id: &str) -> Command {
        let mut cmd = Command::new("/usr/bin/secret-tool");
        cmd.arg(action);
        if action == "store" {
            cmd.arg("--label=QVR Play");
        }
        cmd.args(["application", "qvrplay", "session", id])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        cmd
    }
    pub fn read(id: &str) -> Result<Zeroizing<String>> {
        let out = command("lookup", id)
            .stdout(Stdio::piped())
            .output()
            .context(ERROR)?;
        ensure!(out.status.success() && !out.stdout.is_empty(), ERROR);
        Ok(Zeroizing::new(String::from_utf8(out.stdout)?))
    }
    pub fn store(id: &str, password: &str) -> Result<()> {
        let mut child = command("store", id)
            .stdin(Stdio::piped())
            .spawn()
            .context(ERROR)?;
        let sent = child.stdin.take().unwrap().write_all(password.as_bytes());
        let status = child.wait()?;
        ensure!(sent.is_ok() && status.success(), ERROR);
        Ok(())
    }
    pub fn remove(id: &str) -> Result<()> {
        ensure!(
            command("clear", id).status().context(ERROR)?.success(),
            ERROR
        );
        Ok(())
    }
}

#[cfg(unix)]
mod file {
    use super::*;
    use ring::{
        aead::{AES_256_GCM, Aad, LessSafeKey, NONCE_LEN, Nonce, UnboundKey},
        rand::{SecureRandom, SystemRandom},
    };
    use std::{
        fs,
        io::{Read, Write},
        os::unix::fs::PermissionsExt,
        path::PathBuf,
    };

    fn path(id: &str) -> Result<PathBuf> {
        let dir =
            crate::directory("XDG_STATE_HOME", ".local/state").context("No state directory")?;
        Ok(dir.join("credentials").join(id))
    }
    fn cipher() -> Result<LessSafeKey> {
        let path = std::env::var_os("QVRPLAY_KEY_FILE")
            .context("Set QVRPLAY_KEY_FILE to unlock this credential")?;
        let mut file = fs::File::open(path)?;
        let meta = file.metadata()?;
        ensure!(
            meta.is_file() && meta.len() == 32 && meta.permissions().mode() & 0o077 == 0,
            "QVRPLAY_KEY_FILE must contain 32 random bytes with owner-only permissions"
        );
        let mut bytes = Zeroizing::new([0; 32]);
        file.read_exact(&mut *bytes)?;
        Ok(LessSafeKey::new(
            UnboundKey::new(&AES_256_GCM, &*bytes).map_err(|_| anyhow::anyhow!("Invalid key"))?,
        ))
    }
    pub fn store(id: &str, password: &str) -> Result<()> {
        let path = path(id)?;
        let dir = path.parent().unwrap();
        let key = cipher()?;
        let mut nonce = [0; NONCE_LEN];
        SystemRandom::new()
            .fill(&mut nonce)
            .map_err(|_| anyhow::anyhow!("Random source unavailable"))?;
        let mut data = Zeroizing::new(password.as_bytes().to_vec());
        key.seal_in_place_append_tag(
            Nonce::assume_unique_for_key(nonce),
            Aad::from(id.as_bytes()),
            &mut *data,
        )
        .map_err(|_| anyhow::anyhow!("Could not store password"))?;
        crate::create_private_directory(dir)?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(&nonce)?;
        tmp.write_all(&data)?;
        tmp.persist(path)?;
        Ok(())
    }
    pub fn read(id: &str) -> Result<Zeroizing<String>> {
        let mut file = fs::File::open(path(id)?)?.take(4096);
        let mut nonce = [0; NONCE_LEN];
        file.read_exact(&mut nonce)?;
        let mut data = Zeroizing::new(Vec::new());
        file.read_to_end(&mut data)?;
        let plain = cipher()?
            .open_in_place(
                Nonce::assume_unique_for_key(nonce),
                Aad::from(id.as_bytes()),
                &mut data,
            )
            .map_err(|_| anyhow::anyhow!("Could not unlock saved password"))?;
        Ok(Zeroizing::new(std::str::from_utf8(plain)?.into()))
    }
    pub fn remove(id: &str) -> Result<()> {
        match fs::remove_file(path(id)?) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            other => Ok(other?),
        }
    }
}

#[cfg(windows)]
mod platform {
    use super::*;
    use windows_sys::Win32::Security::Credentials::*;
    fn target(id: &str) -> Vec<u16> {
        format!("QVRPlay/{id}\0").encode_utf16().collect()
    }
    pub fn read(id: &str) -> Result<Zeroizing<String>> {
        let mut ptr = std::ptr::null_mut();
        // CredReadW owns the returned buffer until CredFree. Copy before releasing it.
        unsafe {
            ensure!(
                CredReadW(target(id).as_ptr(), CRED_TYPE_GENERIC, 0, &mut ptr) != 0,
                "Saved password unavailable"
            );
            let c = &*ptr;
            let bytes = if c.CredentialBlob.is_null() {
                Vec::new()
            } else {
                std::slice::from_raw_parts(c.CredentialBlob, c.CredentialBlobSize as usize).to_vec()
            };
            CredFree(ptr.cast());
            ensure!(!bytes.is_empty(), "Empty stored password");
            Ok(Zeroizing::new(String::from_utf8(bytes)?))
        }
    }
    pub fn store(id: &str, password: &str) -> Result<()> {
        let mut name = target(id);
        let mut user = target("viewer");
        let cred = CREDENTIALW {
            Type: CRED_TYPE_GENERIC,
            TargetName: name.as_mut_ptr(),
            UserName: user.as_mut_ptr(),
            CredentialBlobSize: password.len() as u32,
            CredentialBlob: password.as_ptr().cast_mut(),
            Persist: CRED_PERSIST_LOCAL_MACHINE,
            ..Default::default()
        };
        ensure!(
            unsafe { CredWriteW(&cred, 0) } != 0,
            "Windows Credential Manager could not save password"
        );
        Ok(())
    }
    pub fn remove(id: &str) -> Result<()> {
        ensure!(
            unsafe { CredDeleteW(target(id).as_ptr(), CRED_TYPE_GENERIC, 0) } != 0
                || std::io::Error::last_os_error().raw_os_error() == Some(1168),
            "Could not remove saved password"
        );
        Ok(())
    }
}
