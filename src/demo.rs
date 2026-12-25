// Offline fixture: return QVR-shaped HTTP bodies without opening a socket.
use crate::mux::{self, Container};
use anyhow::{Context, Result, bail};
use reqwest::blocking::{RequestBuilder, Response};
use serde_json::json;
use std::{
    io::Cursor,
    sync::LazyLock,
    time::{SystemTime, UNIX_EPOCH},
};

pub static ENABLED: LazyLock<bool> = LazyLock::new(|| std::env::args().any(|a| a == "--demo"));
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64
}
// Two seconds of synthetic Annex B video with access unit delimiters.
// Reuse the same bytes for recorded frames and the simulated HLS stream.
const VIDEO: &[u8] = include_bytes!("../assets/demo.h264");
static TS: LazyLock<Result<Vec<u8>>> = LazyLock::new(|| {
    let mut output = Cursor::new(Vec::new());
    let mut data = Some(VIDEO.to_vec());
    mux::write(&mut output, Container::TransportStream, false, 10, || {
        Ok(data.take())
    })?;
    Ok(output.into_inner())
});

static FRAMES: LazyLock<Vec<&[u8]>> = LazyLock::new(|| {
    let data = VIDEO;
    let mut offsets: Vec<_> = data
        .windows(5)
        .enumerate()
        .filter(|(_, w)| *w == [0, 0, 0, 1, 9])
        .map(|(i, _)| i)
        .collect();
    offsets.push(data.len());
    offsets.windows(2).map(|p| &data[p[0]..p[1]]).collect()
});
pub fn index(token: i64) {
    let t = now() / 20000 * 20000;
    let mut items = vec![];
    for i in 0..4 {
        let id = format!("demo{i}");
        items.push(json!({"id":id,"start":t-86_400_000*(i+1),"end":t}));
        for h in [1, 3, 7, 10, 14, 19] {
            let a = t - (h * 60 + 17 * i) * 60000;
            items.push(json!({"id":id,"start":a,"end":a+240000,"event":true}));
        }
    }
    let a = t / 20000 * 20000;
    items.push(json!({"id":format!("demo{}",(a/20000)%4),"start":a,"end":a+5000,"event":true}));
    crate::emit(json!({"type":"index","token":token,"entries":items}));
}
pub fn response(r: RequestBuilder) -> Result<Response> {
    let req = r.build()?;
    let u = req.url();
    let query = |name: &str| {
        u.query_pairs()
            .find(|(k, _)| k == name)
            .map(|(_, v)| v.into_owned())
            .unwrap_or_default()
    };
    #[cfg(feature = "smoke")]
    match (u.host_str().unwrap_or_default(), u.path()) {
        ("slow.invalid", "/cgi-bin/authLogin.cgi") => {
            std::thread::sleep(std::time::Duration::from_millis(3900));
        }
        ("rejected.invalid", "/cgi-bin/authLogin.cgi") => {
            return Ok(http::Response::new(b"<authPassed>0</authPassed>".to_vec()).into());
        }
        ("viewer.invalid" | "logs.invalid", "/qvrpro/camera/list")
        | ("logs.invalid" | "empty.invalid", "/qvrpro/qshare/StreamingOutput/channels")
        | ("viewer.invalid", "/qvrpro/logs/logs") => {
            return Ok(http::Response::builder()
                .status(403)
                .body(Vec::<u8>::new())?
                .into());
        }
        ("empty.invalid", "/qvrpro/camera/list") => {
            return Ok(http::Response::new(br#"{"datas":[]}"#.to_vec()).into());
        }
        ("viewer.invalid", "/qvrpro/qshare/StreamingOutput/channels") => {
            let list = json!({"channels":[{"guid":"demo0","name":"Entrance"}]});
            return Ok(http::Response::new(serde_json::to_vec(&list)?).into());
        }
        ("logs.invalid", "/qvrpro/logs/logs") => {
            anyhow::ensure!(!u.query_pairs().any(|(key, _)| key == "global_channel_id"));
            let start: i64 = query("start_time").parse()?;
            let logs = json!({"code":200,"items":[{"source_name":"Gate","UTC_time":start,
                "global_channel_id":"hidden","log_type":3,"content":"Motion detected"}]});
            return Ok(http::Response::new(serde_json::to_vec(&logs)?).into());
        }
        ("empty.invalid", "/qvrpro/logs/logs") => {
            return Ok(http::Response::new(br#"{"code":2483159049}"#.to_vec()).into());
        }
        _ => {}
    }
    let data = match u.path() {
        "/cgi-bin/authLogin.cgi" => b"<authPassed>1</authPassed><authSid>demo</authSid>".to_vec(),
        "/qvrpro/camera/list" => {
            let cams:Vec<_>=["North gate","Workshop","Loading bay","Courtyard"].into_iter().enumerate().map(|(i,name)|json!({"name":name,"guid":format!("demo{i}"),"status":"NVR_CAM_CONNECTED","video_resolution_setting":"480x270","frame_rate_setting":"10"})).collect();
            json!({"datas":cams}).to_string().into_bytes()
        }
        "/qvrpro/logs/logs" => {
            let start: i64 = query("start_time").parse()?;
            let mut rows = vec![];
            if start.div_euclid(86_400_000).rem_euclid(3) == 0 {
                rows.push(json!({"global_channel_id":"demo0","UTC_time":start+1000,"log_type":3}));
            }
            json!({"code":200,"items":rows}).to_string().into_bytes()
        }
        p if p.ends_with("/liveStream") => br#"{"resourceUris":"/live.m3u8"}"#.to_vec(),
        "/live.m3u8" => format!(
            "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:{}\n#EXTINF:2,\npart.ts\n",
            now() / 2000
        )
        .into_bytes(),
        "/part.ts" => TS
            .as_ref()
            .map_err(|e| anyhow::anyhow!("Demo video: {e}"))?
            .clone(),
        "/qvrpro/apis/qplay.cgi" => match query("cmd").as_str() {
            "open" => format!("0\n{}-{}", query("start_time"), query("end_time")).into_bytes(),
            "play" | "timecontrol" => b"\n0\n".to_vec(),
            "get" => {
                let token = query("session");
                let (a, b) = token.split_once('-').context("Demo interval")?;
                let start: i64 = a.parse()?;
                let end: i64 = b.parse()?;
                let mut out = b"\n0\n".to_vec();
                for (i, t) in (start..end.min(start + 120000)).step_by(100).enumerate() {
                    let frame = FRAMES[i % FRAMES.len()];
                    let mut h = [0; 76];
                    h[4] = if t + 100 >= end { 11 } else { 10 };
                    h[8] = 2;
                    h[12..16].copy_from_slice(b"q264");
                    h[68..].copy_from_slice(&(frame.len() as u64).to_le_bytes());
                    out.extend(format!("\n{t}\n{}\n", frame.len() + 76).as_bytes());
                    out.extend(h);
                    out.extend(frame);
                }
                out
            }
            _ => vec![],
        },
        _ => bail!("Unknown demo operation"),
    };
    Ok(http::Response::new(data).into())
}
