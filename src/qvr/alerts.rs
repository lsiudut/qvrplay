use super::*;
use std::sync::atomic::Ordering;

fn number(v: &Value) -> Option<i64> {
    v.as_i64().or_else(|| v.as_str()?.parse().ok())
}

// Some firmware sends permission errors in JSON with HTTP 200.
fn denied_code(value: &Value) -> bool {
    let code = number(value).map(|n| n as u32).or_else(|| {
        let hex = value.as_str()?.strip_prefix("0x")?;
        u32::from_str_radix(hex, 16).ok()
    });
    matches!(code, Some(403 | 0x94020009 | 0xb1000002))
}

// The SDK exposes localized content. Exclude endings first because they
// can include the same "motion detected" words as the start notification.
fn motion_started(content: &str) -> bool {
    let lower = content.to_lowercase();
    let words: Vec<_> = lower
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect();
    let has = |terms: &[&str]| words.iter().any(|w| terms.contains(w));
    if has(&[
        "stop",
        "stops",
        "stopped",
        "end",
        "ended",
        "ends",
        "finished",
        "cleared",
        "inactive",
        "disabled",
        "off",
        "no",
        "not",
        "nie",
        "koniec",
        "brak",
        "ustał",
        "zakończono",
        "zatrzymano",
        "zakończenie",
    ]) {
        return false;
    }
    (has(&["motion", "movement"])
        && has(&[
            "detected",
            "started",
            "start",
            "triggered",
            "detection",
            "began",
        ]))
        || (has(&["ruch", "ruchu"])
            && has(&[
                "wykryto",
                "wykrycie",
                "wykryty",
                "rozpoczęto",
                "detekcja",
                "wykrywanie",
            ]))
}

// QVR Pro 2.7 calls the collection "items", SDK 1.2 calls it "item".
fn page(v: &Value, channels: &[String], offset: i64, begin: i64, end: i64) -> Result<Value> {
    let code = number(&v["code"]);
    trace!("Surveillance logs code={code:?}");
    ensure!(
        code == Some(200),
        "QVR denied surveillance logs or could not read them."
    );
    let rows = v["items"]
        .as_array()
        .or_else(|| v["item"].as_array())
        .context("No surveillance log list")?;
    let mut entries = Vec::new();
    for row in rows {
        let Some(stamp) = number(&row["UTC_time"]).or_else(|| number(&row["UTC_time_s"])) else {
            continue;
        };
        if !(begin..=end).contains(&stamp) || number(&row["log_type"]).is_some_and(|t| t != 3) {
            continue;
        }
        let id = row["global_channel_id"].as_str().unwrap_or_default();
        let camera = channels.iter().find(|c| c.eq_ignore_ascii_case(id));
        if !channels.is_empty() && camera.is_none() {
            continue;
        }
        // Without discovery, authorized log entries are read-only. Never
        // promote an identifier found in a log into a playable channel.
        let detail: String = row["content"]
            .as_str()
            .unwrap_or("Surveillance event")
            .chars()
            .take(400)
            .collect();
        let source = row["source_name"].as_str().unwrap_or_default();
        let label = camera.map_or(source, String::as_str);
        entries.push(json!({"event":true, "id":camera, "start":stamp, "end":stamp+5000, "detail":detail,
            "source":source, "motion":motion_started(&detail), "reconnected":number(&row["event_id"]) == Some(0x20050004),
            "key":format!("{label}:{stamp}:{}",row["log_id"]), "level":number(&row["level"]).unwrap_or(0)}));
    }
    let next = offset + rows.len() as i64;
    let more = !rows.is_empty() && number(&v["totalItems"]).is_some_and(|total| next < total);
    trace!("Surveillance logs matched={} more={more}", entries.len());
    Ok(json!({"entries":entries,"next":next,"more":more}))
}

impl Qvr {
    pub fn alerts(&self, m: &Value) -> Result<Value> {
        let begin = m["begin"].as_i64().context("Missing day")?;
        let end = m["end"].as_i64().context("Missing end")?;
        let offset = m["offset"].as_i64().unwrap_or_default();
        let channels = match m["id"].as_str() {
            Some(id) => {
                let camera = self
                    .channels
                    .iter()
                    .find(|c| *c == id)
                    .context("Unknown camera")?;
                std::slice::from_ref(camera)
            }
            None => &self.channels,
        };
        self.log_page(channels, begin, end, offset, 50, None)
    }

