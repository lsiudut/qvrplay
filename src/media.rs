pub mod step;

use crate::diagnostics::trace;
use crate::{emit, qvr::Qvr};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    ffi::c_void,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

unsafe extern "C" {
    fn preview_scan(d: *mut c_void, data: *const u8, n: i32, pts: i64, scan: *mut c_void) -> bool;
    fn listening(id: i32) -> bool;
    fn enqueue_audio(id: i32, stamp: i64, rate: u32, samples: *const i16, count: i32);
    fn create_decoder(id: i32, accelerate: bool, clock: *mut c_void) -> *mut c_void;
    fn jpeg_preview(token: i32, data: *const u8, n: i32) -> bool;
    fn create_preview(token: i32, accelerate: bool, at: i64) -> *mut c_void;
    fn finish_preview(d: *mut c_void) -> bool;
    fn free_decoder(d: *mut c_void);
    fn transport_stream(d: *mut c_void, data: *const u8, n: i32) -> bool;
    fn frame_packet(d: *mut c_void, data: *const u8, n: i32, pts: i64, hevc: bool) -> bool;
}
fn play_audio(id: i32, audio: crate::qvr::Audio) {
    // The bridge copies samples into a bounded queue owned by the active feed.
    unsafe {
        enqueue_audio(
            id,
            audio.stamp,
            audio.rate,
            audio.samples.as_ptr(),
            audio.samples.len() as i32,
        )
    }
}
pub fn scan(job: &mut qvrplay_client::pictures::scan::Job<'_>) -> Result<()> {
    let decoder = Decoder(unsafe { create_preview(-2, crate::settings::hardware_enabled(), 0) });
    job.run(|bytes, n, stamp, scan| unsafe { preview_scan(decoder.0, bytes, n, stamp, scan) })
}

struct Decoder(*mut c_void);
impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe { free_decoder(self.0) }
    }
}
pub fn preview_jpeg(token: i32, data: &[u8]) -> bool {
    let Ok(len) = data.len().try_into() else {
        return false;
    };
    unsafe { jpeg_preview(token, data.as_ptr(), len) }
}

// Feed individual QVR access units to the same codec bridge as playback.
// No clip-sized staging buffer, and the decoder sees the original timestamps.
pub fn preview_recording(
    token: i32,
    at: i64,
    mut archive: crate::qvr::Archive<'_>,
    cancel: &AtomicBool,
) -> Result<()> {
    let accelerate = crate::settings::hardware_enabled();
    let decoder = Decoder(unsafe { create_preview(token, accelerate, at) });
    let mut bytes = 0;
    for preroll in 0..160 {
        ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
        let Some(f) = archive.next_frame()? else {
            break;
        };
        bytes += f.bytes.len();
        ensure!(
            f.stamp.abs_diff(at) <= 10000 && bytes <= 12 << 20,
            "No nearby frame"
        );
        ensure!(
            unsafe {
                frame_packet(
                    decoder.0,
                    f.bytes.as_ptr(),
                    f.bytes.len() as i32,
                    f.stamp,
                    f.hevc,
                )
            },
            "Preview decode failed"
        );
        if f.stamp >= at {
            ensure!(unsafe { finish_preview(decoder.0) }, "No preview frame");
            trace!("Preview from recording preroll={preroll}");
            return Ok(());
        }
    }
    bail!("No recording at this time")
}

