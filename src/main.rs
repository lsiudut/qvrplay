#![cfg_attr(all(windows, not(feature = "smoke")), windows_subsystem = "windows")]

mod bookmarks;
mod diagnostics;
use diagnostics::trace;
mod demo;
mod detection;
mod downloads;
mod events;
mod mcp;
mod media;
mod models;
mod mux;
mod notifications;
use qvrplay_core as qvr;
mod recent;
mod resources;
mod settings;
use media::Cancel;
use qvr::Qvr;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, VecDeque},
    ffi::{CStr, CString, c_char},
    sync::{Arc, LazyLock, Mutex, atomic::Ordering},
    thread,
};

#[derive(Default)]
struct State {
    login: Option<Cancel>,
    mcp: mcp::Access,
    mcp_enabled: bool,
    mcp_control: bool,
    q: Option<Arc<Qvr>>,
    bookmarks: Option<bookmarks::Store>,
    jobs: HashMap<i64, Cancel>,
    histories: HashMap<i64, Arc<media::step::History>>,
    model_job: Option<models::Job>,
}
static STATE: LazyLock<Mutex<State>> = LazyLock::new(Default::default);
static EVENTS: Mutex<VecDeque<CString>> = Mutex::new(VecDeque::new());
fn emit(v: Value) {
    EVENTS
        .lock()
        .unwrap()
        .push_back(CString::new(v.to_string()).unwrap())
}

#[unsafe(no_mangle)]
extern "C" fn poll_event() -> *mut c_char {
    EVENTS
        .lock()
        .unwrap()
        .pop_front()
        .map_or(std::ptr::null_mut(), CString::into_raw)
}
#[unsafe(no_mangle)]
extern "C" fn release_event(s: *mut c_char) {
    unsafe { drop(CString::from_raw(s)) }
}

// Only queried for visible overlays. Never block the UI behind a worker.
#[unsafe(no_mangle)]
extern "C" fn video_bitrate(token: i32, stamp: i64) -> i64 {
    let history = STATE
        .try_lock()
        .ok()
        .and_then(|state| state.histories.get(&i64::from(token)).cloned());
    history.map_or(0, |h| h.bitrate(stamp))
}

