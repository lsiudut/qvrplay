//! QVR Pro transport, recording metadata and compressed video packets.
//! Decoding and display belong to the client.
use std::sync::OnceLock;

type Fixture = fn(RequestBuilder) -> Result<Response>;
type Logger = fn(std::fmt::Arguments<'_>);
static FIXTURE: OnceLock<Fixture> = OnceLock::new();
static LOGGER: OnceLock<Logger> = OnceLock::new();

/// Install the offline transport before starting the desktop demo.
pub fn install_fixture(send: Fixture) {
    FIXTURE.set(send).expect("fixture already installed");
}

pub fn set_logger(write: Logger) {
    let _ = LOGGER.set(write);
}

macro_rules! trace {
    ($($arg:tt)*) => {
        if let Some(write) = $crate::LOGGER.get() {
            write(format_args!($($arg)*))
        }
    }
}

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use reqwest::{
    Url,
    blocking::{Client, RequestBuilder, Response},
    redirect,
};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read},
    time::Duration,
};

mod alerts;
mod audio;
pub use audio::Audio;
mod calendar;
mod health;
mod pool;
mod timeline;
use pool::{Pool, Priority, Requests};
use std::sync::atomic::AtomicBool;

#[derive(PartialEq)]
enum CameraSource {
    Local,
    Management,
    Streaming,
    Unavailable,
}

pub struct Qvr {
    pool: Pool,
    channels: Vec<String>,
    camera_source: CameraSource,
    logs_denied: AtomicBool,
    snapshot_denied: std::sync::atomic::AtomicBool,
    http: Client,
    origin: Url,
    sid: String,
    insecure: bool,
}
pub fn address(host: &str) -> Result<Url> {
    ensure!(
        !host.is_empty()
            && !host.contains(['@', '/', '?', '#', '\\'])
            && !host.contains(char::is_whitespace),
        "Enter a host or IP and optional HTTPS port"
    );
    Url::parse(&format!("https://{host}/")).context("Invalid recorder address")
}
fn send(op: &'static str, r: RequestBuilder) -> Result<Response> {
    trace!("{op} request");
    let started = std::time::Instant::now();
    let res = if let Some(fixture) = FIXTURE.get() {
        fixture(r)?
    } else {
        r.send()
            .map_err(|e| {
                trace!(
                    "{op} transport error timeout={} connect={}",
                    e.is_timeout(),
                    e.is_connect()
                );
                if e.is_timeout() {
                    "Request timed out"
                } else {
                    "HTTPS request failed. Check host, port and certificate settings."
                }
            })
            .map_err(anyhow::Error::msg)?
    };
    trace!(
        "{op} HTTP {} elapsed_ms={} length={:?}",
        res.status().as_u16(),
        started.elapsed().as_millis(),
        res.content_length()
    );
    Ok(res)
}

