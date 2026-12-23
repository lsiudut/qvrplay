//! Application messages are independent of recorder alerts and opt-in diagnostics.
use crate::emit;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    fs::{self, OpenOptions},
    io::{self, Read, Write},
    path::Path,
    sync::{Mutex, mpsc},
    thread,
};

const FILE: &str = "notifications.log";
const OLD: &str = "notifications.log.1";
const LIMIT: u64 = 512 * 1024;
static WRITER: Mutex<Option<mpsc::Sender<Entry>>> = Mutex::new(None);

#[derive(Serialize, Deserialize)]
struct Entry {
    at: String,
    error: bool,
    text: String,
    area: String,
}

// The UI may show details from a recorder or the OS. Persist only application
// strings and recognized status codes. Never serialize the whole UI event.
fn known(text: &str, catalog: &serde_json::Value) -> bool {
    text.split(" · ").all(|part| {
        let part = part.strip_prefix("HLS: ").unwrap_or(part);
        let label = if let Some((op, status)) = part.rsplit_once(" returned HTTP ") {
            if status.len() != 3 || !status.bytes().all(|c| c.is_ascii_digit()) {
                return false;
            }
            op
        } else if let Some((op, code)) = part.rsplit_once(" (0x") {
            if code.len() != 9
                || !code.ends_with(')')
                || !code.bytes().take(8).all(|c| c.is_ascii_hexdigit())
            {
                return false;
            }
            op
        } else {
            part.strip_suffix(" denied by QVR (403). Check account permissions.")
                .unwrap_or(part)
        };
        catalog.get(label).is_some()
    }) || catalog.get(text).is_some()
}

fn append(dir: &Path, entry: &Entry) -> io::Result<()> {
    let path = dir.join(FILE);
    let mut line = serde_json::to_vec(entry)?;
    line.push(b'\n');
    if fs::metadata(&path).is_ok_and(|m| m.len() + line.len() as u64 > LIMIT) {
        fs::rename(&path, dir.join(OLD))?;
    }
    let mut options = OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)?.write_all(&line)
}

fn history(dir: &Path) -> Vec<Entry> {
    let mut entries = Vec::new();
    for file in [FILE, OLD] {
        let Ok(input) = fs::File::open(dir.join(file)) else {
            continue;
        };
        let mut bytes = Vec::new();
        if input.take(LIMIT).read_to_end(&mut bytes).is_err() {
            continue;
        }
        entries.extend(
            bytes
                .split(|b| *b == b'\n')
                .rev()
                .filter_map(|line| serde_json::from_slice::<Entry>(line).ok())
                .take(200 - entries.len()),
        );
        if entries.len() == 200 {
            break;
        }
    }
    entries.reverse();
    entries
}

pub fn start(dir: &Path, catalog: serde_json::Value) -> thread::JoinHandle<()> {
    emit(json!({"type":"notificationHistory","path":dir.join(FILE),"rows":history(dir)}));
    let (tx, rx) = mpsc::channel::<Entry>();
    *WRITER.lock().unwrap() = Some(tx);
    let dir = dir.to_owned();
    thread::spawn(move || {
        let mut failed = false;
        for mut entry in rx {
            if catalog.get(&entry.area).is_none() {
                entry.area.clear();
            }
            if !known(&entry.text, &catalog) {
                entry.text = "Details omitted for privacy".into();
            }
            let error = append(&dir, &entry).is_err();
            if error && !failed {
                emit(json!({"type":"notificationLogError"}));
            }
            failed = error;
        }
    })
}

pub fn record(event: serde_json::Value) {
    if let Some(tx) = WRITER.lock().unwrap().as_ref()
        && let Ok(entry) = serde_json::from_value(event)
    {
        let _ = tx.send(entry);
    }
}

pub fn stop(worker: thread::JoinHandle<()>) {
    WRITER.lock().unwrap().take();
    let _ = worker.join();
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_application_messages_and_status_codes() {
        let catalog = serde_json::from_str(include_str!("../ui/pl.json")).unwrap();
        for message in [
            "Replay open returned HTTP 503",
            "Login · Session limit reached (0x93010204)",
            "Surveillance logs denied by QVR (403). Check account permissions.",
            "Cannot load ONNX Runtime. Extract the full Windows ZIP and install the Microsoft Visual C++ x64 Redistributable.",
        ] {
            assert!(known(message, &catalog), "{message}");
        }
        for message in [
            "Login · secret",
            "https://example.invalid",
            "Login returned HTTP abc",
            "/tmp/secret",
            "Login (0x1234ABCG)",
            "Camera name returned HTTP 503",
        ] {
            assert!(!known(message, &catalog));
        }
    }
    #[test]
    fn bounded_history_survives_rotation_and_a_partial_line() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        fs::write(dir.join(FILE), vec![b' '; LIMIT as usize]).unwrap();
        for n in 0..203 {
            append(
                dir,
                &Entry {
                    at: n.to_string(),
                    error: true,
                    text: "Failed".into(),
                    area: "Export".into(),
                },
            )
            .unwrap();
        }
        assert!(dir.join(OLD).is_file());
        OpenOptions::new()
            .append(true)
            .open(dir.join(FILE))
            .unwrap()
            .write_all(b"{")
            .unwrap();
        let rows = history(dir);
        assert_eq!(rows.len(), 200);
        assert_eq!(rows[0].at, "3");
        assert_eq!(rows[199].at, "202");
    }
}
