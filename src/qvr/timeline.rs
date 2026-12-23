// Fetch normal and alarm recordings for the visible date range.
use super::*;
use futures_util::{SinkExt, StreamExt};
use std::sync::atomic::Ordering;
use tokio::time::timeout;
use tokio_tungstenite::{
    WebSocketStream,
    tungstenite::{
        Message,
        handshake::{client::generate_key, derive_accept_key},
        protocol::{Role, WebSocketConfig},
    },
};

type Socket = WebSocketStream<reqwest::Upgraded>;
const PROTOCOL: &str = "notify-protocol";
const MAX_MESSAGE: usize = 4 << 20;
const WAIT: Duration = Duration::from_secs(5);

#[derive(Debug)]
pub(super) struct Interval {
    id: String,
    start: i64,
    end: i64,
    alarm: bool,
}

impl Qvr {
    async fn calendar_socket(&self) -> Result<Socket> {
        // Use the same HTTPS origin and certificate policy as login. Send the
        // session ID only after completing the WebSocket handshake.
        let key = generate_key();
        let response = reqwest::Client::builder()
            .https_only(true)
            .no_proxy()
            .http1_only()
            .redirect(redirect::Policy::none())
            .danger_accept_invalid_certs(self.insecure)
            .build()?
            .get(self.origin.join("qvrpro/pangu/")?)
            .header("Connection", "Upgrade")
            .header("Upgrade", "websocket")
            .header("Sec-WebSocket-Version", "13")
            .header("Sec-WebSocket-Protocol", PROTOCOL)
            .header("Sec-WebSocket-Key", &key)
            .send()
            .await?;
        if matches!(response.status().as_u16(), 429 | 503) {
            self.pool.busy(None);
        }
        let headers = response.headers();
        ensure!(
            response.status() == 101
                && headers
                    .get("Upgrade")
                    .is_some_and(|h| h.as_bytes().eq_ignore_ascii_case(b"websocket"))
                && headers
                    .get("Connection")
                    .and_then(|h| h.to_str().ok())
                    .is_some_and(|v| v
                        .split(',')
                        .any(|k| k.trim().eq_ignore_ascii_case("upgrade")))
                && headers
                    .get("Sec-WebSocket-Protocol")
                    .is_some_and(|h| h == PROTOCOL)
                && headers
                    .get("Sec-WebSocket-Accept")
                    .is_some_and(|h| h == &derive_accept_key(key.as_bytes()))
                && !headers.contains_key("Sec-WebSocket-Extensions"),
            "Calendar WebSocket unavailable"
        );
        let config = WebSocketConfig::default()
            .max_message_size(Some(MAX_MESSAGE))
            .max_frame_size(Some(MAX_MESSAGE));
        Ok(
            WebSocketStream::from_raw_socket(response.upgrade().await?, Role::Client, Some(config))
                .await,
        )
    }

    pub(super) fn timeline(
        &self,
        ids: &[String],
        begin: i64,
        end: i64,
        cancel: &AtomicBool,
    ) -> Result<Vec<Interval>> {
        ensure!(
            FIXTURE.get().is_none() && self.preview_delay().is_zero(),
            "Timeline unavailable"
        );
        let started = std::time::Instant::now();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        let requests = self.pool.requests(Priority::Background, Some(cancel));
        let mut socket = {
            let _slot = requests.acquire()?;
            runtime.block_on(async { timeout(WAIT, self.calendar_socket()).await })??
        };
        let mut intervals = vec![];
        for (i, id) in ids.iter().enumerate() {
            // Yield to playback between channels, even with a pool of one.
            let _slot = requests.acquire()?;
            let command = (i + 1).to_string();
            let request = json!({"server":{"notice_reason":{
                "action":0,"type":19,"command_id":command,"sid":self.sid,"token":"",
                "input":{"stream_id":0,"channel_guid":id,"start_time":begin.to_string(),
                         "end_time":end.to_string(),"type":5}
            }}});
            let rows = runtime.block_on(async {
                timeout(WAIT, async {
                    socket.send(Message::text(request.to_string())).await?;
                    while let Some(message) = socket.next().await {
                        ensure!(!cancel.load(Ordering::Relaxed), "Cancelled");
                        let Message::Text(text) = message? else {
                            continue;
                        };
                        let value: Value = serde_json::from_str(&text)?;
                        let server = &value["server"];
                        let notice = &server["notice_reason"];
                        if notice["command_id"] == command && notice["type"] == 19 {
                            return parse_intervals(server, id);
                        }
                    }
                    bail!("Timeline disconnected")
                })
                .await
            })??;
            intervals.extend(rows);
            ensure!(intervals.len() <= 50000, "Timeline too large");
        }
        runtime.block_on(async {
            let _ = timeout(Duration::from_millis(200), socket.close(None)).await;
        });
        trace!(
            "Timeline channels={} intervals={} elapsed_ms={}",
            ids.len(),
            intervals.len(),
            started.elapsed().as_millis()
        );
        Ok(intervals)
    }
}