pub type Cancel = Arc<AtomicBool>;
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}
struct Clock {
    history: Arc<step::History>,
    id: i32,
    cancel: Cancel,
    live: bool,
    anchor: Option<(i64, Instant)>,
    skip_through: Option<i64>,
    label: String,
    backend: Option<i32>,
}
// Called synchronously by the native decoder on this tile's worker.
#[unsafe(no_mangle)]
extern "C" fn pace(clock: *mut c_void, pts: i64, backend: i32) -> i32 {
    let c = unsafe { &mut *clock.cast::<Clock>() };
    if c.skip_through.is_some_and(|last| pts <= last) {
        return if c.cancel.load(Ordering::Relaxed) {
            0
        } else {
            2
        };
    }
    let (base, t0) = *c.anchor.get_or_insert_with(|| (pts, Instant::now()));
    // A single replay response may jump across missing footage. Clear
    // the picture while waiting for the first frame after a real gap.
    let previous = c.skip_through.unwrap_or(base);
    let mut gap = !c.live && pts.saturating_sub(previous) > 1500;
    loop {
        if c.cancel.load(Ordering::Relaxed) {
            return 0;
        }
        let delay = pts
            .saturating_sub(base)
            .saturating_sub(t0.elapsed().as_millis() as i64);
        if c.live && !(-1500..=5000).contains(&delay) {
            c.anchor = Some((pts, Instant::now()));
            break;
        }
        if delay < -180 {
            return 2;
        }
        if delay <= 0 {
            break;
        }
        if gap && pts.saturating_sub(delay).saturating_sub(previous) >= 300 {
            emit(json!({"type":"tile","token":c.id,"gap":true}));
            c.backend = None;
            gap = false;
        }
        thread::sleep(Duration::from_millis(delay.min(30) as u64));
    }
    if !c.live {
        c.skip_through = Some(pts);
    }
    if c.backend != Some(backend) {
        // Backend values are shared with ui/decoder.cpp. Only label a device
        // after it actually returned a decoded frame.
        let name = match backend {
            1 => "VA-API",
            2 => "VDPAU",
            3 => "D3D11VA",
            _ => "CPU",
        };
        trace!(
            "decoded first frame job={} hardware={} backend={name}",
            c.id,
            backend != 0
        );
        emit(json!({"type":"tile","token":c.id,"label":format!("{}  ·  {name}", c.label)}));
        c.backend = Some(backend);
    }
    1
}
fn decoder(clock: &mut Clock) -> Decoder {
    Decoder(unsafe {
        create_decoder(
            clock.id,
            crate::settings::hardware_enabled(),
            std::ptr::from_mut(clock).cast(),
        )
    })
}
// A paused live feed may use a different stream or codec from the recording.
// Decode its buffered frames independently while the recorder opens replay.
fn bridge_resume(c: &mut Clock, packets: &[Arc<crate::qvr::Frame>], through: i64) {
    let d = decoder(c);
    for f in packets {
        if f.stamp > through {
            break;
        }
        if c.cancel.load(Ordering::Relaxed)
            || !unsafe {
                frame_packet(d.0, f.bytes.as_ptr(), f.bytes.len() as i32, f.stamp, f.hevc)
            }
        {
            return;
        }
    }
    unsafe { frame_packet(d.0, std::ptr::null(), 0, 0, false) };
}

// Only automatic selection may fall back to the main stream.
fn live_streams(policy: &str) -> &'static [u8] {
    match policy {
        "sub" => &[1],
        "autoSub" => &[1, 0],
        _ => &[0],
    }
}

#[test]
fn forced_quality_never_changes_stream_on_failure() {
    assert_eq!(live_streams("high"), &[0]);
    assert_eq!(live_streams("sub"), &[1]);
    assert_eq!(live_streams("autoSub"), &[1, 0]);
}

