// Keep compressed access units, never a queue of pinned decoder surfaces.
use super::*;
use crate::qvr::Frame;
use std::{collections::VecDeque, sync::Mutex};

unsafe extern "C" {
    fn create_step(token: i32, hardware: bool, at: i64, direction: i32) -> *mut c_void;
    fn step_ready(d: *mut c_void) -> bool;
    fn finish_step(d: *mut c_void) -> i64;
}

const SPAN: i64 = 6000;
const MAX_BYTES: usize = 8 << 20;
const MAX_PACKETS: usize = 600;

#[derive(Default)]
struct Buffer {
    packets: VecDeque<Arc<Frame>>,
    bytes: usize,
}

impl Buffer {
    fn push(&mut self, frame: Arc<Frame>) {
        let stamp = frame.stamp;
        self.bytes += frame.bytes.len();
        self.packets.push_back(frame);
        while self.bytes > MAX_BYTES
            || self.packets.len() > MAX_PACKETS
            || self
                .packets
                .front()
                .is_some_and(|f| f.stamp.abs_diff(stamp) > SPAN as u64)
        {
            self.bytes -= self.packets.pop_front().unwrap().bytes.len();
        }
    }

    // Measure compressed video on the media clock. Replay pre-roll can
    // overlap sessions and B-frames can arrive out of presentation order.
    fn bitrate(&self, at: i64) -> Option<i64> {
        let packets: std::collections::BTreeMap<_, _> = self
            .packets
            .iter()
            .filter(|f| f.stamp <= at && at.abs_diff(f.stamp) <= 2000)
            .map(|f| (f.stamp, f.bytes.len() as i64))
            .collect();
        let (&first, _) = packets.first_key_value()?;
        let span = at - first;
        if span < 500 || !packets.contains_key(&at) {
            return None;
        }
        // The first sample provides the lower time boundary.
        Some(packets.values().skip(1).sum::<i64>() * 8000 / span)
    }

    fn packets_from_keyframe(&self, at: i64, direction: i32) -> Vec<Arc<Frame>> {
        // Leave the preceding GOP available when stepping back from an IDR.
        let Some(start) = self
            .packets
            .iter()
            .rposition(|p| (p.stamp < at || (direction >= 0 && p.stamp == at)) && random_access(p))
        else {
            return vec![];
        };
        self.packets.range(start..).cloned().collect()
    }
}

// QVR and MPEG-TS supply Annex B. Inspect only NAL headers before the
// first slice. H.264 IDR and HEVC IRAP pictures are random access points.
pub(super) fn random_access(packet: &Frame) -> bool {
    for h in packet.bytes.windows(4) {
        if h[..3] != [0, 0, 1] {
            continue;
        }
        if packet.hevc {
            let kind = (h[3] >> 1) & 63;
            if kind < 32 {
                return (16..=21).contains(&kind);
            }
        } else {
            let kind = h[3] & 31;
            if (1..=5).contains(&kind) {
                return kind == 5;
            }
        }
    }
    false
}

#[derive(Default)]
pub struct History {
    recent: Mutex<Buffer>,
    archive: Mutex<Buffer>,
}

impl History {
    pub fn bitrate(&self, at: i64) -> i64 {
        for buffer in [&self.recent, &self.archive] {
            if let Ok(buffer) = buffer.try_lock()
                && let Some(rate) = buffer.bitrate(at)
            {
                return rate;
            }
        }
        0
    }

    // Keep a decodable prefix available for immediate playback and for a
    // second pause while the replacement recording is still opening.
    pub(super) fn resume_from(&self, previous: &History, at: i64) -> Vec<Arc<Frame>> {
        for buffer in [&previous.recent, &previous.archive] {
            let packets = buffer.lock().unwrap().packets_from_keyframe(at, 1);
            if packets.iter().any(|f| f.stamp > at) {
                let mut saved = self.archive.lock().unwrap();
                for f in &packets {
                    saved.push(f.clone());
                }
                return packets;
            }
        }
        vec![]
    }

