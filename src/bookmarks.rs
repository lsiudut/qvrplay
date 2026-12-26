//! Recorder timestamps belong to a camera and a local recorder login.
use crate::{STATE, emit, qvr, recent, settings};
use anyhow::{Result, ensure};
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::ErrorKind,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

#[derive(Clone, Debug, Deserialize, Eq, Ord, PartialEq, PartialOrd, Serialize)]
struct Bookmark {
    stamp: i64,
    id: String,
}

type Marks = BTreeSet<Bookmark>;

pub struct Store {
    dir: Option<PathBuf>,
    marks: Marks,
    cameras: BTreeSet<String>,
    cancel: Arc<AtomicBool>,
}

impl Drop for Store {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Relaxed);
    }
}

fn directory(base: PathBuf, host: &str, user: &str) -> Result<PathBuf> {
    let key = format!("{}\0{user}", qvr::address(host)?);
    let hash = digest(&SHA256, key.as_bytes());
    let name: String = hash.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    Ok(base.join("bookmarks").join(name))
}

impl Store {
    pub fn open(host: &str, user: &str, cams: &[Value]) -> Result<Self> {
        let base = recent::window_directory();
        ensure!(
            base.is_some() || *crate::demo::ENABLED,
            "No state directory"
        );
        let dir = base.map(|path| directory(path, host, user)).transpose()?;
        Self::load(dir, cams)
    }

    fn load(dir: Option<PathBuf>, cams: &[Value]) -> Result<Self> {
        let mut marks = Marks::new();
        if let Some(base) = &dir {
            match fs::File::open(base.join("marks.json")) {
                Ok(file) => marks = serde_json::from_reader(file)?,
                Err(e) if e.kind() == ErrorKind::NotFound => (),
                Err(e) => return Err(e.into()),
            }
        }
        let cameras = cams
            .iter()
            .filter_map(|c| c["id"].as_str().map(String::from))
            .collect();
        Ok(Self {
            dir,
            marks,
            cameras,
            cancel: Arc::default(),
        })
    }

    fn visible(&self) -> impl Iterator<Item = &Bookmark> {
        self.marks
            .iter()
            .rev()
            .filter(|b| self.cameras.contains(&b.id))
    }

    pub fn for_camera(&self, id: Option<&str>) -> Value {
        json!(
            self.visible()
                .filter(|b| id.is_none_or(|id| b.id == id))
                .collect::<Vec<_>>()
        )
    }

    pub fn publish(&self) {
        emit(json!({"type":"bookmarks", "rows":self.visible().collect::<Vec<_>>()}));
    }

    fn save(&mut self, marks: Marks) -> Result<()> {
        if let Some(dir) = &self.dir {
            settings::write_json(dir, "marks.json", &marks)?;
        }
        self.marks = marks;
        self.publish();
        Ok(())
    }

    pub fn edit(&mut self, msg: &Value) -> Result<()> {
        let mark: Bookmark = serde_json::from_value(msg.clone())?;
        ensure!(
            self.cameras.contains(&mark.id) && mark.stamp > 0 && mark.stamp <= now(),
            "Invalid bookmark"
        );
        let mut marks = self.marks.clone();
        if msg["remove"] == true {
            marks.remove(&mark);
        } else {
            marks.insert(mark);
        }
        self.save(marks)
    }

