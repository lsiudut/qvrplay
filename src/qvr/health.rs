use super::*;

// An unused secondary stream can be idle on a healthy camera. Recording
// state and recording errors are independent of connectivity as well.
pub(super) fn connection(camera: &Value) -> &'static str {
    if matches!(&camera["video_enabled"], Value::Bool(false))
        || camera["video_enabled"] == 0
        || camera["video_enabled"] == "0"
    {
        return "Disabled";
    }
    match camera["status"]
        .as_str()
        .unwrap_or("")
        .trim_start_matches("NVR_CAM_")
    {
        "CONNECTED" => "Connected",
        "CONNECTING" | "RECONNECTING" => "Connecting",
        "DISABLED" => "Disabled",
        "CONNECT_IDLE" | "IDLE" | "DISCONNECTED" | "OFFLINE" | "ERROR" | "CONNECT_ERROR"
        | "CONNECT_FAILED" | "CONNECT_FAIL" | "CONNECTION_LOST" | "CONNECT_TIMEOUT" => "Inactive",
        _ => "Unknown",
    }
}

impl Qvr {
    pub fn health(&self, m: &Value, cancel: &AtomicBool) -> Result<Value> {
        let mut result = json!({});
        if self.camera_source == CameraSource::Management && m["initial"] != true {
            let statuses = self
                .pool
                .requests(Priority::Background, Some(cancel))
                .object("Camera status", self.camera_list()?);
            let mut updates = serde_json::Map::new();
            if let Some(rows) = statuses.as_ref().ok().and_then(|v| v["datas"].as_array()) {
                for row in rows {
                    if let Some(id) = row["guid"].as_str()
                        && let Some(camera) =
                            self.channels.iter().find(|c| c.eq_ignore_ascii_case(id))
                    {
                        updates.insert(camera.clone(), json!(connection(row)));
                    }
                }
            }
            // Missing data, permission errors and failed polls are not outages.
            result["states"] = Value::Object(updates);
        }
        if let (Some(begin), Some(end)) = (m["begin"].as_i64(), m["end"].as_i64())
            && !self.channels.is_empty()
            && self.preview_delay().is_zero()
        {
            match self.reconnections(begin, end, cancel) {
                Ok(events) => {
                    result["events"] = Value::Array(events);
                    result["until"] = json!(end);
                }
                Err(_) => trace!("Connection history unavailable"),
            }
        }
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_camera_connectivity_controls_availability() {
        let mut cam = json!({"status":"NVR_CAM_CONNECTED", "rec_state":"NOT_RECORDING",
            "stream_state":[{"status":"NVR_CAM_CONNECT_IDLE"}]});
        assert_eq!(connection(&cam), "Connected");
        cam["status"] = json!("NVR_CAM_CONNECTING");
        assert_eq!(connection(&cam), "Connecting");
        cam["status"] = json!("NVR_CAM_DISCONNECTED");
        assert_eq!(connection(&cam), "Inactive");
        cam["status"] = json!("future");
        assert_eq!(connection(&cam), "Unknown");
        cam["video_enabled"] = json!(0);
        assert_eq!(connection(&cam), "Disabled");
    }
}
