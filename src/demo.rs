// Offline fixture: return QVR-shaped HTTP bodies without opening a socket.
use anyhow::{Context, Result, bail, ensure};
use reqwest::blocking::{RequestBuilder, Response};
use serde_json::json;
use std::{
    process::Command,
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
fn sample(format: &str) -> Vec<u8> {
    Command::new("ffmpeg")
        .args([
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=480x270:rate=10",
            "-t",
            "2",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-g",
            "10",
            "-x264-params",
            "aud=1",
            "-f",
            format,
            "pipe:1",
        ])
        .output()
        .map(|r| r.stdout)
        .unwrap_or_default()
}
static TS: LazyLock<Vec<u8>> = LazyLock::new(|| sample("mpegts"));
static FRAMES: LazyLock<Vec<Vec<u8>>> = LazyLock::new(|| {
    let data = sample("h264");
    let mut offsets: Vec<_> = data
        .windows(5)
        .enumerate()
        .filter(|(_, w)| *w == [0, 0, 0, 1, 9])
        .map(|(i, _)| i)
        .collect();
    offsets.push(data.len());
    offsets
        .windows(2)
        .map(|p| data[p[0]..p[1]].to_vec())
        .collect()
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
    let data = match u.path() {
        "/cgi-bin/authLogin.cgi" => b"<authPassed>1</authPassed><authSid>demo</authSid>".to_vec(),
        "/qvrpro/camera/list" => {
            let cams:Vec<_>=["North gate","Workshop","Loading bay","Courtyard"].into_iter().enumerate().map(|(i,name)|json!({"name":name,"guid":format!("demo{i}"),"video_resolution_setting":"480x270","frame_rate_setting":"10"})).collect();
            json!({"datas":cams}).to_string().into_bytes()
        }
        p if p.ends_with("/liveStream") => br#"{"resourceUris":"/live.m3u8"}"#.to_vec(),
        "/live.m3u8" => format!(
            "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:{}\n#EXTINF:2,\npart.ts\n",
            now() / 2000
        )
        .into_bytes(),
        "/part.ts" => {
            ensure!(!TS.is_empty(), "Demo requires FFmpeg with libx264");
            TS.clone()
        }
        "/qvrpro/apis/qplay.cgi" => match query("cmd").as_str() {
            "open" => format!("0\n{}-{}", query("start_time"), query("end_time")).into_bytes(),
            "play" | "timecontrol" => b"\n0\n".to_vec(),
            "get" => {
                let token = query("session");
                let (a, b) = token.split_once('-').context("Demo interval")?;
                let start: i64 = a.parse()?;
                let end: i64 = b.parse()?;
                ensure!(!FRAMES.is_empty(), "Demo requires FFmpeg with libx264");
                let mut out = b"\n0\n".to_vec();
                for (i, t) in (start..end.min(start + 120000)).step_by(100).enumerate() {
                    let frame = &FRAMES[i % FRAMES.len()];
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
