use crate::{
    emit,
    media::Cancel,
    qvr::{Frame, Qvr},
};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    io::Write,
    process::{Command, Stdio},
    sync::{
        Arc,
        atomic::Ordering,
        mpsc::{self, RecvTimeoutError},
    },
    thread,
    time::{Duration, Instant},
};

// Keep the blocking HTTPS read off the muxer's thread. Dropping the receiver
// stops the producer on its next frame, even when the network is stalled.
fn frames(
    q: Arc<Qvr>,
    id: String,
    start: i64,
    end: i64,
    cancel: Cancel,
) -> mpsc::Receiver<Result<Option<Frame>>> {
    let (tx, rx) = mpsc::sync_channel(2);
    thread::spawn(move || {
        let run = || -> Result<()> {
            let mut from = start;
            let mut last = None;
            while from < end && !cancel.load(Ordering::Relaxed) {
                // Bound each QPlay transfer independently for lengthy downloads.
                let until = (from + 120_000).min(end);
                let mut stream = q.archive(&id, from, until, &cancel)?;
                let previous = last;
                while let Some(frame) = stream.next()? {
                    if cancel.load(Ordering::Relaxed) {
                        return Ok(());
                    }
                    // QPlay can repeat a GOP at each session boundary. Keep
                    // the very first pre-roll so the output starts on a keyframe.
                    if previous.is_some_and(|t| frame.stamp <= t) {
                        continue;
                    }
                    last = Some(last.unwrap_or(frame.stamp).max(frame.stamp));
                    if tx.send(Ok(Some(frame))).is_err() {
                        return Ok(());
                    }
                }
                from = until;
            }
            Ok(())
        };
        let _ = tx.send(run().map(|_| None));
    });
    rx
}

fn next(rx: &mpsc::Receiver<Result<Option<Frame>>>, cancel: &Cancel) -> Result<Option<Frame>> {
    loop {
        ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(frame) => return frame,
            Err(RecvTimeoutError::Disconnected) => bail!("Download interrupted"),
            Err(RecvTimeoutError::Timeout) => {}
        }
    }
}

pub fn export(q: Arc<Qvr>, m: &Value, cancel: &Cancel) -> Result<()> {
    let token = &m["token"];
    let path = std::path::Path::new(m["path"].as_str().context("Choose an MP4 file")?);
    let id = m["id"].as_str().context("Select a camera")?;
    let start = m["start"].as_i64().context("Choose start")?;
    let end = m["end"].as_i64().context("Choose end")?;
    ensure!(
        start > 0 && end > start && end - start <= 26 * 3600000,
        "Select a range within one day"
    );
    let fps = m["fps"].as_u64().unwrap_or(25).clamp(1, 120).to_string();
    ensure!(
        path.is_absolute() && !path.exists(),
        "Choose a new local filename"
    );
    let out = tempfile::NamedTempFile::new_in(path.parent().context("Missing export folder")?)?;
    let rx = frames(q, id.into(), start, end, cancel.clone());
    let first = next(&rx, cancel)?.context("No footage to export")?;
    let hevc = first.hevc;
    let format = if hevc { "hevc" } else { "h264" };
    let mut child = Command::new("ffmpeg")
        .args([
            "-nostdin", "-v", "error", "-y", "-f", format, "-r", &fps, "-i", "pipe:0", "-c:v",
            "copy", "-an", "-f", "mp4",
        ])
        .arg(out.path())
        .stdin(Stdio::piped())
        .spawn()
        .context("Install ffmpeg for export")?;
    let result = (|| -> Result<()> {
        let mut pipe = child.stdin.take().unwrap();
        let mut frame = first;
        let mut bytes = 0u64;
        let mut stamp = start;
        let mut updated = None;
        loop {
            ensure!(frame.hevc == hevc, "Recording changes codec");
            pipe.write_all(&frame.bytes)?;
            bytes += frame.bytes.len() as u64;
            stamp = stamp.max(frame.stamp).min(end);
            if updated.is_none_or(|t: Instant| t.elapsed() >= Duration::from_millis(200)) {
                emit(json!({"type":"progress","token":token,"bytes":bytes,
                    "percent":((stamp-start)*100/(end-start)).min(99)}));
                updated = Some(Instant::now());
            }
            match next(&rx, cancel)? {
                Some(f) => frame = f,
                None => break,
            }
        }
        emit(json!({"type":"progress","token":token,"bytes":bytes,"percent":99,"finishing":true}));
        Ok(())
    })();
    if result.is_err() {
        let _ = child.kill();
    }
    let status = child.wait()?;
    result?;
    ensure!(status.success(), "Could not create MP4");
    ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
    out.persist_noclobber(path)
        .context("Could not save MP4. Choose a new filename.")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cancellation_interrupts_stalled_reader() {
        let (_tx, rx) = mpsc::sync_channel(1);
        let cancel = Cancel::default();
        let stop = cancel.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(10));
            stop.store(true, Ordering::Relaxed)
        });
        let t = Instant::now();
        assert!(next(&rx, &cancel).is_err());
        assert!(t.elapsed() < Duration::from_secs(2));
    }
}
