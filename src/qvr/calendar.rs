use super::*;
use std::sync::atomic::Ordering;

fn day_stamp(stamp: i64, begin: i64, end: i64) -> Option<i64> {
    // A replay can start on the keyframe just before local midnight.
    (stamp >= begin - 10_000 && stamp < end).then_some(stamp.max(begin))
}

impl Qvr {
    pub fn scan_calendar(
        &self,
        request: &Value,
        cancel: &AtomicBool,
        mut publish: impl FnMut(Value),
    ) -> Result<()> {
        let ids: Vec<String> = serde_json::from_value(request["ids"].clone())?;
        ensure!(
            !ids.is_empty() && ids.iter().all(|id| self.channels.contains(id)),
            "Invalid camera list"
        );
        let days = request["days"].as_array().context("Missing dates")?;
        // The month is sent newest day first, excluding cached days.
        let Some(first) = days.last() else {
            return Ok(());
        };
        let start = first["begin"].as_i64().context("Missing start")?;
        let end = days[0]["end"].as_i64().context("Missing end")?;
        let mut logs = request["logs"] == true && !self.logs_denied.load(Ordering::Relaxed);
        if let Ok(rows) = self.timeline(&ids, start, end, cancel) {
            let mut missing = vec![];
            for day in days {
                let info = timeline::summarize(&rows, day)?;
                if info["id"].is_string() && info["event"] != true {
                    missing.push((
                        day["begin"].as_i64().context("Missing start")?,
                        day["end"].as_i64().context("Missing end")?,
                    ));
                }
                publish(info);
            }
            // Some surveillance events don't produce alarm recordings.
            // Show the intervals immediately, then supplement them from logs.
            if logs && request["timelineOnly"] != true && !missing.is_empty() {
                let dates = self.event_days(&ids, &missing, cancel)?;
                if !dates.is_empty() {
                    publish(json!({"eventDays":dates}));
                }
            }
            return Ok(());
        }
        // Never start playback sessions for an automatic timeline refresh.
        if request["timelineOnly"] == true {
            bail!("Timeline unavailable")
        }
        trace!("Calendar using sequential playback checks");
        let mut incomplete = false;
        let mut probed = false;
        let mut failures = 0;
        for day in days {
            let begin = day["begin"].as_i64().context("Missing start")?;
            let end = day["end"].as_i64().context("Missing end")?;
            let mut hit = day["recording"].clone();
            for id in &ids {
                if !hit.is_null() {
                    break;
                }
                // A QPlay probe takes several HTTP calls. Space out new sessions
                // even when an empty interval returns immediately.
                if probed && FIXTURE.get().is_none() {
                    std::thread::sleep(Duration::from_millis(450));
                }
                ensure!(
                    !cancel.load(Ordering::Relaxed) && self.preview_delay().is_zero(),
                    "Scan stopped"
                );
                probed = true;
                let frame = self
                    .background_archive(id, begin, end, cancel)
                    .and_then(|mut archive| archive.next_frame());
                match frame {
                    Ok(frame) => {
                        failures = 0;
                        if let Some(stamp) = frame.and_then(|f| day_stamp(f.stamp, begin, end)) {
                            hit = json!({"id":id, "stamp":stamp});
                        }
                    }
                    Err(e) if e.downcast_ref::<u32>() == Some(&0x93010204) => failures = 0,
                    Err(_) => {
                        incomplete = true;
                        failures += 1;
                        ensure!(failures < 3, "Playback checks failed");
                    }
                }
            }
            ensure!(
                !cancel.load(Ordering::Relaxed) && self.preview_delay().is_zero(),
                "Scan stopped"
            );
            let mut event = day["event"] == true;
            if logs && !event && !hit.is_null() {
                match self.event_days(&ids, &[(begin, end)], cancel) {
                    Ok(found) => event = !found.is_empty(),
                    Err(_) => {
                        // Don't retry a failed log query for every remaining day.
                        logs = false;
                        incomplete = true;
                    }
                }
            }
            publish(json!({"day":begin, "id":hit["id"], "stamp":hit["stamp"], "event":event}));
        }
        ensure!(!incomplete, "Some calendar checks failed");
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accept_short_preroll_but_never_the_next_day() {
        assert_eq!(day_stamp(99_000, 100_000, 200_000), Some(100_000));
        assert_eq!(day_stamp(70_000, 100_000, 200_000), None);
        assert_eq!(day_stamp(200_000, 100_000, 200_000), None);
    }
}