pub fn watch(
    q: &Qvr,
    msg: &Value,
    cancel: Cancel,
    history: Arc<step::History>,
    previous: Option<Arc<step::History>>,
) -> Result<()> {
    let id = msg["id"].as_str().context("Camera missing")?;
    let token = msg["token"].as_i64().unwrap_or_default() as i32;
    let start = msg["start"].as_i64().unwrap_or_default();
    let mut c = Clock {
        history,
        id: token,
        cancel,
        live: start == 0,
        anchor: None,
        skip_through: None,
        label: "Replay".into(),
        backend: None,
    };
    #[cfg(feature = "smoke")]
    if c.live && *crate::demo::ENABLED && std::env::var_os("QVRPLAY_BENCH").is_some() {
        let size = if matches!(id, "demo0" | "demo2") {
            "3840x2160"
        } else {
            "3072x2048"
        };
        c.label = size.into();
        let data = std::fs::read(format!("target/benchmark/{size}.ts"))?;
        let d = decoder(&mut c);
        ensure!(
            unsafe { transport_stream(d.0, data.as_ptr(), data.len().try_into()?) },
            "Benchmark decode failed"
        );
        return Ok(());
    }
    if c.live {
        let mut last = None;
        for &stream in live_streams(msg["quality"].as_str().unwrap_or("high")) {
            if c.cancel.load(Ordering::Relaxed) {
                return Ok(());
            }
            c.label = if stream == 1 { "Sub" } else { "Main" }.into();
            c.anchor = None;
            c.backend = None;
            trace!("live stream={stream}");
            if !*crate::demo::ENABLED {
                match direct(q, id, stream, &mut c) {
                    Ok(()) => return Ok(()),
                    Err(e) if c.backend.is_some() => return Err(e),
                    Err(e) => {
                        if c.cancel.load(Ordering::Relaxed) {
                            return Ok(());
                        }
                        trace!("Direct stream failed before first frame, falling back to HLS");
                        c.anchor = None;
                        if let Err(fallback) = live(q, id, stream, &mut c) {
                            last = Some(anyhow::anyhow!("{e} · HLS: {fallback}"));
                            continue;
                        }
                        return Ok(());
                    }
                }
            }
            match live(q, id, stream, &mut c) {
                Ok(()) => return Ok(()),
                Err(e) => last = Some(e),
            }
        }
        return Err(last.unwrap());
    }
    let elapsed = (now() - msg["epoch"].as_i64().unwrap_or_else(now)).max(0);
    c.anchor = Some((start + elapsed, Instant::now()));
    let mut from = start;
    let end = msg["end"].as_i64().context("Missing end time")?;
    let fps = msg["fps"].as_i64().unwrap_or(25).max(1);
    let mut resume = previous;
    let mut retry_until = None;
    while from < end && !c.cancel.load(Ordering::Relaxed) {
        // Today's recording grows while we play. Re-evaluate the upper
        // bound for each session, never asking the NAS for future data.
        let until = retry_until.unwrap_or_else(|| (from + 30_000).min(end).min(now()));
        if until <= from || (from > start && until < end && until - from < 1000) {
            break;
        }
        trace!("replay interval_ms={}", until - from);
        let mut a = if let Some(old) = resume.take() {
            c.skip_through = Some(start);
            let packets = c.history.resume_from(&old, start);
            drop(old);
            let cancel = c.cancel.clone();
            let open = || match q.archive(id, start - 1000, until, &cancel) {
                Err(e) if e.downcast_ref::<u32>() == Some(&0x93010204) => {
                    q.archive(id, start, until, &cancel)
                }
                result => result,
            };
            if packets.is_empty() {
                open()?
            } else {
                thread::scope(|scope| {
                    let pending = scope.spawn(open);
                    bridge_resume(&mut c, &packets, until.min(start + 750));
                    pending.join().expect("replay worker panicked")
                })?
            }
        } else {
            q.archive(id, from, until, &c.cancel)?
        };
        // Decode overlapping keyframe pre-roll; pace() only presents frames
        // newer than the last one shown from the buffer or preceding session.
        let d = decoder(&mut c);
        let mut count = 0;
        let decoded = loop {
            if c.cancel.load(Ordering::Relaxed) {
                return Ok(());
            }
            let mut output = |chunk: crate::qvr::Audio| {
                if chunk.stamp >= from {
                    play_audio(token, chunk);
                }
            };
            let Some(crate::qvr::Frame { stamp, bytes, hevc }) =
                a.next_with_audio(unsafe { listening(token) }.then_some(&mut output))?
            else {
                // With frame threading, FFmpeg may first report a corrupt
                // final packet when we drain delayed frames.
                break unsafe { frame_packet(d.0, std::ptr::null(), 0, 0, false) };
            };
            let pts = if stamp.abs_diff(from) < 86_400_000 {
                stamp
            } else {
                from + count * 1000 / fps
            };
            if count == 0 {
                trace!(
                    "replay first packet size={} timestamp_delta_ms={}",
                    bytes.len(),
                    pts.saturating_sub(from)
                );
            }
            count += 1;
            if !unsafe { frame_packet(d.0, bytes.as_ptr(), bytes.len() as i32, pts, hevc) } {
                break false;
            }
            c.history.remember(crate::qvr::Frame {
                stamp: pts,
                bytes,
                hevc,
            });
        };
        if !decoded {
            if c.cancel.load(Ordering::Relaxed) {
                return Ok(());
            }
            ensure!(retry_until.is_none(), "Recording decode failed");
            // Drop both the decoder and archive before reopening this interval.
            // Keep the shared clock and let pace() discard overlapping frames.
            retry_until = Some(until);
            if let Some(last) = c.skip_through {
                from = from.max(last.min(until).saturating_sub(1000));
            }
            trace!("replay decode failed job={token}, retrying once");
            continue;
        }
        trace!("replay packets={count}");
        if count == 0 {
            break;
        }
        retry_until = None;
        from = until;
    }
    if from >= end && c.backend.is_some() {
        // The UI switches all tiles to live at this boundary.
        return Ok(());
    }
    bail!(if c.backend.is_some() {
        "End of recording"
    } else {
        "No frames at this time"
    })
}
fn direct(q: &Qvr, id: &str, stream: u8, c: &mut Clock) -> Result<()> {
    let mut reader = q.direct(id, stream, &c.cancel)?;
    let mut packets = crate::qvr::PacketReader::new("Live");
    let d = decoder(c);
    let began = Instant::now();
    let mut first = true;
    let mut offset = None;
    while !c.cancel.load(Ordering::Relaxed) {
        ensure!(
            c.backend.is_some() || began.elapsed() < Duration::from_secs(12),
            "Direct stream timed out before decoding video"
        );
        let mut output = |chunk| play_audio(c.id, chunk);
        let mut sink =
            unsafe { listening(c.id) }.then_some(&mut output as &mut dyn FnMut(crate::qvr::Audio));
        let Some(mut f) = packets.read_with_audio(&mut reader, &mut sink)? else {
            continue;
        };
        // Some live streams use a relative clock. Keep frame deltas while
        // placing those streams on the same timeline as wall-clock replay.
        let wall = now();
        if f.stamp.abs_diff(wall) > 86_400_000 {
            let shift = offset.get_or_insert_with(|| wall.saturating_sub(f.stamp));
            f.stamp = f.stamp.saturating_add(*shift);
        }
        if first {
            trace!("direct first packet size={} hevc={}", f.bytes.len(), f.hevc);
            first = false
        }
        let f = c.history.remember(f);
        ensure!(
            unsafe { frame_packet(d.0, f.bytes.as_ptr(), f.bytes.len() as i32, f.stamp, f.hevc) },
            "Direct stream decode failed"
        );
    }
    Ok(())
}
fn live(q: &Qvr, id: &str, stream: u8, c: &mut Clock) -> Result<()> {
    let mut url = q.live(id, stream, &c.cancel)?;
    let mut last = None;
    let mut progress = Instant::now();
    let began = progress;
    let d = decoder(c);
    while !c.cancel.load(Ordering::Relaxed) {
        let list = q.playlist(&mut url, &c.cancel)?;
        trace!("HLS segments={}", list.len());
        let skip = if last.is_none() {
            list.len().saturating_sub(2)
        } else {
            0
        };
        for (seq, url) in list.into_iter().skip(skip) {
            if c.cancel.load(Ordering::Relaxed) {
                return Ok(());
            }
            if last.is_some_and(|p| seq <= p) {
                continue;
            }
            let data = q.segment(url, &c.cancel)?;
            ensure!(
                unsafe { transport_stream(d.0, data.as_ptr(), data.len() as i32) },
                "Cannot decode live segment"
            );
            ensure!(
                c.backend.is_some() || began.elapsed() < Duration::from_secs(15),
                "HLS packets arrived but no video was decoded"
            );
            last = Some(seq);
            progress = Instant::now();
        }
        ensure!(progress.elapsed().as_secs() < 15, "Live playlist stalled");
        thread::sleep(Duration::from_millis(350));
    }
    Ok(())
}