#[unsafe(no_mangle)]
extern "C" fn request(s: *const c_char) {
    let Ok(m) = serde_json::from_slice::<Value>(unsafe { CStr::from_ptr(s) }.to_bytes()) else {
        return;
    };
    if m["op"] == "resources" {
        resources::request();
        return;
    }
    if m["op"] == "notification" {
        notifications::record(m);
        return;
    }
    let mut state = STATE.lock().unwrap();
    let token = m["token"].as_i64().unwrap_or_default();
    match m["op"].as_str().unwrap_or("") {
        "modelList" => {
            thread::spawn(models::list);
        }
        "modelFetch" => {
            state.model_job = Some(models::Job::start(token, m));
        }
        "modelCancel" => {
            if let Some(job) = &state.model_job {
                job.cancel(token);
            }
        }
        "settings" => {
            let Ok(mut general) = serde_json::from_value::<settings::General>(m.clone()) else {
                return;
            };
            general.apply();
            if state.mcp_enabled != general.mcp || state.mcp_control != general.mcp_control {
                state.mcp_enabled = general.mcp;
                state.mcp_control = general.mcp_control;
                let enabled = general.mcp && state.q.is_some();
                state.mcp.configure(enabled, general.mcp_control);
            }
            if let Some(q) = &state.q {
                q.set_request_limit(general.parallel);
            }
            drop(state);
            let mut failed = general.save().is_err();
            if let (Some(dir), Some(host)) = (recent::directory(), m["host"].as_str()) {
                let user = m["user"].as_str().unwrap_or_default();
                match recent::configure(
                    &dir,
                    host,
                    user,
                    general.parallel,
                    m["sessionName"].as_str(),
                ) {
                    Ok(rows) => emit(json!({"type":"recent", "rows":rows})),
                    Err(_) => failed = true,
                }
            }
            if failed {
                emit(json!({"type":"settingsError"}));
            }
        }
        "cancelLogin" => {
            if let Some(cancel) = state.login.take() {
                cancel.store(true, Ordering::Relaxed);
                emit(json!({"type":"loginCancelled"}));
            }
        }
        "login" => {
            let cancel = Cancel::default();
            if let Some(previous) = state.login.replace(cancel.clone()) {
                previous.store(true, Ordering::Relaxed);
            }
            thread::spawn(move || {
                let field = |k: &str| m[k].as_str().unwrap_or("");
                trace!("login verify_certificate={}", m["allow"] != true);
                let limit = m["parallel"].as_u64().unwrap_or(4).clamp(1, 16) as usize;
                trace!("HTTP pool limit={limit}");
                let host = field("host").to_owned();
                let user = field("user").to_owned();
                let result = (|| -> anyhow::Result<_> {
                    let mut row = recent::Recorder::new(&host, &user)?;
                    row.name = field("sessionName").trim().to_owned();
                    row.allow = m["allow"] == true;
                    row.parallel = limit;
                    let dir = recent::directory();
                    let password = if !field("password").is_empty() {
                        zeroize::Zeroizing::new(field("password").to_owned())
                    } else {
                        let saved =
                            dir.as_deref()
                                .and_then(|d| recent::load(d).ok())
                                .and_then(|rows| {
                                    rows.into_iter()
                                        .find(|r| r.matches(&host, &user) && r.allow == row.allow)
                                });
                        saved.and_then(|r| r.password().ok()).ok_or_else(|| {
                            anyhow::anyhow!("Saved password unavailable. Enter it again.")
                        })?
                    };
                    let login =
                        Qvr::login_with_cancel(&host, &user, &password, row.allow, limit, &cancel)?;
                    if let Some(dir) = dir
                        && !cancel.load(Ordering::Relaxed)
                    {
                        let remember = m["remember"] == true;
                        match recent::save(&dir, row, remember.then_some(password.as_str())) {
                            Ok(rows) => emit(json!({"type":"recent","rows":rows})),
                            Err(_) => emit(json!({"type":"sessionSaveError"})),
                        }
                    }
                    Ok(login)
                })();
                drop(m);
                let mut state = STATE.lock().unwrap();
                if cancel.load(Ordering::Relaxed) {
                    return;
                }
                state.login = None;
                match result {
                    Ok((q, cams)) => {
                        trace!("login successful cameras={}", cams.len());
                        let empty_local = q.empty_local_list();
                        let q = Arc::new(q);
                        let bookmarks = bookmarks::Store::open(&host, &user, &cams).ok();
                        state.q = Some(q.clone());
                        state.mcp.cameras = cams.clone().into();
                        let (enabled, control) = (state.mcp_enabled, state.mcp_control);
                        state.mcp.configure(enabled, control);
                        state.bookmarks = bookmarks;
                        emit(json!({"type":"connected","cams":cams,"emptyLocal":empty_local}));
                        if let Some(store) = &state.bookmarks {
                            store.publish();
                            store.check(q);
                        } else {
                            emit(json!({"type":"bookmarkError"}));
                        }
                    }
                    Err(e) => {
                        trace!("login failed");
                        emit(json!({"type":"failed","error":e.to_string()}))
                    }
                }
            });
        }
        "forget" => {
            thread::spawn(move || {
                if let (Some(dir), Some(host), Some(user)) =
                    (recent::directory(), m["host"].as_str(), m["user"].as_str())
                {
                    match recent::forget(&dir, host, user) {
                        Ok(rows) => emit(
                            json!({"type":"recent","rows":rows,"forgot":host,"forgotUser":user}),
                        ),
                        Err(_) => emit(
                            json!({"type":"failed","error":"Could not update recent recorders."}),
                        ),
                    }
                }
            });
        }
        "stop" | "freeze" => {
            if m["op"] == "stop" {
                state.histories.remove(&token);
            }
            if let Some(c) = state.jobs.remove(&token) {
                trace!("cancel job={token}");
                c.store(true, Ordering::Relaxed)
            }
        }
        "mcpFrame" => state.mcp.frame(&m),
        "bookmark" => {
            if let Some(store) = &mut state.bookmarks
                && store.edit(&m).is_err()
            {
                emit(json!({"type":"bookmarkError"}));
            }
        }
        "logout" => {
            state.mcp.configure(false, false);
            state.mcp.cameras = Default::default();
            state.bookmarks = None;
            state.histories.clear();
            for (_, c) in state.jobs.drain() {
                c.store(true, Ordering::Relaxed)
            }
            state.q = None;
        }
        "step" => {
            let Some(q) = state.q.clone() else { return };
            let source = m["source"].as_i64().unwrap_or_default();
            let history = state.histories.entry(source).or_default().clone();
            let cancel = Cancel::default();
            state.jobs.insert(token, cancel.clone());
            thread::spawn(move || {
                let result = media::step::run(&q, &m, &history, &cancel);
                STATE.lock().unwrap().jobs.remove(&token);
                if !cancel.load(Ordering::Relaxed) {
                    let mut event = match result {
                        Ok(stamp) => json!({"stamp":stamp}),
                        Err(e) => json!({"error":e.to_string()}),
                    };
                    event["type"] = json!("stepped");
                    event["token"] = json!(token);
                    emit(event);
                }
            });
        }
        "watch" => {
            let Some(q) = state.q.clone() else { return };
            let previous = m["previous"].as_i64().filter(|&id| id > 0).and_then(|id| {
                if let Some(worker) = state.jobs.remove(&id) {
                    worker.store(true, Ordering::Relaxed);
                }
                state.histories.remove(&id)
            });
            let cancel = Cancel::default();
            let history = state.histories.entry(token).or_default().clone();
            state.jobs.insert(token, cancel.clone());
            thread::spawn(move || {
                trace!("watch job={token}");
                if let Err(e) = media::watch(&q, &m, cancel.clone(), history, previous)
                    && !cancel.load(Ordering::Relaxed)
                {
                    trace!("watch failed job={token}");
                    let error = if e.downcast_ref::<u32>() == Some(&0x93010204) {
                        "No recording".to_owned()
                    } else {
                        e.to_string()
                    };
                    emit(json!({"type":"tile","token":token,"error":error}))
                }
                STATE.lock().unwrap().jobs.remove(&token);
            });
        }
        "export" => {
            let Some(q) = state.q.clone() else { return };
            let cancel = Cancel::default();
            state.jobs.insert(token, cancel.clone());
            thread::spawn(move || {
                trace!("export job={token}");
                let result = downloads::export(q, &m, &cancel);
                STATE.lock().unwrap().jobs.remove(&token);
                let (status, error) = match result {
                    Ok(()) => ("Saved", String::new()),
                    Err(_) if cancel.load(Ordering::Relaxed) => ("Cancelled", String::new()),
                    Err(e) => ("Failed", e.to_string()),
                };
                trace!("export job={token} status={status}");
                emit(json!({"type":"export","token":token,"status":status,"error":error}));
            });
        }
        "health" | "alerts" | "alarm" | "motion" | "thumbnail" => {
            let Some(q) = state.q.clone() else { return };
            let cancel = Cancel::default();
            if matches!(m["op"].as_str(), Some("thumbnail" | "health" | "motion")) {
                state.jobs.insert(token, cancel.clone());
            }
            thread::spawn(move || {
                let kind = m["op"].as_str().unwrap();
                let result = match kind {
                    "health" => q.health(&m, &cancel),
                    "motion" => q.motion_window(&m, &cancel),
                    "thumbnail" => q
                        .thumbnail(
                            &m,
                            &cancel,
                            |jpg| media::preview_jpeg(token as i32, jpg),
                            |at, archive| {
                                media::preview_recording(token as i32, at, archive, &cancel)
                            },
                        )
                        .map(|_| json!({"ready":true})),
                    "alarm" => q.alarm(&m),
                    _ => q.alerts(&m),
                };
                if matches!(kind, "thumbnail" | "health" | "motion") {
                    STATE.lock().unwrap().jobs.remove(&token);
                }
                let mut event = result.unwrap_or_else(|e| json!({"error":e.to_string()}));
                if kind == "thumbnail" && event["ready"] != true {
                    event["retryMs"] = json!(q.preview_delay().as_millis());
                }
                event["type"] = json!(kind);
                event["token"] = json!(token);
                emit(event)
            });
        }
        "index" => {
            if *demo::ENABLED {
                demo::index(token)
            } else if let Some(path) = std::env::var_os("QVRPLAY_INDEX") {
                thread::spawn(move || {
                    if let Ok(data) = std::fs::read(path)
                        && let Ok(v) = serde_json::from_slice::<Vec<Value>>(&data)
                    {
                        emit(json!({"type":"index","token":token,"entries":v}));
                    }
                });
            }
        }
        "scan" => {
            let Some(q) = state.q.clone() else { return };
            let cancel = Cancel::default();
            state.jobs.insert(token, cancel.clone());
            thread::spawn(move || {
                trace!("scan job={token}");
                let result = q.scan_calendar(&m, &cancel, |mut day| {
                    day["type"] = json!("found");
                    day["token"] = json!(token);
                    emit(day);
                });
                STATE.lock().unwrap().jobs.remove(&token);
                emit(json!({"type":"scanned","token":token,"incomplete":result.is_err()}));
            });
        }
        _ => {}
    }
}
unsafe extern "C" {
    fn run_ui(qml: *const c_char, window_settings: *const c_char) -> i32;
}
fn print_help() {
    println!(
        "QVR Play {} — desktop viewer for QNAP QVR Pro

Usage: qvrplay [--demo] [--debug]
       qvrplay --mcp
       qvrplay --events

Run without arguments to open the login window.

  --demo         Explore the viewer with offline sample cameras
  --debug        Append diagnostics to qvrplay.log in the current directory
  --mcp          Bridge MCP stdio to the viewer or qvrplay-mcp --listen
                 Enable MCP in the viewer settings first
  --events       Run the HTTPS receiver for QVR event action URLs
                 Set QVRPLAY_BIND, QVRPLAY_CERT, QVRPLAY_KEY,
                 QVRPLAY_SECRET and QVRPLAY_INDEX before starting",
        env!("QVRPLAY_VERSION")
    );
    #[cfg(windows)]
    println!("  --check-onnx   Test ONNX Runtime and exit (add --debug for details)");
    println!(
        "  -h, --help     Show this help and exit
  -V, --version  Print the version and exit

For standalone MCP without a desktop viewer, see qvrplay-mcp --help."
    );
}

