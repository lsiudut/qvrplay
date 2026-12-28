use super::*;
use qvrplay_core::Frame as Packet;
use std::sync::atomic::Ordering;

pub type Scanner = fn(&mut Job<'_>) -> Result<()>;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Candidate {
    pts: i64,
    score: f64,
    ordinal: i64,
}

// Matches scan.h. Output pointers are valid only during the synchronous
// capture pass and are cleared by the decoder as it fills each sink.
#[repr(C)]
struct Scan {
    start: i64,
    end: i64,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    source_w: i32,
    source_h: i32,
    scored: i32,
    wanted: i32,
    visited: i32,
    frames: [Candidate; 600],
    outputs: [*mut c_void; 7],
    stack_crop: [i32; 4],
    hevc: bool,
}

pub struct Job<'a> {
    packets: &'a [Packet],
    cancel: &'a Cancel,
    deadline: Instant,
    scan: Scan,
}

impl Job<'_> {
    pub fn hevc(&self) -> bool {
        self.scan.hevc
    }

    pub fn run(
        &mut self,
        mut push: impl FnMut(*const u8, i32, i64, *mut c_void) -> bool,
    ) -> Result<()> {
        for packet in self.packets.iter().map(Some).chain([None]) {
            check(self.cancel, self.deadline)?;
            let (bytes, n, stamp) = packet.map_or((std::ptr::null(), 0, 0), |p| {
                (p.bytes.as_ptr(), p.bytes.len() as i32, p.stamp)
            });
            let s = &mut self.scan;
            ensure!(
                push(bytes, n, stamp, std::ptr::from_mut(s).cast()),
                "Cannot decode search or crop outside recording ({}x{}). Check source dimensions and recording time.",
                s.source_w,
                s.source_h
            );
            if s.wanted > 0 && s.outputs.iter().all(|p| p.is_null()) {
                break;
            }
        }
        Ok(())
    }
}

fn check(cancel: &Cancel, deadline: Instant) -> Result<()> {
    ensure!(
        !cancel.load(Ordering::Acquire) && Instant::now() < deadline,
        "Frame search cancelled or timed out"
    );
    Ok(())
}

fn rank(frames: &mut [Candidate], center: i64, count: usize, spacing: u64) -> Vec<Candidate> {
    frames.sort_by(|a, b| {
        b.score
            .total_cmp(&a.score)
            .then_with(|| a.pts.abs_diff(center).cmp(&b.pts.abs_diff(center)))
            .then(a.pts.cmp(&b.pts))
    });
    let mut winners = Vec::<Candidate>::new();
    for &frame in frames.iter() {
        if winners.iter().all(|w| w.pts.abs_diff(frame.pts) >= spacing) {
            winners.push(frame);
            if winners.len() == count {
                break;
            }
        }
    }
    winners
}