#[test]
fn replay_retries_corrupt_video_once_before_reporting_failure() {
    use std::sync::atomic::AtomicUsize;

    static READS: AtomicUsize = AtomicUsize::new(0);
    crate::qvr::install_fixture(|request| {
        let url = request.try_clone().unwrap().build()?.url().clone();
        if url.query_pairs().any(|(k, v)| k == "cmd" && v == "get") {
            // Only the second read has valid video. The first watch recovers,
            // the next exhausts its retry. Keep the QVR packet framing valid.
            if READS.fetch_add(1, Ordering::Relaxed) != 1 {
                let mut header = [0; 76];
                header[12..16].copy_from_slice(b"q264");
                header[68..].copy_from_slice(&4u64.to_le_bytes());
                let mut body = b"\n0\n\n1\n80\n".to_vec();
                body.extend(header);
                body.extend([0; 4]);
                return Ok(http::Response::new(body).into());
            }
        }
        crate::demo::response(request)
    });
    let (q, _) = Qvr::login("demo.invalid", "demo", "demo", false, 1).unwrap();
    let play = || {
        let start = now() - 10_000;
        let msg = json!({"id":"demo0", "token":-3, "start":start, "end":start + 500});
        watch(&q, &msg, Cancel::default(), Arc::default(), None)
    };
    play().unwrap();
    assert_eq!(READS.load(Ordering::Relaxed), 2);
    assert_eq!(play().unwrap_err().to_string(), "Recording decode failed");
    assert_eq!(READS.load(Ordering::Relaxed), 4);
}