impl<'a> Requests<'a> {
    fn response(self, op: &'static str, r: RequestBuilder) -> Result<(Response, pool::Permit<'a>)> {
        self.response_with(op, r, send)
    }
    fn response_with(
        self,
        op: &'static str,
        r: RequestBuilder,
        mut perform: impl FnMut(&'static str, RequestBuilder) -> Result<Response>,
    ) -> Result<(Response, pool::Permit<'a>)> {
        // Only retry an explicit overload response to a GET. A lost
        // response to an open could already have created a remote session.
        let mut retries =
            if self.priority == Priority::Background || matches!(op, "Login" | "HLS discovery") {
                0
            } else {
                2
            };
        let mut request = r;
        let (res, permit) = loop {
            let permit = self.acquire()?;
            let retry = (retries > 0).then(|| request.try_clone()).flatten();
            let res = perform(op, request).inspect_err(|_| {
                self.pool
                    .disconnected
                    .store(true, std::sync::atomic::Ordering::Relaxed);
            })?;
            if res.status().as_u16() == 401 {
                self.pool
                    .disconnected
                    .store(true, std::sync::atomic::Ordering::Relaxed);
            }
            if matches!(res.status().as_u16(), 429 | 503) {
                let after = res
                    .headers()
                    .get(reqwest::header::RETRY_AFTER)
                    .and_then(|v| v.to_str().ok()?.trim().parse().ok());
                self.pool.busy(after);
                if let Some(next) = retry {
                    trace!("{op} backing off before retry");
                    request = next;
                    retries -= 1;
                    continue;
                }
            }
            break (res, permit);
        };
        if res.status().as_u16() == 403 {
            return Err(anyhow::Error::msg(res.status()).context(format!(
                "{op} denied by QVR (403). Check account permissions."
            )));
        }
        ensure!(
            res.status().is_success(),
            "{op} returned HTTP {}",
            res.status().as_u16()
        );
        Ok((res, permit))
    }
    fn bytes(self, op: &'static str, r: RequestBuilder, max: u64) -> Result<Vec<u8>> {
        let mut v = vec![];
        let (response, _permit) = self.response(op, r)?;
        response
            .take(max + 1)
            .read_to_end(&mut v)
            .map_err(|_| anyhow::anyhow!("Incomplete response"))?;
        ensure!(v.len() as u64 <= max, "Response too large");
        Ok(v)
    }
    fn object(self, op: &'static str, r: RequestBuilder) -> Result<Value> {
        serde_json::from_slice(&self.bytes(op, r, 4 << 20)?).context("Expected QVR Pro JSON")
    }
}
fn session(xml: &str) -> Result<String> {
    let tag = |name: &str| -> Option<&str> {
        let v = xml
            .split_once(&format!("<{name}>"))?
            .1
            .split_once(&format!("</{name}>"))?
            .0
            .trim();
        Some(
            v.strip_prefix("<![CDATA[")
                .and_then(|v| v.strip_suffix("]]>"))
                .unwrap_or(v),
        )
    };
    let sid = tag("authSid").unwrap_or("");
    ensure!(
        tag("authPassed").unwrap_or("1") == "1" && !sid.is_empty(),
        "Login rejected. Check credentials and QVR permissions."
    );
    Ok(sid.to_string())
}
// A viewer can have per-camera grants without management API access.
// These are only identifiers. Every stream still requires the user's NAS SID.
fn local_list(origin: &Url, user: &str) -> Result<Option<Value>> {
    let path = std::env::var_os("QVRPLAY_CAMERAS").unwrap_or_else(|| "qvrplay-cameras.json".into());
    let data = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let list: Value = serde_json::from_slice(&data).context("Invalid local camera list")?;
    let host = list["host"].as_str().context("Camera list requires host")?;
    Ok((address(host)? == *origin && list["user"] == user).then_some(list))
}

fn camera_rows(rows: &Value) -> Vec<Value> {
    let mut cams = vec![];
    let Some(rows) = rows.as_array() else {
        return cams;
    };
    for c in rows {
        let Some(id) = c["guid"].as_str() else {
            continue;
        };
        if id.is_empty()
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
        {
            continue;
        }
        let fps = c["frame_rate_setting"]
            .as_str()
            .and_then(|s| s.parse().ok())
            .or_else(|| c["frame_rate_setting"].as_u64())
            .unwrap_or(25)
            .clamp(1, 120);
        let streams = c["streams"].as_u64().or_else(|| {
            c["stream_state"]
                .as_array()
                .filter(|v| !v.is_empty())
                .map(|v| v.len() as u64)
        });
        cams.push(json!({"id":id,"connection":health::connection(c),"streams":streams,"name":c["name"].as_str().unwrap_or(id),"fps":fps,"resolution":c["video_resolution_setting"].as_str().unwrap_or("")}));
    }
    cams
}

impl Qvr {
    /// Consumed by long-lived clients that can renew their own credentials.
    pub fn take_disconnect(&self) -> bool {
        self.pool
            .disconnected
            .swap(false, std::sync::atomic::Ordering::Relaxed)
    }

    fn session_status(&self, result: Result<()>) -> Result<()> {
        result.inspect_err(|error| {
            if matches!(error.downcast_ref::<u32>(), Some(0x93010006 | 0x93000005)) {
                self.pool
                    .disconnected
                    .store(true, std::sync::atomic::Ordering::Relaxed);
            }
        })
    }

    pub fn set_request_limit(&self, limit: usize) {
        self.pool.set_limit(limit);
    }

    pub fn login(
        host: &str,
        user: &str,
        pw: &str,
        insecure: bool,
        limit: usize,
    ) -> Result<(Self, Vec<Value>)> {
        Self::login_with_cancel(host, user, pw, insecure, limit, &AtomicBool::new(false))
    }