fn number(v: &Value) -> Result<i64> {
    v.as_i64()
        .or_else(|| v.as_str()?.parse().ok())
        .context("Missing interval field")
}

fn parse_intervals(server: &Value, id: &str) -> Result<Vec<Interval>> {
    let channel = server["long_response_data"]["timeline_info_list"]
        .as_array()
        .and_then(|rows| {
            rows.iter().find(|row| {
                row["channel_guid"]
                    .as_str()
                    .is_some_and(|s| s.eq_ignore_ascii_case(id))
            })
        })
        .context("Missing channel timeline")?;
    ensure!(
        channel["hint"].is_null() || number(&channel["hint"])? == 0,
        "Incomplete timeline"
    );
    let rows = channel["interval_list"]
        .as_array()
        .context("Missing intervals")?;
    rows.iter()
        .map(|row| {
            let start = number(&row["start_time"])?;
            let end = number(&row["end_time"])?;
            ensure!(end >= start, "Invalid interval");
            Ok(Interval {
                id: id.to_owned(),
                start,
                end,
                alarm: number(&row["type"])? & 1 != 0,
            })
        })
        .collect()
}

// The UI supplies local-midnight boundaries. Intersect each channel with
// those boundaries so cross-midnight recordings and DST changes work.
pub(super) fn summarize(rows: &[Interval], day: &Value) -> Result<Value> {
    let a = number(&day["begin"])?;
    let b = number(&day["end"])?;
    let mut hit = day["recording"].clone();
    let mut event = day["event"] == true;
    let mut ranges = vec![];
    for row in rows {
        let start = row.start.max(a);
        let end = row.end.min(b);
        if start >= end {
            continue;
        }
        if hit["stamp"].as_i64().is_none_or(|t| start < t) {
            hit = json!({"id":row.id,"stamp":start});
        }
        event |= row.alarm;
        ranges.push(json!({"id":row.id,"start":start,"end":end,"event":row.alarm}));
    }
    Ok(json!({"day":a,"stamp":hit["stamp"],"id":hit["id"],"event":event,"ranges":ranges,"until":b}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn incomplete_results_cannot_confirm_recording_gaps() {
        let data = json!({"long_response_data":{"timeline_info_list":[
            {"channel_guid":"A","hint":"1","interval_list":[]}
        ]}});
        assert!(parse_intervals(&data, "A").is_err());
    }

    #[cfg(feature = "smoke")]
    #[test]
    #[ignore = "requires an authorized recorder and login JSON on stdin"]
    fn recorder_month() {
        let input: Value = serde_json::from_reader(std::io::stdin()).unwrap();
        let (q, _) = Qvr::login(
            input["host"].as_str().unwrap(),
            input["user"].as_str().unwrap(),
            input["password"].as_str().unwrap(),
            input["allow"] == true,
            1,
        )
        .unwrap();
        let begin = input["begin"].as_i64().unwrap();
        let end = input["end"].as_i64().unwrap();
        let ids = &q.channels[..q.channels.len().min(2)];
        let start = std::time::Instant::now();
        let rows = q
            .timeline(ids, begin, end, &AtomicBool::new(false))
            .unwrap_or_else(|_| panic!("WebSocket timeline failed"));
        eprintln!(
            "{} channels, {} intervals, {} alarms in {:?}",
            ids.len(),
            rows.len(),
            rows.iter().filter(|r| r.alarm).count(),
            start.elapsed()
        );
    }

    #[test]
    fn filter_by_channel_clip_and_find_first_recording() {
        let data = json!({"long_response_data":{"timeline_info_list":[
            {"channel_guid":"B","interval_list":[]},
            {"channel_guid":"a","interval_list":[
                {"start_time":"180","end_time":"300","type":1},
                {"start_time":80,"end_time":130,"type":4}
            ]}
        ]}});
        let rows = parse_intervals(&data, "A").unwrap();
        assert!(parse_intervals(&data, "B").unwrap().is_empty());
        assert!(parse_intervals(&data, "C").is_err());
        let d = summarize(&rows, &json!({"begin":100,"end":200})).unwrap();
        assert_eq!(d["stamp"], 100);
        assert_eq!(d["ranges"][0]["end"], 200);
        assert_eq!(d["ranges"][1]["event"], false);
        assert_eq!(d["event"], true);
        let d = summarize(&rows, &json!({"begin":300,"end":400})).unwrap();
        assert!(d["stamp"].is_null());
        assert_eq!(d["event"], false);
    }
}