#[test]
fn decoding_previews_survives_unsupported_hardware_profiles() {
    use crate::mux::{self, Container};
    use std::io::Cursor;

    // Exercise both codecs on the shared preview device. A driver may
    // support only one of them, or the host may have no GPU at all.
    for (hevc, video) in [
        (false, include_bytes!("../assets/demo.h264").as_slice()),
        // Eight full-range gray frames. FFmpeg 8.1.2 used to abort when
        // VDPAU rejected the legacy yuvj420p surface format.
        (false, include_bytes!("../tests/full-range.h264").as_slice()),
        (true, include_bytes!("../tests/sample.hevc").as_slice()),
    ] {
        let mut segment = Cursor::new(Vec::new());
        let mut source = Some(video.to_vec());
        mux::write(&mut segment, Container::TransportStream, hevc, 10, || {
            Ok(source.take())
        })
        .unwrap();
        let data = segment.into_inner();
        for hardware in [false, crate::settings::hardware_enabled()] {
            let d = Decoder(unsafe { create_preview(-2, hardware, 0) });
            assert!(unsafe { transport_stream(d.0, data.as_ptr(), data.len() as i32) });
            assert!(
                unsafe { finish_preview(d.0) },
                "hevc={hevc} hardware={hardware}"
            );
        }
    }
}

fn live_keyframe(q: &Qvr, id: &str, cancel: &Cancel, slot: i32) -> Result<()> {
    let mut reader = q.direct(id, 0, cancel)?;
    let mut packets = crate::qvr::PacketReader::new("Live");
    let start = Instant::now();
    for _ in 0..180 {
        ensure!(
            !cancel.load(Ordering::Acquire) && start.elapsed() < Duration::from_secs(5),
            "Live timeout"
        );
        let Some(f) = packets.read(&mut reader)? else {
            continue;
        };
        if !step::random_access(&f) {
            continue;
        }
        let decoder =
            Decoder(unsafe { create_preview(slot, crate::settings::hardware_enabled(), 0) });
        ensure!(
            unsafe {
                frame_packet(
                    decoder.0,
                    f.bytes.as_ptr(),
                    f.bytes.len().try_into()?,
                    0,
                    f.hevc,
                ) && finish_preview(decoder.0)
            },
            "No live frame"
        );
        return Ok(());
    }
    bail!("No keyframe")
}

// A single MCP call runs at a time. This negative token never enters the
// viewer's generation space. Take the image immediately after publishing it.
pub fn agent_frame(
    q: &Qvr,
    id: &str,
    at: Option<i64>,
    cancel: &Cancel,
) -> Result<qvrplay_client::pictures::Picture> {
    use qvrplay_client::pictures::Sink;
    unsafe extern "C" {
        fn take_mcp_image(out: *mut Sink<'_>);
    }
    const SLOT: i32 = i32::MIN;
    if let Some(t) = at {
        q.thumbnail(
            &json!({"id":id,"stamp":t}),
            cancel,
            |jpg| preview_jpeg(SLOT, jpg),
            |stamp, archive| preview_recording(SLOT, stamp, archive, cancel),
        )?;
    } else if !q
        .snapshot(id, None, cancel)
        .is_ok_and(|jpg| preview_jpeg(SLOT, &jpg))
        && (cancel.load(Ordering::Acquire)
            || !q.preview_delay().is_zero()
            || live_keyframe(q, id, cancel, SLOT).is_err())
    {
        // Some accounts can watch live but cannot use the snapshot endpoint.
        // Fetch one segment without disturbing any grid decoder or replay clock.
        ensure!(
            !cancel.load(Ordering::Acquire) && q.preview_delay().is_zero(),
            "Busy"
        );
        let mut url = q.live(id, 0, cancel)?;
        let (_, part) = q
            .playlist(&mut url, cancel)?
            .pop()
            .context("No live segments")?;
        let data = q.segment(part, cancel)?;
        let decoder =
            Decoder(unsafe { create_preview(SLOT, crate::settings::hardware_enabled(), 0) });
        ensure!(
            unsafe {
                transport_stream(decoder.0, data.as_ptr(), data.len().try_into()?)
                    && finish_preview(decoder.0)
            },
            "No live frame"
        );
    }
    let mut image = None;
    unsafe { take_mcp_image(&mut Sink::new(&mut image)) };
    image.context("No decoded image")
}