    pub fn login_with_cancel(
        host: &str,
        user: &str,
        pw: &str,
        insecure: bool,
        limit: usize,
        cancel: &AtomicBool,
    ) -> Result<(Self, Vec<Value>)> {
        let origin = address(host)?;
        let http = Client::builder()
            .https_only(true)
            .no_proxy()
            .redirect(redirect::Policy::none())
            .danger_accept_invalid_certs(insecure)
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(18))
            .build()?;
        let login = http.post(origin.join("cgi-bin/authLogin.cgi")?).form(&[
            ("user", user),
            ("pwd", &STANDARD.encode(pw)),
            ("serviceKey", "1"),
        ]);
        let pool = Pool::new(limit);
        let sid = session(&String::from_utf8_lossy(
            &pool
                .requests(Priority::Playback, Some(cancel))
                .bytes("Login", login, 1 << 20)?,
        ))?;
        let mut q = Self {
            pool,
            http,
            origin,
            sid,
            insecure,
            channels: vec![],
            camera_source: CameraSource::Unavailable,
            logs_denied: Default::default(),
            snapshot_denied: Default::default(),
        };
        // A valid session is independent of the recorder's management APIs.
        // A matching local list is authoritative, even when it is empty.
        let cams = match local_list(&q.origin, user) {
            Ok(None) => q.discover(cancel),
            Ok(Some(list)) => {
                q.camera_source = CameraSource::Local;
                trace!("using scoped local camera list");
                camera_rows(&list["datas"])
            }
            Err(_) => {
                q.camera_source = CameraSource::Local;
                trace!("could not read local camera list");
                vec![]
            }
        };
        q.channels = cams
            .iter()
            .filter_map(|c| c["id"].as_str().map(str::to_owned))
            .collect();
        ensure!(
            !cancel.load(std::sync::atomic::Ordering::Relaxed),
            "Login cancelled"
        );
        Ok((q, cams))
    }

    fn discover(&mut self, cancel: &AtomicBool) -> Vec<Value> {
        let requests = self.pool.requests(Priority::Background, Some(cancel));
        let list = self
            .camera_list()
            .and_then(|r| requests.object("Camera list", r));
        if let Ok(list) = list {
            let cameras = camera_rows(&list["datas"]);
            if !cameras.is_empty() {
                self.camera_source = CameraSource::Management;
                return cameras;
            }
        }
        // Streaming Output has its own permissions. Do not poll camera/list
        // for status if only the streaming channel list was accessible.
        if !self.preview_delay().is_zero() {
            return vec![];
        }
        trace!("Camera discovery unavailable or empty, checking streaming channels");
        let cameras = self
            .get("qshare/StreamingOutput/channels")
            .and_then(|r| requests.object("Streaming channels", r))
            .map(|list| camera_rows(&list["channels"]))
            .unwrap_or_default();
        if !cameras.is_empty() {
            self.camera_source = CameraSource::Streaming;
        }
        cameras
    }

    pub fn empty_local_list(&self) -> bool {
        self.camera_source == CameraSource::Local && self.channels.is_empty()
    }

