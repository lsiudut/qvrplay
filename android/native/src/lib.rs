//! All blocking calls run on Android worker threads. A playback call owns
//! its reader until the Java consumer stops requesting frames.
use anyhow::{Context, Result, bail, ensure};
use jni::{
    JNIEnv,
    objects::{JClass, JObject, JString, JValue},
    sys::jstring,
};
use qvrplay_core::{Frame, PacketReader, Qvr};
use serde_json::{Value, json};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, AtomicI64, Ordering},
};

struct Session {
    key: i64,
    recorder: Qvr,
    cameras: Vec<Value>,
}
static SESSION: Mutex<Option<Arc<Session>>> = Mutex::new(None);
static NEXT: AtomicI64 = AtomicI64::new(1);

fn deliver(env: &mut JNIEnv, sink: &JObject, f: Frame) -> Result<bool> {
    let data = env.auto_local(env.byte_array_from_slice(&f.bytes)?);
    Ok(env
        .call_method(
            sink,
            "frame",
            "([BJZ)Z",
            &[
                JValue::Object(data.as_ref()),
                JValue::Long(f.stamp),
                JValue::Bool(f.hevc.into()),
            ],
        )?
        .z()?)
}

// A JPEG is sent once with a sentinel timestamp. Otherwise feed a bounded
// sequence of encoded frames and let the client stop at the first usable one.
fn preview(
    env: &mut JNIEnv,
    sink: &JObject,
    q: &Qvr,
    m: &Value,
    id: &str,
    cancel: &AtomicBool,
) -> Result<()> {
    let stamp = m["stamp"].as_i64().context("Missing timestamp")?;
    let jpeg = |env: &mut JNIEnv, bytes| {
        deliver(
            env,
            sink,
            Frame {
                bytes,
                stamp: -1,
                hevc: false,
            },
        )
    };
    if stamp == 0 {
        if let Ok(bytes) = q.snapshot(id, None, cancel)
            && !jpeg(env, bytes)?
        {
            return Ok(());
        }
        ensure!(q.preview_delay().is_zero(), "Recorder busy");
        let mut reader = q.direct(id, u8::from(m["sub"] == true), cancel)?;
        let mut packets = PacketReader::new("Preview");
        let began = std::time::Instant::now();
        for _ in 0..180 {
            if began.elapsed().as_secs() >= 5 {
                break;
            }
            if let Some(frame) = packets.read(&mut reader)?
                && !deliver(env, sink, frame)?
            {
                break;
            }
        }
        return Ok(());
    }
    let env = std::cell::RefCell::new(env);
    q.thumbnail(
        m,
        cancel,
        |jpg| !jpeg(*env.borrow_mut(), jpg.to_vec()).unwrap_or(false),
        |at, mut archive| {
            let mut size = 0;
            for _ in 0..160 {
                let Some(frame) = archive.next_frame()? else {
                    break;
                };
                size += frame.bytes.len();
                if size > 12 << 20
                    || frame.stamp.abs_diff(at) > 10000
                    || !deliver(*env.borrow_mut(), sink, frame)?
                {
                    break;
                }
            }
            Ok(())
        },
    )
}

fn request(env: &mut JNIEnv, input: JString, sink: JObject) -> Result<Value> {
    let text: String = env.get_string(&input)?.into();
    let m: Value = serde_json::from_str(&text)?;
    let field = |name: &str| m[name].as_str().context("Missing parameter");
    let op = field("op")?;
    if op == "login" {
        let (recorder, cameras) = Qvr::login(
            field("host")?,
            field("user")?,
            field("password")?,
            m["allow"] == true,
            4,
        )?;
        let key = NEXT.fetch_add(1, Ordering::Relaxed);
        let reply = json!({"session":key,"cams":cameras});
        *SESSION.lock().unwrap() = Some(Arc::new(Session {
            key,
            recorder,
            cameras,
        }));
        return Ok(reply);
    }
    let session = {
        let mut current = SESSION.lock().unwrap();
        let session = current
            .as_ref()
            .filter(|s| m["session"] == s.key)
            .context("Please sign in again")?
            .clone();
        if op == "logout" {
            *current = None;
            return Ok(json!({}));
        }
        session
    };
    let id = field("id")?;
    ensure!(
        session.cameras.iter().any(|c| c["id"] == id),
        "Unknown camera"
    );
    let q = &session.recorder;
    let cancel = AtomicBool::new(false);
    match op {
        "alerts" => q.alerts(&m),
        "preview" => {
            preview(env, &sink, q, &m, id, &cancel)?;
            Ok(json!({}))
        }
        "calendar" => {
            let mut days = vec![];
            let scan = json!({"ids":[id],"days":m["days"],"timelineOnly":true,"logs":false});
            q.scan_calendar(&scan, &cancel, |row| days.push(row))?;
            Ok(json!({"days":days}))
        }
        "play" => {
            let start = m["start"].as_i64().context("Missing time")?;
            if start == 0 {
                let mut stream = q.direct(id, u8::from(m["sub"] == true), &cancel)?;
                let mut packets = PacketReader::new("Live");
                loop {
                    if let Some(frame) = packets.read(&mut stream)?
                        && !deliver(env, &sink, frame)?
                    {
                        break;
                    }
                }
            } else {
                let end = m["end"].as_i64().context("Missing end")?;
                let mut archive = match q.archive(id, start - 1000, end, &cancel) {
                    Err(e) if e.downcast_ref::<u32>() == Some(&0x93010204) => {
                        q.archive(id, start, end, &cancel)?
                    }
                    result => result?,
                };
                while let Some(frame) = archive.next_frame()? {
                    if !deliver(env, &sink, frame)? {
                        break;
                    }
                }
            }
            Ok(json!({}))
        }
        _ => bail!("Unknown operation"),
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_io_github_lsiudut_qvrplay_Native_call(
    mut env: JNIEnv,
    _class: JClass,
    input: JString,
    sink: JObject,
) -> jstring {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        request(&mut env, input, sink)
    }));
    if env.exception_check().unwrap_or(true) {
        return std::ptr::null_mut();
    }
    let data = match result {
        Ok(Ok(value)) => value,
        Ok(Err(err)) => json!({"error":err.to_string()}),
        Err(_) => json!({"error":"Recorder request failed"}),
    };
    env.new_string(data.to_string())
        .map(|s| s.into_raw())
        .unwrap_or_default()
}