    pub(super) fn remember(&self, frame: Frame) -> Arc<Frame> {
        let frame = Arc::new(frame);
        self.recent.lock().unwrap().push(frame.clone());
        frame
    }
}

// MPEG-TS packets belong to the native demuxer until this callback returns.
#[unsafe(no_mangle)]
unsafe extern "C" fn remember_segment_packet(
    clock: *mut c_void,
    data: *const u8,
    size: i32,
    stamp: i64,
    hevc: bool,
) {
    if clock.is_null() || data.is_null() || !(1..=MAX_BYTES as i32).contains(&size) {
        return;
    }
    let clock = unsafe { &*clock.cast::<Clock>() };
    let bytes = unsafe { std::slice::from_raw_parts(data, size as usize) }.to_vec();
    clock.history.remember(Frame { stamp, hevc, bytes });
}

fn decode(
    packets: &[Arc<Frame>],
    token: i32,
    at: i64,
    direction: i32,
    cancel: &AtomicBool,
) -> Result<Option<i64>> {
    if packets.is_empty() {
        return Ok(None);
    }
    let decoder =
        Decoder(unsafe { create_step(token, crate::settings::hardware_enabled(), at, direction) });
    for f in packets {
        ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
        if !unsafe {
            frame_packet(
                decoder.0,
                f.bytes.as_ptr(),
                f.bytes.len().try_into()?,
                f.stamp,
                f.hevc,
            )
        } {
            return Ok(None);
        }
        if unsafe { step_ready(decoder.0) } {
            break;
        }
    }
    let pts = unsafe { finish_step(decoder.0) };
    Ok((pts > 0 && pts.abs_diff(at) <= SPAN as u64).then_some(pts))
}