pub(super) fn search(
    q: &Qvr,
    cancel: &Cancel,
    args: &Value,
    scanner: Scanner,
    cache: &Cache,
) -> Result<Value> {
    let id = args["camera"].as_str().context("Missing camera")?;
    let reference = args["frame_id"]
        .as_str()
        .map(|token| cache.lookup(id, token))
        .transpose()?;
    let center = reference
        .as_ref()
        .map(|f| f.requested)
        .or_else(|| args["at"].as_i64())
        .context("Choose at or frame_id for a recorded search")?;
    let window = args["time_window_ms"].as_i64().unwrap_or(1000);
    let start = (center - window / 2).max(0);
    let end = (center - window / 2 + window).min(now() + 1);
    let count = args["count"].as_u64().unwrap_or(1) as usize;
    let stack = args["enhancement"]["stack_frames"].as_u64().unwrap_or(1) as usize;
    let spacing = args["minimum_spacing_ms"]
        .as_u64()
        .unwrap_or(if stack > 1 { 1 } else { 300 });
    let [x, y, width, height] = rectangle(args);
    let (source_w, source_h) = reference
        .as_ref()
        .map(|r| r.picture.dimensions())
        .unwrap_or_default();
    if source_w > 0 {
        padded(args, source_w, source_h, 1)?;
    }
    drop(reference);
    let deadline = Instant::now() + Duration::from_secs(35);
    let mut packets = Vec::new();
    {
        let mut archive = q.background_archive(id, start, end, cancel)?;
        let mut bytes = 0;
        while let Some(p) = archive.next_frame()? {
            check(cancel, deadline)?;
            bytes += p.bytes.len();
            ensure!(
                packets.len() < 600
                    && bytes <= 32 << 20
                    && p.stamp >= start - 10000
                    && p.stamp <= end + 10000,
                "Recording exceeded search limits. Try a shorter window."
            );
            packets.push(p);
        }
    }
    let hevc = packets
        .first()
        .context("No recording in window. Recent live frames may not be recorded yet.")?
        .hevc;
    ensure!(
        packets.iter().all(|p| p.hevc == hevc),
        "Codec changed within search window"
    );
    let mut job = Job {
        packets: &packets,
        cancel,
        deadline,
        scan: Scan {
            start,
            end,
            x: x as i32,
            y: y as i32,
            width: width as i32,
            height: height as i32,
            source_w: source_w as i32,
            source_h: source_h as i32,
            scored: 0,
            wanted: 0,
            visited: 0,
            frames: [Candidate::default(); 600],
            outputs: [std::ptr::null_mut(); 7],
            stack_crop: [0; 4],
            hevc,
        },
    };
    scanner(&mut job)?;
    let scan = &mut job.scan;
    ensure!(
        scan.scored > 0,
        "No decoded frames in window. Recent live frames may not be recorded yet."
    );
    let winners = rank(
        &mut scan.frames[..scan.scored as usize],
        center,
        count.max(stack),
        spacing,
    );
    let bounds = padded(
        args,
        scan.source_w as u32,
        scan.source_h as u32,
        winners.len().min(count),
    )?;
    if stack > 1 {
        scan.stack_crop = bounds.map(|v| v as i32);
    }
    let mut images: [Option<Picture>; 7] = std::array::from_fn(|_| None);
    let mut sinks = images.each_mut().map(Sink::new);
    scan.visited = 0;
    scan.wanted = winners.len() as i32;
    for (i, &winner) in winners.iter().enumerate() {
        scan.frames[i] = winner;
        scan.outputs[i] = std::ptr::from_mut(&mut sinks[i]).cast();
    }
    scanner(&mut job)?;
    let mut extras = Vec::new();
    if stack > 1 {
        for (frame, image) in winners.iter().zip(&mut images).skip(1) {
            extras.push((
                frame.pts,
                image.take().context("Stack frame unavailable")?.0,
            ));
        }
    }
    let mut best = None;
    let mut content = Vec::new();
    let mut results = Vec::new();
    for (i, (winner, image)) in winners.iter().zip(images).take(count).enumerate() {
        let snapshot = Snapshot::new(
            id,
            winner.pts,
            false,
            image.context("Selected frame unavailable")?,
        )?;
        let mut rendered = snapshot.render_with_stack(Some(args), &extras)?;
        let mut meta = rendered["structuredContent"].take();
        if i == 0 {
            best = Some(snapshot);
        } else {
            meta.as_object_mut().unwrap().remove("frame_id");
        }
        meta["selection"] = json!("sharpest");
        meta["rank"] = json!(i + 1);
        meta["requested_ms"] = json!(center);
        meta["actual_frame_time"] = json!(winner.pts);
        meta["offset_ms"] = json!(winner.pts - center);
        meta["sharpness_score"] = json!(winner.score);
        meta["frames_analyzed"] = json!(job.scan.scored);
        content.push(text(meta.clone()));
        content.extend(rendered["content"].as_array_mut().unwrap().drain(1..));
        results.push(meta);
    }
    let mut summary = results[0].clone();
    if count > 1 {
        summary["results"] = Value::Array(results);
    }
    cache.store(best.unwrap());
    Ok(json!({"content":content,"structuredContent":summary}))
}

#[test]
fn ranking_respects_spacing_and_prefers_center_on_ties() {
    let mut frames = [
        (100, 5.),
        (120, 9.),
        (200, 9.),
        (490, 8.),
        (560, 4.),
        (810, 7.),
    ]
    .map(|(pts, score)| Candidate {
        pts,
        score,
        ordinal: 0,
    });
    let selected = rank(&mut frames, 200, 3, 300);
    assert_eq!(
        selected.iter().map(|w| w.pts).collect::<Vec<_>>(),
        [200, 810]
    );
}
