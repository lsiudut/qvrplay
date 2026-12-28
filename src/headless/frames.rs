use anyhow::{Context, Result, bail, ensure};
use qvrplay_client::pictures::{Picture, Sink};
use qvrplay_client::protocol::Cancel;
use qvrplay_core::{PacketReader, Qvr};
use std::{
    ffi::c_void,
    sync::atomic::Ordering,
    time::{Duration, Instant},
};

unsafe extern "C" {
    fn agent_scan(d: *mut c_void, data: *const u8, n: i32, pts: i64, scan: *mut c_void) -> bool;
    fn agent_decoder(kind: i32) -> *mut c_void;
    fn agent_free(decoder: *mut c_void);
    fn agent_packet(
        decoder: *mut c_void,
        data: *const u8,
        len: i32,
        stamp: i64,
        at: i64,
        out: *mut Sink<'_>,
    ) -> i32;
    fn agent_segment(data: *const u8, len: i32, out: *mut Sink<'_>) -> i32;
}

pub fn scan(job: &mut qvrplay_client::pictures::scan::Job<'_>) -> Result<()> {
    let decoder = Decoder::new(job.hevc() as i32)?;
    job.run(|bytes, n, stamp, scan| unsafe { agent_scan(decoder.0, bytes, n, stamp, scan) })
}

struct Decoder(*mut c_void);
impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe { agent_free(self.0) }
    }
}
impl Decoder {
    fn new(kind: i32) -> Result<Self> {
        let d = Self(unsafe { agent_decoder(kind) });
        ensure!(!d.0.is_null(), "Decoder unavailable");
        Ok(d)
    }
    fn push(&mut self, bytes: &[u8], stamp: i64, at: i64) -> Result<Option<Picture>> {
        let mut out = None;
        let n = unsafe {
            agent_packet(
                self.0,
                bytes.as_ptr(),
                bytes.len().try_into()?,
                stamp,
                at,
                &mut Sink::new(&mut out),
            )
        };
        ensure!(n >= 0, "Decode error");
        Ok(out)
    }
    fn finish(&mut self, at: i64) -> Result<Picture> {
        self.push(&[], 0, at)?.context("No image")
    }
}

fn one(kind: i32, bytes: &[u8]) -> Result<Picture> {
    ensure!(!bytes.is_empty(), "Missing frame");
    let mut d = Decoder::new(kind)?;
    match d.push(bytes, 0, 0)? {
        Some(image) => Ok(image),
        None => d.finish(0),
    }
}

fn live(q: &Qvr, id: &str, cancel: &Cancel) -> Result<Picture> {
    let mut reader = q.direct(id, 0, cancel)?;
    let mut packets = PacketReader::new("Live");
    let start = Instant::now();
    for _ in 0..180 {
        ensure!(
            !cancel.load(Ordering::Acquire) && start.elapsed() < Duration::from_secs(5),
            "Live timeout"
        );
        if let Some(frame) = packets.read(&mut reader)?
            && qvrplay_client::random_access(&frame)
        {
            return one(frame.hevc as i32, &frame.bytes);
        }
    }
    bail!("No keyframe")
}

pub fn frame(q: &Qvr, id: &str, at: Option<i64>, cancel: &Cancel) -> Result<Picture> {
    if let Ok(bytes) = q.snapshot(id, at, cancel)
        && let Ok(image) = one(2, &bytes)
    {
        return Ok(image);
    }
    ensure!(q.preview_delay().is_zero(), "Busy");
    if let Some(at) = at {
        let mut archive = q.background_archive(id, at, at + 3000, cancel)?;
        let mut decoder = None;
        let mut size = 0;
        for _ in 0..160 {
            let Some(frame) = archive.next_frame()? else {
                break;
            };
            size += frame.bytes.len();
            ensure!(
                size <= 12 << 20 && at.abs_diff(frame.stamp) <= 10000,
                "Frame too far from request"
            );
            if decoder.is_none() {
                decoder = Some(Decoder::new(frame.hevc as i32)?);
            }
            if let Some(image) = decoder
                .as_mut()
                .unwrap()
                .push(&frame.bytes, frame.stamp, at)?
            {
                return Ok(image);
            }
        }
        return decoder.context("No recording")?.finish(at);
    }
    if let Ok(image) = live(q, id, cancel) {
        return Ok(image);
    }
    ensure!(q.preview_delay().is_zero(), "Busy");
    let mut url = q.live(id, 0, cancel)?;
    let (_, part) = q.playlist(&mut url, cancel)?.pop().context("No segment")?;
    let data = q.segment(part, cancel)?;
    let mut out = None;
    let n = unsafe {
        agent_segment(
            data.as_ptr(),
            data.len().try_into()?,
            &mut Sink::new(&mut out),
        )
    };
    ensure!(n > 0, "No live frame");
    out.context("Missing image")
}

#[test]
fn h264_and_hevc_decode_to_image() {
    for (kind, bytes) in [
        (0, &include_bytes!("../../assets/demo.h264")[..]),
        (1, &include_bytes!("../../tests/sample.hevc")[..]),
    ] {
        let picture = one(kind, bytes).unwrap();
        let (w, h) = picture.dimensions();
        assert!(w > 0 && h > 0);
    }
}