pub fn run(q: &Qvr, msg: &Value, history: &History, cancel: &AtomicBool) -> Result<i64> {
    let token = msg["token"].as_i64().context("Missing token")?.try_into()?;
    let at = msg["at"].as_i64().context("Missing time")?;
    let id = msg["id"].as_str().context("Missing camera")?;
    let direction = msg["direction"]
        .as_i64()
        .context("Missing direction")?
        .signum() as i32;
    // At the live edge the next compressed packet may still be in flight.
    // Give the existing stream a chance to deliver it before opening replay.
    if direction > 0 && at.abs_diff(now()) < 500 {
        for _ in 0..12 {
            ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
            let waiting = {
                let recent = history.recent.lock().unwrap();
                !recent.packets.is_empty() && !recent.packets.iter().any(|f| f.stamp > at)
            };
            if !waiting {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
    }
    for buffer in [&history.recent, &history.archive] {
        let packets = buffer.lock().unwrap().packets_from_keyframe(at, direction);
        if packets.is_empty()
            || !packets
                .iter()
                .any(|f| f.stamp >= at && (direction <= 0 || f.stamp > at))
        {
            continue;
        }
        if let Some(pts) = decode(&packets, token, at, direction, cancel)? {
            trace!("Frame step from buffer direction={direction}");
            return Ok(pts);
        }
    }

    // Request pre-roll on both sides of the cursor. QPlay can supply
    // additional keyframe pre-roll. Limit work even for malformed recordings.
    for before in [2000, 4000] {
        ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
        let end = (at + 2000).min(now());
        if direction > 0 && end <= at {
            break;
        }
        let mut archive = match q.archive(id, at - before, end, cancel) {
            Err(e)
                if before == 2000
                    && direction < 0
                    && e.downcast_ref::<u32>() == Some(&0x93010204) =>
            {
                continue;
            }
            other => other?,
        };
        let mut buffer = Buffer::default();
        let mut complete = false;
        for _ in 0..MAX_PACKETS {
            ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
            let Some(frame) = archive.next_frame()? else {
                complete = true;
                break;
            };
            if frame.stamp > end + 1000 || buffer.bytes + frame.bytes.len() > MAX_BYTES {
                break;
            }
            buffer.push(Arc::new(frame));
        }
        drop(archive);
        // Never mistake the last frame of truncated pre-roll for the
        // adjacent frame when a high-bitrate stream exceeds the budget.
        if !complete && !buffer.packets.iter().any(|p| p.stamp >= at) {
            break;
        }
        let packets: Vec<_> = buffer.packets.iter().cloned().collect();
        if let Some(pts) = decode(&packets, token, at, direction, cancel)? {
            *history.archive.lock().unwrap() = buffer;
            trace!("Frame step from recording direction={direction}");
            return Ok(pts);
        }
        if direction > 0 {
            break;
        }
    }
    bail!("No adjacent frame available")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn packet(stamp: i64, nal: u8, hevc: bool) -> Arc<Frame> {
        Arc::new(Frame {
            stamp,
            hevc,
            bytes: vec![0, 0, 0, 1, nal, 1],
        })
    }

    #[test]
    fn bitrate_uses_media_time_and_ignores_duplicates_future_and_old_packets() {
        let mut b = Buffer::default();
        for t in [10, 1000, 2000, 1500, 2000, 2500, 3000, 3500] {
            b.push(packet(t, 0x41, false));
        }
        assert_eq!(b.bitrate(3000), Some(4 * 6 * 8 / 2));
        assert_eq!(b.bitrate(2900), None);
        assert_eq!(b.bitrate(10), None);
        let history = History::default();
        *history.archive.lock().unwrap() = b;
        assert_eq!(history.bitrate(3000), 96);
    }

    #[test]
    fn resume_uses_a_decodable_window_with_forward_frames() {
        let old = History::default();
        let new = History::default();
        old.recent.lock().unwrap().push(packet(100, 0x65, false));
        assert!(new.resume_from(&old, 100).is_empty());
        for (t, nal) in [(0, 0x65), (100, 0x41), (180, 0x41)] {
            old.archive.lock().unwrap().push(packet(t, nal, false));
        }
        let packets = new.resume_from(&old, 100);
        assert_eq!(packets.len(), 3);
        assert_eq!(packets[0].stamp, 0);
        assert!(Arc::ptr_eq(
            &packets[2],
            &new.archive.lock().unwrap().packets[2]
        ));
        assert!(History::default().resume_from(&new, 180).is_empty());
    }

    #[test]
    fn history_starts_before_the_current_keyframe_when_reversing() {
        let mut b = Buffer::default();
        for (t, nal) in [(0, 0x65), (100, 0x41), (175, 0x65), (220, 0x41)] {
            b.push(packet(t, nal, false));
        }
        assert_eq!(b.packets_from_keyframe(175, -1)[0].stamp, 0);
        assert_eq!(b.packets_from_keyframe(175, 1)[0].stamp, 175);
        assert!(random_access(&packet(100, 19 << 1, true)));
        assert!(!random_access(&packet(100, 1 << 1, true)));
        b.push(packet(6001, 0x41, false));
        assert!(b.packets_from_keyframe(175, -1).is_empty());
        b.push(packet(20000, 0x41, false));
        assert_eq!(b.packets.len(), 1);
    }

    #[test]
    fn select_by_presentation_time_even_with_uneven_intervals() {
        let video = include_bytes!("../../assets/demo.h264");
        let starts: Vec<_> = video
            .windows(5)
            .enumerate()
            .filter(|(_, header)| *header == [0, 0, 0, 1, 9])
            .map(|(i, _)| i)
            .collect();
        let stamps = [1000, 1040, 1150, 1170, 1200, 1280];
        let packets: Vec<_> = starts
            .windows(2)
            .zip(stamps)
            .map(|(w, stamp)| {
                Arc::new(Frame {
                    stamp,
                    hevc: false,
                    bytes: video[w[0]..w[1]].to_vec(),
                })
            })
            .collect();
        let cancel = AtomicBool::new(false);
        for (at, direction, expected) in [
            (1150, -1, Some(1040)),
            (1150, 1, Some(1170)),
            (1160, 0, Some(1150)),
            (1000, -1, None),
            (1280, 1, None),
        ] {
            assert_eq!(
                decode(&packets, -1, at, direction, &cancel).unwrap(),
                expected
            );
        }
        cancel.store(true, Ordering::Relaxed);
        assert!(decode(&packets, -1, 1150, 1, &cancel).is_err());
    }
}