    pub fn check(&self, q: Arc<qvr::Qvr>) {
        if self.marks.is_empty() || *crate::demo::ENABLED {
            return;
        }
        let cancel = self.cancel.clone();
        let marks: Vec<_> = self.visible().cloned().collect();
        thread::spawn(move || {
            // Give startup and interactive playback priority. Never open a
            // replay session just to check retention.
            thread::sleep(Duration::from_secs(3));
            let stale = expired(marks, now(), |request, publish| {
                ensure!(!cancel.load(Ordering::Relaxed), "Disconnected");
                q.scan_calendar(request, &cancel, publish)
            });
            if stale.is_empty() {
                return;
            }
            let mut state = STATE.lock().unwrap();
            if let Some(store) = &mut state.bookmarks
                && Arc::ptr_eq(&cancel, &store.cancel)
            {
                let kept = store.marks.difference(&stale).cloned().collect();
                if store.save(kept).is_err() {
                    emit(json!({"type":"bookmarkError"}));
                }
            }
        });
    }
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

fn expired(
    marks: Vec<Bookmark>,
    now: i64,
    mut scan: impl FnMut(&Value, &mut dyn FnMut(Value)) -> Result<()>,
) -> Marks {
    // One background query per camera and four-week window. Leave recent
    // footage alone while the recorder finishes indexing it.
    let mut groups = BTreeMap::new();
    for b in marks {
        if b.stamp > 2000 && b.stamp < now - 60_000 {
            groups
                .entry((b.id, b.stamp / (28 * 86_400_000)))
                .or_insert_with(Vec::new)
                .push(b.stamp);
        }
    }
    let mut stale = Marks::new();
    for ((id, _), mut stamps) in groups {
        stamps.sort_unstable_by(|a, b| b.cmp(a));
        let days: Vec<_> = stamps
            .iter()
            .map(|t| json!({"begin":t-2000,"end":t+2000}))
            .collect();
        let request = json!({"ids":[id],"days":days,"timelineOnly":true});
        let mut empty = Marks::new();
        let result = scan(&request, &mut |row| {
            if let Some(begin) = row["day"].as_i64()
                && row["ranges"].as_array().is_some_and(Vec::is_empty)
            {
                empty.insert(Bookmark {
                    id: id.clone(),
                    stamp: begin + 2000,
                });
            }
        });
        if result.is_err() {
            break;
        }
        stale.extend(empty);
    }
    stale
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marks_survive_restart_and_are_private_to_recorder_user_and_camera() {
        let temp = tempfile::tempdir().unwrap();
        let path = |host, user| directory(temp.path().into(), host, user).unwrap();
        let dir = path("NAS.invalid:443", "viewer");
        assert_eq!(dir, path("nas.invalid", "viewer"));
        assert_ne!(dir, path("nas.invalid:8443", "viewer"));
        assert_ne!(dir, path("nas.invalid", "other"));
        let cams = [json!({"id":"a"}), json!({"id":"b"})];
        let open = |cams: &[Value]| Store::load(Some(dir.clone()), cams).unwrap();
        let mut store = open(&cams);
        for id in ["a", "a", "b"] {
            store.edit(&json!({"id":id, "stamp":5000})).unwrap();
        }
        let mut limited = open(&cams[..1]);
        assert_eq!(limited.visible().count(), 1);
        limited
            .edit(&json!({"id":"a","stamp":5000,"remove":true}))
            .unwrap();
        let restored = open(&cams);
        assert_eq!(restored.marks.len(), 1);
        assert_eq!(restored.visible().next().unwrap().id, "b");
    }

    #[test]
    fn prune_only_confirmed_gaps_on_successful_background_checks() {
        let mark = |id: &str, stamp| Bookmark {
            id: id.into(),
            stamp,
        };
        let saved = vec![
            mark("a", 10_000),
            mark("a", 20_000),
            mark("a", 30_000),
            mark("a", 99_000),
            mark("b", 10_000),
        ];
        let mut calls = 0;
        let stale = expired(saved, 100_000, |request, publish| {
            calls += 1;
            assert_eq!(request["timelineOnly"], true);
            if request["ids"][0] == "b" {
                publish(json!({"day":8000,"ranges":[]}));
                anyhow::bail!("Interrupted response");
            }
            assert_eq!(request["days"].as_array().unwrap().len(), 3);
            assert_eq!(request["days"][0]["begin"], 28_000);
            publish(json!({"day":28_000}));
            publish(json!({"day":18_000,"ranges":[{"event":true}]}));
            publish(json!({"day":8000,"ranges":[]}));
            Ok(())
        });
        assert_eq!(calls, 2);
        assert_eq!(stale, Marks::from([mark("a", 10_000)]));
    }
}
