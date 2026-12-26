use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use qvrplay_client::protocol::Cancel;
use qvrplay_core::{PacketReader, Qvr};
use std::{
    ffi::c_void,
    sync::atomic::Ordering,
    time::{Duration, Instant},
};

unsafe extern "C" {
    fn agent_decoder(kind: i32) -> *mut c_void;
    fn agent_free(decoder: *mut c_void);
    fn agent_packet(
        decoder: *mut c_void,
        data: *const u8,
        len: i32,
        stamp: i64,
        at: i64,
        out: *mut u8,
        cap: i32,
    ) -> i32;
    fn agent_segment(data: *const u8, len: i32, out: *mut u8, cap: i32) -> i32;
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
    fn push(
        &mut self,
        bytes: &[u8],
        stamp: i64,
        at: i64,
        out: &mut [u8],
    ) -> Result<Option<String>> {
        let n = unsafe {
            agent_packet(
                self.0,
                bytes.as_ptr(),
                bytes.len().try_into()?,
                stamp,
                at,
                out.as_mut_ptr(),
                out.len().try_into()?,
            )
        };
        ensure!(n >= 0, "Decode error");
        Ok((n > 0).then(|| STANDARD.encode(&out[..n as usize])))
    }
    fn finish(&mut self, at: i64, out: &mut [u8]) -> Result<String> {
        self.push(&[], 0, at, out)?.context("No image")
    }
}

fn one(kind: i32, bytes: &[u8], out: &mut [u8]) -> Result<String> {
    ensure!(!bytes.is_empty(), "Missing frame");
    let mut d = Decoder::new(kind)?;
    match d.push(bytes, 0, 0, out)? {
        Some(jpeg) => Ok(jpeg),
        None => d.finish(0, out),
    }
}

fn live(q: &Qvr, id: &str, cancel: &Cancel, out: &mut [u8]) -> Result<String> {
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
            return one(frame.hevc as i32, &frame.bytes, out);
        }
    }
    bail!("No keyframe")
}

pub fn frame(q: &Qvr, id: &str, at: Option<i64>, cancel: &Cancel) -> Result<String> {
    let mut out = vec![0; 4 << 20];
    if let Ok(bytes) = q.snapshot(id, at, cancel)
        && let Ok(jpg) = one(2, &bytes, &mut out)
    {
        return Ok(jpg);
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
            if let Some(jpeg) =
                decoder
                    .as_mut()
                    .unwrap()
                    .push(&frame.bytes, frame.stamp, at, &mut out)?
            {
                return Ok(jpeg);
            }
        }
        return decoder.context("No recording")?.finish(at, &mut out);
    }
    if let Ok(jpeg) = live(q, id, cancel, &mut out) {
        return Ok(jpeg);
    }
    ensure!(q.preview_delay().is_zero(), "Busy");
    let mut url = q.live(id, 0, cancel)?;
    let (_, part) = q.playlist(&mut url, cancel)?.pop().context("No segment")?;
    let data = q.segment(part, cancel)?;
    let n = unsafe {
        agent_segment(
            data.as_ptr(),
            data.len().try_into()?,
            out.as_mut_ptr(),
            out.len().try_into()?,
        )
    };
    ensure!(n > 0, "No live frame");
    Ok(STANDARD.encode(&out[..n as usize]))
}

#[test]
fn h264_and_hevc_decode_to_jpeg() {
    for (kind, bytes) in [
        (0, &include_bytes!("../../assets/demo.h264")[..]),
        (1, &include_bytes!("../../tests/sample.hevc")[..]),
    ] {
        let mut out = vec![0; 4 << 20];
        let jpeg = one(kind, bytes, &mut out).unwrap();
        let data = STANDARD.decode(&jpeg).unwrap();
        assert!(data.starts_with(&[255, 216]) && data.ends_with(&[255, 217]));
        assert!(one(2, &data, &mut out).is_ok());
    }
}