fn main() {
    if std::env::args_os()
        .skip(1)
        .any(|arg| arg == "--help" || arg == "-h")
    {
        print_help();
        return;
    }
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--mcp")) {
        unsafe { mcp::mcp_main() };
        return;
    }
    if matches!(std::env::args().nth(1).as_deref(), Some("--version" | "-V")) {
        println!("QVR Play {}", env!("QVRPLAY_VERSION"));
        return;
    }
    #[cfg(target_os = "linux")]
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new(detection::migraphx::ARG))
    {
        if let Err(error) = detection::migraphx::serve() {
            eprintln!("MIGraphX: {error:#}");
            std::process::exit(1);
        }
        return;
    }
    if std::env::args().nth(1).as_deref() == Some("--events") {
        if let Err(e) = events::serve() {
            eprintln!("{e:#}");
            std::process::exit(1)
        }
        return;
    }
    diagnostics::init();
    #[cfg(windows)]
    if std::env::args().nth(1).as_deref() == Some("--check-onnx") {
        if let Err(message) = detection::check_runtime() {
            trace!("{message}");
            std::process::exit(1);
        }
        return;
    }
    qvr::set_logger(diagnostics::write);
    if *demo::ENABLED {
        qvr::install_fixture(demo::response);
    }
    let general = settings::General::startup();
    {
        let mut state = STATE.lock().unwrap();
        state.mcp_enabled = general.mcp;
        state.mcp_control = general.mcp_control;
    }
    let polish: Value =
        serde_json::from_str(include_str!("../ui/pl.json")).expect("Polish catalog");
    emit(
        json!({"type":"settings","version":env!("QVRPLAY_VERSION"),"general":general,"translations":{"pl":polish},"softwareOnly":std::env::var_os("QVRPLAY_SOFTWARE").is_some()}),
    );
    if let Some(dir) = recent::directory()
        && let Ok(rows) = recent::load(&dir)
    {
        emit(json!({"type":"recent","rows":rows}));
    }
    let source = include_str!("../ui/Main.qml");
    #[cfg(feature = "smoke")]
    let source = if let (true, Ok(dir)) = (*demo::ENABLED, std::env::var("QVRPLAY_SMOKE_DIR")) {
        String::from("import QtTest as Test\n")
            + source.trim_end().strip_suffix('}').unwrap()
            + &include_str!("../tests/smoke.qml").replace("OUTPUT_DIR", &json!(dir).to_string())
    } else if *demo::ENABLED
        && let Ok(dir) = std::env::var("QVRPLAY_TEST_MCP")
    {
        source.trim_end().strip_suffix('}').unwrap().to_owned()
            + &include_str!("../tests/mcp.qml").replace("OUTPUT_DIR", &json!(dir).to_string())
    } else if *demo::ENABLED
        && let Ok(provider) = std::env::var("QVRPLAY_TEST_PROVIDER")
    {
        let model = std::env::var("QVRPLAY_TEST_MODEL").expect("Set QVRPLAY_TEST_MODEL");
        source.trim_end().strip_suffix('}').unwrap().to_owned()
            + &include_str!("../tests/inference.qml")
                .replace("EXPECTED_PROVIDER", &json!(provider).to_string())
                .replace("MODEL_PATH", &json!(model).to_string())
    } else if *demo::ENABLED && std::env::var_os("QVRPLAY_BENCH").is_some() {
        source.trim_end().strip_suffix('}').unwrap().replace(
            "id: tile\n",
            "id: tile\n readonly property var sinkForTest: video.videoSink\n",
        ) + include_str!("../tests/benchmark.qml")
    } else {
        source.to_owned()
    };
    if *demo::ENABLED && !(cfg!(feature = "smoke") && std::env::var("QVRPLAY_SMOKE_DIR").is_ok()) {
        emit(json!({"type":"demo"}));
    }
    #[cfg(feature = "smoke")]
    let source = if std::env::var_os("QVRPLAY_PROBE").is_some() && !*demo::ENABLED {
        let mut credentials: Value =
            serde_json::from_reader(std::io::stdin()).expect("Expected JSON on stdin");
        credentials["type"] = json!("probe");
        emit(credentials);
        source.trim_end().strip_suffix('}').unwrap().replace(
            "id: tile\n",
            "id: tile\n readonly property var sinkForTest: video.videoSink\n",
        ) + include_str!("../tests/recorder.qml")
    } else {
        source
    };
    let qml = CString::new(source).unwrap();
    let directory = recent::window_directory();
    let journal = directory
        .as_deref()
        .map(|dir| notifications::start(dir, polish));
    if journal.is_none() && !*demo::ENABLED && std::env::var_os("QVRPLAY_PROBE").is_none() {
        emit(json!({"type":"notificationLogError"}));
    }
    let settings = directory
        .and_then(|dir| CString::new(dir.join("window.ini").as_os_str().as_encoded_bytes()).ok())
        .unwrap_or_default();
    let status = unsafe { run_ui(qml.as_ptr(), settings.as_ptr()) };
    if let Some(worker) = journal {
        notifications::stop(worker);
    }
    let job = STATE.lock().unwrap().model_job.take();
    if let Some(job) = job {
        job.shutdown();
    }
    std::process::exit(status)
}