    // Background lookups are independent of the selected date and drawer cursor.
    pub fn motion_window(&self, m: &Value, cancel: &AtomicBool) -> Result<Value> {
        let begin = m["begin"].as_i64().context("Missing start")?;
        let end = m["end"].as_i64().context("Missing end")?;
        ensure!(
            begin <= end && end.saturating_sub(begin) <= 120_000,
            "Invalid motion window"
        );
        let mut entries = Vec::new();
        let mut offset = 0;
        for _ in 0..3 {
            let page = self.log_page(&self.channels, begin, end, offset, 500, Some(cancel))?;
            for row in page["entries"].as_array().context("Missing log entries")? {
                if row["motion"] == true {
                    entries.push(
                        json!({"id":row["id"], "start":row["start"], "end":row["end"],
                        "event":true, "motion":true}),
                    );
                }
            }
            if page["more"] != true {
                break;
            }
            offset = page["next"].as_i64().context("Missing log offset")?;
        }
        Ok(json!({"begin": begin, "end": end, "entries": entries}))
    }

    fn log_page(
        &self,
        ids: &[String],
        begin: i64,
        end: i64,
        offset: i64,
        limit: usize,
        cancel: Option<&AtomicBool>,
    ) -> Result<Value> {
        const DENIED: &str = "Surveillance logs are unavailable for this account.";
        ensure!(!self.logs_denied.load(Ordering::Relaxed), DENIED);
        let mut request = self.get("logs/logs")?.query(&[
            ("log_type", "3"),
            ("sort_field", "time"),
            ("dir", "DESC"),
            ("start_time", &begin.to_string()),
            ("end_time", &end.to_string()),
            ("start", &offset.to_string()),
            ("max_results", &limit.to_string()),
        ]);
        if ids.is_empty() {
            ensure!(
                self.camera_source == CameraSource::Unavailable,
                "No accessible QVR Pro cameras"
            );
        } else {
            request = request.query(&[("global_channel_id", ids.join(","))]);
        }
        let result = self
            .pool
            .requests(Priority::Background, cancel)
            .object("Surveillance logs", request);
        let denied = match &result {
            Ok(v) => denied_code(&v["code"]) || denied_code(&v["error_code"]),
            Err(e) => {
                e.downcast_ref::<reqwest::StatusCode>() == Some(&reqwest::StatusCode::FORBIDDEN)
            }
        };
        if denied {
            trace!("Surveillance logs denied for this session");
            self.logs_denied.store(true, Ordering::Relaxed);
            bail!(DENIED);
        }
        let data = result?;
        page(&data, ids, offset, begin, end)
    }

    // Read recent recoveries even when the viewer is browsing an older day.
    // Bound the initial backfill on recorders with heavy motion traffic.
    pub(super) fn reconnections(
        &self,
        begin: i64,
        end: i64,
        cancel: &AtomicBool,
    ) -> Result<Vec<Value>> {
        let mut offset = 0;
        let mut events = Vec::new();
        for _ in 0..3 {
            let page = self.log_page(&self.channels, begin, end, offset, 500, Some(cancel))?;
            for row in page["entries"].as_array().context("Missing log entries")? {
                if row["reconnected"] == true {
                    events.push(json!({"id":row["id"], "stamp":row["start"], "key":row["key"]}));
                }
            }
            if page["more"] != true {
                break;
            }
            offset = page["next"].as_i64().context("Missing log offset")?;
        }
        Ok(events)
    }

    // Dates are newest first. A descending page can cover many days.
    // Once we find one event, skip the rest of that day and any more
    // recent dates with no matches, even if a camera generates many alerts.
    pub(super) fn event_days(
        &self,
        ids: &[String],
        mut days: &[(i64, i64)],
        cancel: &AtomicBool,
    ) -> Result<Vec<i64>> {
        let mut found = vec![];
        let mut offset = 0;
        while let (Some(&(_, end)), Some(&(begin, _))) = (days.first(), days.last()) {
            // An optional log lookup cannot invalidate a recording day.
            let page = match self.log_page(ids, begin, end - 1, offset, 50, Some(cancel)) {
                Err(_) if self.logs_denied.load(Ordering::Relaxed) => break,
                result => result?,
            };
            let mut consumed = 0;
            for row in page["entries"].as_array().context("Missing log entries")? {
                let Some(t) = row["start"].as_i64() else {
                    continue;
                };
                for (i, &(a, b)) in days.iter().enumerate() {
                    if t < b {
                        consumed = consumed.max(i + 1);
                        if t >= a {
                            if !found.contains(&a) {
                                found.push(a);
                            }
                            break;
                        }
                    }
                }
            }
            if page["more"] != true {
                break;
            }
            if consumed > 0 {
                days = &days[consumed..];
                offset = 0;
            } else {
                offset = page["next"].as_i64().context("Missing log offset")?;
            }
        }
        Ok(found)
    }