    fn camera_list(&self) -> Result<RequestBuilder> {
        Ok(self.get("camera/list")?.query(&[("ver", "1.1.0")]))
    }
    fn get(&self, path: &str) -> Result<RequestBuilder> {
        Ok(self
            .http
            .get(self.origin.join(&format!("qvrpro/{path}"))?)
            .query(&[("sid", &self.sid)]))
    }
    fn media_url(&self, base: &Url, path: &str) -> Result<Url> {
        let mut url = base.join(path)?;
        ensure!(
            matches!(url.scheme(), "http" | "https")
                && url.host() == self.origin.host()
                && url.username().is_empty()
                && url.password().is_none(),
            "Refused external media location"
        );
        if url.scheme() == "http" {
            url.set_scheme("https").ok();
            url.set_port(self.origin.port()).ok();
        }
        ensure!(
            url.origin() == self.origin.origin(),
            "Media needs same-origin HTTPS"
        );
        Ok(url)
    }
    pub fn direct(&self, id: &str, stream: u8, cancel: &AtomicBool) -> Result<BufReader<Response>> {
        let r = self
            .get("streaming/getstream.cgi")?
            .query(&[("ch_sid", id), ("stream_id", &stream.to_string())]);
        let (res, _permit) = self
            .pool
            .requests(Priority::Playback, Some(cancel))
            .response("Direct stream", r)?;
        let mut reader = BufReader::new(res);
        self.session_status(stream_status("Direct stream", &mut reader))?;
        Ok(reader)
    }
    pub fn live(&self, id: &str, stream: u8, cancel: &AtomicBool) -> Result<Url> {
        let path = format!("qvrpro/qshare/StreamingOutput/channel/{id}/stream/{stream}/liveStream");
        let v = self
            .pool
            .requests(Priority::Playback, Some(cancel))
            .object(
                "HLS discovery",
                self.http
                    .post(self.origin.join(&path)?)
                    .query(&[("sid", &self.sid)])
                    .json(&json!({"protocol":"hls"})),
            )?;
        let uris = &v["resourceUris"];
        let uri = uris
            .as_str()
            .or_else(|| uris[0].as_str())
            .context("HLS unavailable. Check QVR streaming permissions.")?;
        self.media_url(&self.origin, uri)
    }
    pub fn playlist(&self, url: &mut Url, cancel: &AtomicBool) -> Result<Vec<(u64, Url)>> {
        for _ in 0..3 {
            let text =
                String::from_utf8(self.pool.requests(Priority::Playback, Some(cancel)).bytes(
                    "Playlist",
                    self.http.get(url.clone()),
                    1 << 20,
                )?)?;
            let (mut seq, mut master) = (0u64, false);
            let mut list = vec![];
            ensure!(
                text.trim_start().starts_with("#EXTM3U"),
                "Invalid HLS playlist"
            );
            for s in text.lines().map(str::trim) {
                if let Some(n) = s.strip_prefix("#EXT-X-MEDIA-SEQUENCE:") {
                    seq = n.parse()?
                }
                if s.starts_with("#EXT-X-STREAM-INF:") {
                    master = true
                }
                if s.starts_with("#EXT-X-MAP:")
                    || s.starts_with("#EXT-X-KEY:")
                    || s.starts_with("#EXT-X-BYTERANGE:")
                {
                    bail!("Requires plain MPEG-TS segments over HTTPS")
                }
                if s.is_empty() || s.starts_with('#') {
                    continue;
                }
                let u = self.media_url(url, s)?;
                if master {
                    *url = u;
                    break;
                }
                list.push((seq, u));
                seq = seq.saturating_add(1);
            }
            if !master {
                return Ok(list);
            }
        }
        bail!("Nested HLS playlists")
    }
    pub fn segment(&self, url: Url, cancel: &AtomicBool) -> Result<Vec<u8>> {
        self.pool.requests(Priority::Playback, Some(cancel)).bytes(
            "Segment",
            self.http.get(url),
            32 << 20,
        )
    }
    pub fn archive(
        &self,
        id: &str,
        start: i64,
        end: i64,
        cancel: &AtomicBool,
    ) -> Result<Archive<'_>> {
        self.recording(
            id,
            start,
            end,
            "0",
            self.pool.requests(Priority::Playback, Some(cancel)),
        )
    }
    pub fn background_archive(
        &self,
        id: &str,
        start: i64,
        end: i64,
        cancel: &AtomicBool,
    ) -> Result<Archive<'_>> {
        self.recording(
            id,
            start,
            end,
            "0",
            self.pool.requests(Priority::Background, Some(cancel)),
        )
    }
    fn recording(
        &self,
        id: &str,
        start: i64,
        end: i64,
        kind: &str,
        requests: Requests<'_>,
    ) -> Result<Archive<'_>> {
        let r = self
            .get("apis/qplay.cgi")?
            .query(&[
                ("ver", "v1"),
                ("cmd", "open"),
                ("ch_sid", id),
                ("query_type", "0"),
                ("start_time", &start.to_string()),
                ("end_time", &end.to_string()),
                ("recording_type", kind),
                ("stream_id", "255"),
                ("alarm_stream_id", "255"),
                ("data_type", "1"),
            ])
            .timeout(Duration::from_secs(10));
        let reply = String::from_utf8(requests.bytes("Replay open", r, 4096)?)?;
        let mut lines = reply.split_whitespace();
        let code = lines.next().unwrap_or_default();
        if code.parse::<i64>().ok().map(|n| n as u32) == Some(0x93010007) {
            self.pool.busy(None);
        }
        self.session_status(check_status("Replay open", code))?;
        let token = lines.next().context("Missing playback session")?.to_owned();
        let session = PlaybackSession { q: self, token };
        let token = &session.token;
        // Fetch without the recorder's real-time pacing so decoder pre-roll
        // can catch up to the shared playhead on every camera.
        for (cmd, arg, value) in [("timecontrol", "enable", "0"), ("play", "speed", "100")] {
            let reply = requests.bytes(
                cmd,
                self.get("apis/qplay.cgi")?.query(&[
                    ("ver", "v1"),
                    ("cmd", cmd),
                    ("session", token.as_str()),
                    (arg, value),
                ]),
                1024,
            )?;
            self.session_status(check_status(cmd, &String::from_utf8_lossy(&reply)))?;
        }
        let (data, _permit) = requests.response(
            "Replay get",
            self.get("apis/qplay.cgi")?
                .query(&[("ver", "v1"), ("cmd", "get"), ("session", token.as_str())])
                .timeout(Duration::from_secs(180)),
        )?;
        // Release the setup permit before session cleanup, even if the
        // status line fails. Cleanup must work with a pool of one.
        let mut data = BufReader::new(data);
        let status = stream_status("Replay get", &mut data);
        drop(_permit);
        self.session_status(status)?;
        Ok(Archive {
            packets: PacketReader::new("Replay"),
            data,
            _session: session,
        })
    }
}
pub struct Archive<'a> {
    packets: PacketReader,
    data: BufReader<Response>,
    _session: PlaybackSession<'a>,
}
struct PlaybackSession<'a> {
    q: &'a Qvr,
    token: String,
}
impl Archive<'_> {
    pub fn next_frame(&mut self) -> Result<Option<Frame>> {
        self.next_with_audio(None)
    }
    pub fn next_with_audio(
        &mut self,
        mut sink: Option<&mut dyn FnMut(Audio)>,
    ) -> Result<Option<Frame>> {
        loop {
            match self.data.fill_buf()?.first() {
                None | Some(0) => return Ok(None),
                Some(b'\n') => {
                    return Ok(packet(&mut self.data)?.map(|(stamp, bytes)| Frame {
                        stamp,
                        hevc: false,
                        bytes,
                    }));
                }
                _ => {
                    if let Some(f) = self.packets.read_with_audio(&mut self.data, &mut sink)? {
                        return Ok(Some(f));
                    }
                }
            }
        }
    }
}
impl Drop for PlaybackSession<'_> {
    fn drop(&mut self) {
        if let Ok(r) = self.q.get("apis/qplay.cgi") {
            let result = self.q.pool.requests(Priority::Close, None).bytes(
                "Replay close",
                r.query(&[("ver", "v1"), ("cmd", "close"), ("session", &self.token)])
                    .timeout(Duration::from_secs(3)),
                1024,
            );
            match result {
                Ok(data) if !data.is_empty() => {
                    let _ = check_status("Replay close", &String::from_utf8_lossy(&data));
                }
                Err(_) => trace!("Replay close failed"),
                _ => {}
            }
        }
    }
}
// QVR Pro SDK getstream.cgi interleaves audio and video. Only the
// compressed access unit goes to libavcodec. Discard OSD metadata locally.
pub struct Frame {
    pub stamp: i64,
    pub hevc: bool,
    pub bytes: Vec<u8>,
}
// Keep only structural metadata for diagnostics. Never log the full header
// (it may contain a camera name), payload, media URL, or absolute timestamp.
#[derive(Clone, Copy, Debug)]
struct Header {
    code: [u8; 4],
    extra: u32,
    size: u32,
}
impl Header {
    fn parse(bytes: &[u8; 56]) -> Self {
        Self {
            code: bytes[..4].try_into().unwrap(),
            extra: u32::from_le_bytes(bytes[48..52].try_into().unwrap()),
            size: u32::from_le_bytes(bytes[52..56].try_into().unwrap()),
        }
    }
    fn label(self) -> String {
        if self
            .code
            .iter()
            .all(|c| c.is_ascii_alphanumeric() || *c == b' ')
        {
            String::from_utf8_lossy(&self.code).into_owned()
        } else {
            format!("0x{:08X}", u32::from_be_bytes(self.code))
        }
    }
}
impl std::fmt::Display for Header {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "fourcc={} extra={} size={}",
            self.label(),
            self.extra,
            self.size
        )
    }
}
pub struct PacketReader {
    audio: audio::Decoder,
    source: &'static str,
    count: u64,
    previous: Option<Header>,
}
impl PacketReader {
    pub fn new(source: &'static str) -> Self {
        Self {
            source,
            count: 0,
            previous: None,
            audio: Default::default(),
        }
    }
    pub fn read(&mut self, reader: &mut impl Read) -> Result<Option<Frame>> {
        self.read_with_audio(reader, &mut None)
    }
    pub fn read_with_audio(
        &mut self,
        reader: &mut impl Read,
        sink: &mut Option<&mut dyn FnMut(Audio)>,
    ) -> Result<Option<Frame>> {
        let mut h = [0; 56];
        reader
            .read_exact(&mut h)
            .context("Stream ended before frame header")?;
        self.count += 1;
        let info = Header::parse(&h);
        let mut tag = info.code;
        tag.make_ascii_lowercase();
        let audio = matches!(
            tag.as_slice(),
            b"g726"
                | b"q726"
                | b"faac"
                | b"g711"
                | b"pcm "
                | b"pcm\0"
                | b"0aac"
                | b"a711"
                | b"qaac"
        );
        let hevc = matches!(tag.as_slice(), b"q265" | b"h265" | b"hevc");
        let supported = audio || hevc || matches!(&tag, b"q264" | b"h264");
        if self.count <= 6 || !supported {
            trace!("{} packet={} {}", self.source, self.count, info);
        }
        if !supported {
            if let Some(previous) = self.previous {
                trace!("{} unknown packet type following {previous}", self.source);
            }
            bail!(
                "{} · unknown QVR packet {} at #{}",
                self.source,
                info.label(),
                self.count
            )
        }
        self.previous = Some(info);
        let stamp = i64::from_le_bytes(h[16..24].try_into().unwrap());
        // QVR Pro counts the additional header in the wire length for both
        // video and audio (e.g. G711 with extra=8, size=2008). The older SDK
        // layout sets extra=0 and puts 8 audio format bytes outside the size.
        let size = info
            .size
            .checked_sub(info.extra)
            .context("Invalid QVR packet header length")? as usize;
        ensure!(
            info.extra <= 1 << 20 && size <= 16 << 20,
            "Oversized QVR packet"
        );
        if audio
            && matches!(info.extra, 0 | 8)
            && size <= 192000
            && let Some(sink) = sink
        {
            let mut format = [0; 8];
            reader.read_exact(&mut format)?;
            let mut bytes = vec![0; size];
            reader.read_exact(&mut bytes)?;
            if let Some(frame) = self.audio.decode(tag, stamp, format, &bytes) {
                sink(frame);
            }
            return Ok(None);
        }
        let discard = if audio {
            u64::from(info.size) + if info.extra == 0 { 8 } else { 0 }
        } else {
            u64::from(info.extra)
        };
        ensure!(
            std::io::copy(&mut reader.take(discard), &mut std::io::sink())? == discard,
            "Truncated QVR packet"
        );
        if audio || size == 0 {
            return Ok(None);
        }
        let mut bytes = vec![0; size];
        reader
            .read_exact(&mut bytes)
            .context("Truncated video data")?;
        Ok(Some(Frame { stamp, hevc, bytes }))
    }
}
fn check_status(op: &str, raw: &str) -> Result<()> {
    let code = raw
        .trim()
        .parse::<i64>()
        .ok()
        .filter(|v| (i32::MIN as i64..=u32::MAX as i64).contains(v))
        .map(|n| n as u32);
    let Some(code) = code else {
        trace!("{op} invalid status");
        bail!("{op} returned an unexpected response")
    };
    trace!("{op} QVR code=0x{code:08X}");
    let reason = match code {
        0 => return Ok(()),
        0x93010002 => "Could not open playback session",
        0x93010006 | 0x93000005 => "Session authentication failed",
        0x93010007 | 0x93000002 => "Session limit reached",
        0x93010204 => "No recording in this interval",
        0x93000003 => "Stream is not ready",
        0x93000004 => "Stream failed to start",
        0xB1000002 => "Insufficient permissions",
        _ => "Recorder rejected request",
    };
    // Keep the numeric code for callers that distinguish an empty interval
    // from a transport or permission failure.
    Err(anyhow::anyhow!(code).context(format!("{op} · {reason} (0x{code:08X})")))
}
fn stream_status(op: &str, reader: &mut impl BufRead) -> Result<()> {
    for _ in 0..2 {
        let mut line = String::new();
        reader.take(48).read_line(&mut line)?;
        ensure!(line.ends_with('\n'), "{op} missing status line");
        if !line.trim().is_empty() {
            return check_status(op, &line);
        }
    }
    bail!("{op} empty status")
}
fn number(input: &mut impl BufRead) -> Result<i64> {
    let mut line = String::new();
    input.take(32).read_line(&mut line)?;
    ensure!(line.ends_with('\n'), "Invalid q264 header");
    Ok(line.trim().parse()?)
}
fn packet(input: &mut impl BufRead) -> Result<Option<(i64, Vec<u8>)>> {
    match input.fill_buf()?.first() {
        None | Some(0) => return Ok(None),
        Some(b'\n') => input.consume(1),
        _ => bail!("Unsupported QVR packet"),
    }
    let stamp = number(input)?;
    let _size = number(input)?;
    let mut header = [0; 76];
    input.read_exact(&mut header)?;
    ensure!(&header[12..16] == b"q264", "Expected H.264 recording");
    let len = u64::from_le_bytes(header[68..76].try_into().unwrap());
    ensure!((1..=16 << 20).contains(&len), "Invalid H.264 frame size");
    let mut data = vec![0; len as usize];
    input.read_exact(&mut data)?;
    Ok(Some((stamp, data)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn busy_recorder_retries_and_releases_the_single_slot() {
        let pool = Pool::new(1);
        let requests = pool.requests(Priority::Playback, None);
        let client = Client::new();
        let mut count = 0;
        let start = std::time::Instant::now();
        let (_, permit) = requests
            .response_with(
                "Replay open",
                client.get("https://example.invalid"),
                |_, _| {
                    count += 1;
                    let status = if count == 1 { 503 } else { 200 };
                    Ok(http::Response::builder()
                        .status(status)
                        .body(Vec::<u8>::new())
                        .unwrap()
                        .into())
                },
            )
            .unwrap();
        assert_eq!(count, 2);
        assert!(start.elapsed() >= Duration::from_secs(1));
        drop(permit);
        let mut calls = 0;
        assert!(
            pool.requests(Priority::Background, None)
                .response_with(
                    "Replay open",
                    client.get("https://example.invalid"),
                    |_, _| {
                        calls += 1;
                        Ok(http::Response::builder()
                            .status(429)
                            .body(Vec::<u8>::new())
                            .unwrap()
                            .into())
                    }
                )
                .is_err()
        );
        assert_eq!(calls, 1);
    }
    #[test]
    fn sdk_media() {
        let mut h = [0; 56];
        h[..4].copy_from_slice(b"FAAC");
        h[52] = 2;
        let mut stream = b"0\n".to_vec();
        stream.extend(h);
        stream.extend([0; 10]);
        h[..4].copy_from_slice(b"Q264");
        h[48] = 3;
        h[52] = 5;
        h[16] = 42;
        stream.extend(h);
        stream.extend([0, 0, 0, 7, 9]);
        let mut input = stream.as_slice();
        stream_status("stream", &mut input).unwrap();
        let mut packets = PacketReader::new("test");
        assert!(packets.read(&mut input).unwrap().is_none());
        let frame = packets.read(&mut input).unwrap().unwrap();
        assert_eq!(frame.bytes, [7, 9]);
        assert_eq!(frame.stamp, 42);
        assert!(input.is_empty());
    }
    #[test]
    fn interleaved_g711_keeps_live_and_replay_aligned() {
        for (code, audio_size) in [(b"q264", 4008u32), (b"q265", 2008u32)] {
            for extra in [0u8, 48] {
                let mut stream = Vec::new();
                for stamp in [1, 2] {
                    let mut audio = [0; 56];
                    audio[..4].copy_from_slice(b"G711");
                    audio[48] = 8;
                    audio[52..56].copy_from_slice(&audio_size.to_le_bytes());
                    stream.extend(audio);
                    stream.extend(vec![0; audio_size as usize]);

                    let mut video = [0; 56];
                    video[..4].copy_from_slice(code);
                    video[16] = stamp;
                    video[48] = extra;
                    video[52] = extra + 3;
                    stream.extend(video);
                    stream.extend(vec![0; extra as usize]);
                    stream.extend([1, 2, 3]);
                }
                let mut input = stream.as_slice();
                let mut packets = PacketReader::new("test");
                for stamp in [1, 2] {
                    assert!(packets.read(&mut input).unwrap().is_none());
                    let frame = packets.read(&mut input).unwrap().unwrap();
                    assert_eq!(frame.stamp, stamp);
                    assert_eq!(frame.hevc, code == b"q265");
                    assert_eq!(frame.bytes, [1, 2, 3]);
                }
                assert!(input.is_empty());
            }
        }
    }
    #[test]
    fn unknown_packet_diagnostics() {
        let mut h = [0; 56];
        h[..4].copy_from_slice(b"ABCD");
        h[24..32].copy_from_slice(b"secret42");
        let mut packets = PacketReader::new("Replay");
        let err = packets.read(&mut h.as_slice()).err().unwrap().to_string();
        assert_eq!(err, "Replay · unknown QVR packet ABCD at #1");
        assert!(!Header::parse(&h).to_string().contains("secret42"));
        h[0] = b'\n';
        assert_eq!(Header::parse(&h).label(), "0x0A424344");
    }
    #[test]
    fn cgi_status() {
        assert!(stream_status("stream", &mut b"\n0\n".as_slice()).is_ok());
        let msg = check_status("Replay", &(0x93010006u32 as i32).to_string())
            .unwrap_err()
            .to_string();
        assert!(msg.contains("authentication"));
        assert!(
            !check_status("Replay", "secret")
                .unwrap_err()
                .to_string()
                .contains("secret")
        );
    }
    #[test]
    fn discovery_accepts_minimal_channels_and_skips_unusable_rows() {
        let cams = camera_rows(&json!([
            {"guid":"A_1-2","name":"Entrance"}, {"guid":"../bad"}, {}, {"guid":""}
        ]));
        assert_eq!(cams.len(), 1);
        assert_eq!(cams[0]["id"], "A_1-2");
        assert_eq!(cams[0]["connection"], "Unknown");
        assert_eq!(cams[0]["fps"], 25);
        assert!(camera_rows(&Value::Null).is_empty());
    }

    #[test]
    fn only_authority() {
        for bad in ["", "http://host", "a@b", "a/b", "a?b", "a#b"] {
            assert!(address(bad).is_err())
        }
        assert_eq!(address("[::1]:8443").unwrap().scheme(), "https");
    }
    #[test]
    fn same_origin_media() {
        let q = Qvr {
            pool: Pool::new(4),
            http: Client::new(),
            origin: address("nas.test:8443").unwrap(),
            sid: "demo".into(),
            insecure: false,
            channels: vec![],
            camera_source: CameraSource::Unavailable,
            logs_denied: Default::default(),
            snapshot_denied: Default::default(),
        };
        let base = q.origin.join("/feed/index.m3u8").unwrap();
        for bad in [
            "file:///etc/hosts",
            "https://nas.test/a",
            "//other.test/media",
            "https://user@nas.test:8443/a",
        ] {
            assert!(q.media_url(&base, bad).is_err())
        }
        assert_eq!(
            q.media_url(&base, "http://nas.test:8080/a")
                .unwrap()
                .as_str(),
            "https://nas.test:8443/a"
        );
        assert_eq!(q.media_url(&base, "seg.ts").unwrap().path(), "/feed/seg.ts");
    }
    #[test]
    fn invalid_headers() {
        assert!(packet(&mut b"not a packet".as_slice()).is_err());
        assert!(packet(&mut b"\n99999999999999999999999999999999999\n".as_slice()).is_err());
        assert!(packet(&mut b"\0".as_slice()).unwrap().is_none());
    }
    #[test]
    fn login_status() {
        assert_eq!(
            session("<authSid><![CDATA[abc]]></authSid>").unwrap(),
            "abc"
        );
        assert!(session("<authPassed>0</authPassed><authSid>abc</authSid>").is_err());
    }
    #[test]
    fn bounded_frames() {
        let mut v = b"\n123\n80\n".to_vec();
        let mut h = [0; 76];
        h[12..16].copy_from_slice(b"q264");
        h[68] = 4;
        v.extend(h);
        assert!(packet(&mut v.as_slice()).is_err());
        v.extend([1, 2, 3, 4]);
        assert_eq!(
            packet(&mut v.as_slice()).unwrap().unwrap(),
            (123, vec![1, 2, 3, 4])
        );
        v[8 + 75] = 255;
        assert!(packet(&mut v.as_slice()).is_err());
    }
}
