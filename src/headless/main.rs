//! Standalone MCP server. Only startup may select recorders or access passwords.
//! No tools for login, filesystem access or changing the recorder configuration.
mod cli;
mod frames;
mod socket;

use anyhow::{Context, Result, bail, ensure};
use cli::Login;
use qvrplay_client::{
    cameras::Cameras,
    protocol::{self, Server, text},
    sessions,
};
use qvrplay_core::Qvr;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

struct Endpoint {
    login: Login,
    q: Qvr,
    cameras: Cameras,
    pictures: qvrplay_client::pictures::Cache,
    retry_after: Option<Instant>,
    generation: u64,
}

impl Login {
    fn connect(&self) -> Result<(Qvr, Vec<Value>)> {
        let r = &self.row;
        Qvr::login(&r.host, &r.user, &self.password, r.allow, r.parallel)
            .with_context(|| format!("Could not sign in to {}", r.label()))
    }
}

impl Endpoint {
    fn session_id(&self) -> String {
        static START: std::sync::LazyLock<i64> = std::sync::LazyLock::new(protocol::now);
        format!("{}-{}-{}", std::process::id(), *START, self.generation)
    }
    fn changed(&self, args: &Value) -> bool {
        args["session_id"]
            .as_str()
            .is_some_and(|id| id != self.session_id())
    }
    fn expired() -> Value {
        response(
            json!({"code":"SESSION_CHANGED","error":"Session changed. Call list_cameras again."}),
        )
    }
    fn connect(login: Login) -> Result<Self> {
        let (q, cameras) = login.connect()?;
        Ok(Self {
            login,
            q,
            cameras: cameras.into(),
            pictures: Default::default(),
            retry_after: None,
            generation: next_generation(),
        })
    }
    fn reconnect(&mut self) -> Result<()> {
        if self.retry_after.is_some_and(|t| t > Instant::now()) {
            bail!("Recorder disconnected. Retry shortly.")
        }
        let result = self.login.connect();
        self.retry_after = Some(Instant::now() + Duration::from_secs(10));
        let (q, cameras) =
            result.map_err(|_| anyhow::anyhow!("Recorder unavailable. Retry shortly."))?;
        self.generation = next_generation();
        self.q = q;
        self.cameras.refresh(cameras);
        self.pictures = Default::default();
        self.retry_after = None;
        Ok(())
    }
    fn query(&self, name: &str, args: &Value) -> Result<Value> {
        if name == "list_cameras" {
            return Ok(response(
                json!({"now":protocol::now(),"session":self.login.row.label(),
                "cameras":self.cameras.rows(),"viewer_control":false,"session_id":self.session_id()}),
            ));
        }
        protocol::review(
            &self.q,
            &Default::default(),
            name,
            args,
            frames::frame,
            frames::scan,
            &self.pictures,
        )
    }
    fn call(&mut self, name: &str, mut args: Value) -> Result<Value> {
        if self.retry_after.is_some() {
            self.reconnect()?;
        }
        if self.changed(&args) {
            return Ok(Self::expired());
        }
        if let Err(error) = self.cameras.resolve(&mut args) {
            return Ok(
                json!({"isError":true,"content":[text(error.clone())],"structuredContent":error}),
            );
        }
        let result = self.query(name, &args);
        // A missing recording or unavailable permission isn't a disconnect.
        // Never repeat a mutating operation. Every headless tool is read-only.
        if self.q.take_disconnect()
            && (result.is_err()
                || name == "camera_health"
                || (name == "list_cameras" && self.cameras.rows().is_empty()))
        {
            self.reconnect()?;
            if self.changed(&args) {
                return Ok(Self::expired());
            }
            // Retry only the original ID, even if discovery order or names changed.
            if let Some(id) = args["camera"].as_str() {
                ensure!(
                    self.cameras.rows().iter().any(|c| c["id"] == id),
                    "Camera unavailable after reconnect. Call list_cameras again."
                );
            }
            return self.query(name, &args);
        }
        result
    }
}