    // Viewer-only users may have playback rights without access to the log.
    // Probe the next alarm recording for one camera on explicit request.
    pub fn alarm(&self, m: &Value) -> Result<Value> {
        let id = m["id"].as_str().context("Choose a camera")?;
        let start = m["begin"].as_i64().context("Missing start")?;
        let end = m["end"].as_i64().context("Missing end")?;
        let mut archive = self.recording(
            id,
            start,
            end,
            "1",
            self.pool.requests(Priority::Background, None),
        )?;
        let entry = archive
            .next_frame()?
            .filter(|f| f.stamp >= start - 10000 && f.stamp <= end)
            .map(|f| {
                json!({"id":id,"event":true,"detail":"Alarm recording","start":f.stamp,
                "end":f.stamp+5000,"key":format!("alarm:{id}:{}",f.stamp)})
            });
        Ok(json!({"entries":entry.into_iter().collect::<Vec<_>>()}))
    }

    /// Omit image_ts for the current camera image. Timestamped requests
    /// must never fall back to a live JPEG for a historical event.
    pub fn snapshot(&self, id: &str, stamp: Option<i64>, cancel: &AtomicBool) -> Result<Vec<u8>> {
        ensure!(self.channels.iter().any(|c| c == id), "Unknown camera");
        ensure!(self.preview_delay().is_zero(), "Recorder busy");
        let mut req = self
            .get(&format!("camera/snapshot/{id}"))?
            .query(&[("ver", "1.2.0")])
            .timeout(Duration::from_secs(5));
        if let Some(t) = stamp {
            req = req.query(&[("image_ts", t)]);
        }
        let (res, _permit) = self
            .pool
            .requests(Priority::Background, Some(cancel))
            .response("Snapshot", req)?;
        let mut data = Vec::new();
        res.take(8 << 20).read_to_end(&mut data)?;
        ensure!(data.starts_with(&[0xff, 0xd8]), "Snapshot unavailable");
        Ok(data)
    }

    pub fn preview_delay(&self) -> Duration {
        self.pool.preview_delay()
    }

    pub fn thumbnail(
        &self,
        m: &Value,
        cancel: &AtomicBool,
        jpeg: impl FnOnce(&[u8]) -> bool,
        recording: impl FnOnce(i64, Archive<'_>) -> Result<()>,
    ) -> Result<()> {
        ensure!(self.preview_delay().is_zero(), "Recorder busy");
        let id = m["id"].as_str().context("Missing camera")?;
        let t = m["stamp"].as_i64().context("Missing timestamp")?;
        ensure!(self.channels.iter().any(|c| c == id), "Unknown camera");
        if FIXTURE.get().is_none() && !self.snapshot_denied.load(Ordering::Relaxed) {
            if let Ok(jpg) = self.snapshot(id, Some(t), cancel)
                && jpeg(&jpg)
            {
                return Ok(());
            }
            ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
            ensure!(self.preview_delay().is_zero(), "Recorder busy");
            // Some recorders return a JSON error even on HTTP 200.
            self.snapshot_denied.store(true, Ordering::Relaxed);
        }
        recording(t, self.background_archive(id, t, t + 3000, cancel)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn motion_filter_rejects_stops_and_non_motion_events() {
        for text in [
            "Motion detected",
            "Motion detection started.",
            "Wykryto ruch",
            "Rozpoczęto wykrywanie ruchu",
        ] {
            assert!(motion_started(text), "{text}");
        }
        for text in [
            "No motion detected",
            "Motion detection stopped",
            "Movement ended",
            "Camera connected",
            "Zakończono wykrywanie ruchu",
            "Ruch ustał",
        ] {
            assert!(!motion_started(text), "{text}");
        }
    }

    #[test]
    fn permission_errors_are_distinct_from_temporary_failures() {
        for code in [
            json!(403),
            json!("2483159049"),
            json!("0xB1000002"),
            json!(0x94020009u32 as i32),
        ] {
            assert!(denied_code(&code));
        }
        for code in [json!(503), json!(200), Value::Null] {
            assert!(!denied_code(&code));
        }
    }

    #[test]
    fn only_listed_camera_events_in_range() {
        let data = json!({"code":200,"totalItems":8,"items":[
            {"global_channel_id":"A","UTC_time_s":"123","event_id":537198596,"log_id":2,"log_type":3},
            {"global_channel_id":"b","UTC_time":125},{"global_channel_id":"a","UTC_time":4},
            {"global_channel_id":"a","UTC_time":126,"log_type":1}
        ]});
        let p = page(&data, &["a".into()], 2, 110, 130).unwrap();
        assert_eq!(p["entries"].as_array().unwrap().len(), 1);
        assert_eq!(p["entries"][0]["id"], "a");
        assert_eq!(p["entries"][0]["reconnected"], true);
        assert_eq!(p["more"], true);
        assert_eq!(p["next"], 6);
        assert!(page(&json!({"code":2483159049u32}), &[], 0, 1, 2).is_err());
    }
}