const VERSION: &str = match option_env!("QVRPLAY_VERSION") {
    Some(version) => version,
    None => env!("CARGO_PKG_VERSION"),
};

fn next_generation() -> u64 {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

fn response(value: Value) -> Value {
    json!({"isError":value["error"].is_string(),"content":[text(value.clone())],"structuredContent":value})
}

struct Host {
    server: Server,
    labels: Vec<String>,
    endpoints: std::sync::Mutex<Vec<Endpoint>>,
}
impl Host {
    fn call(&self, params: &Value) -> Result<Value> {
        let (name, args) = protocol::validate(&self.server.tools, params)?;
        if name == "list_sessions" {
            return Ok(response(json!({"sessions":self.labels})));
        }
        let Ok(mut endpoints) = self.endpoints.try_lock() else {
            return Ok(response(
                json!({"code":"VIEWER_BUSY","error":"Recorder busy. Retry shortly."}),
            ));
        };
        if name == "get_status" {
            let mut data = json!({"connected":true,"signed_in":endpoints.iter().all(|e|e.retry_after.is_none()),"headless":true,
                "viewer_pid":std::process::id(),"viewer_version":VERSION,"viewer_control":false,
                "sessions":self.labels,"camera_count":endpoints.iter().map(|e|e.cameras.rows().len()).sum::<usize>()});
            if endpoints.len() == 1 {
                data["session_id"] = json!(endpoints[0].session_id());
                data["session_generation"] = json!(endpoints[0].generation);
            }
            return Ok(response(data));
        }
        let ep = match args["session"].as_str() {
            Some(label) => endpoints
                .iter_mut()
                .find(|e| e.login.row.label() == label)
                .context("Unknown session")?,
            None if endpoints.len() == 1 => &mut endpoints[0],
            None => bail!("Select a session"),
        };
        ep.call(name, args)
    }
}

fn run() -> Result<()> {
    let opts = cli::parse()?;
    if opts.bridge {
        return socket::bridge();
    }
    let dir = qvrplay_client::directory("XDG_STATE_HOME", ".local/state");
    let rows = if opts.temporary && opts.force {
        vec![]
    } else {
        dir.as_deref()
            .map(sessions::load)
            .transpose()?
            .unwrap_or_default()
    };
    if opts.list {
        cli::list(&rows);
        return Ok(());
    }
    let mut logins: Vec<Login> = Vec::new();
    for input in opts.endpoints {
        let login = cli::resolve(input, &rows, opts.force, opts.temporary)?;
        ensure!(
            !logins
                .iter()
                .any(|x| x.row.label().eq_ignore_ascii_case(&login.row.label())
                    || x.row.matches(&login.row.host, &login.row.user)),
            "Duplicate session or name"
        );
        logins.push(login);
    }
    // Fail on a conflicting viewer before opening any new recorder sessions.
    let listener = opts.listen.then(socket::bind).transpose()?;
    let endpoints = logins
        .into_iter()
        .map(Endpoint::connect)
        .collect::<Result<Vec<_>>>()?;
    if !opts.temporary {
        for ep in &endpoints {
            ep.login.persist(
                dir.as_deref()
                    .context("Set HOME or XDG_STATE_HOME to save sessions")?,
            )?;
        }
    }
    if opts.save_only {
        return Ok(());
    }
    let labels: Vec<_> = endpoints.iter().map(|e| e.login.row.label()).collect();
    let host = Host {
        server: protocol::headless_server(&labels, VERSION),
        labels,
        endpoints: std::sync::Mutex::new(endpoints),
    };
    if let Some(listener) = listener {
        return socket::serve(listener, host);
    }
    host.server.serve(|params| host.call(params));
    Ok(())
}
fn main() {
    if let Err(e) = run() {
        eprintln!("qvrplay-mcp: {e:#}");
        std::process::exit(1);
    }
}
