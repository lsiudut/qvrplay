use qvrplay_core::{Qvr, install_fixture};
use serde_json::json;
use std::sync::atomic::AtomicBool;

#[test]
fn playback_window_pages_only_authorized_motion_starts() {
    install_fixture(|request| {
        let request = request.build()?;
        let url = request.url();
        let data = match url.path() {
            "/cgi-bin/authLogin.cgi" => b"<authSid>demo</authSid>".to_vec(),
            "/qvrpro/camera/list" => br#"{"datas":[{"guid":"camera"}]}"#.to_vec(),
            "/qvrpro/logs/logs" => {
                let query: std::collections::HashMap<_, _> = url.query_pairs().collect();
                assert_eq!(query["start_time"], "100000");
                assert_eq!(query["end_time"], "190000");
                assert_eq!(query["global_channel_id"], "camera");
                let rows = match query["start"].as_ref() {
                    "0" => json!([
                        {"global_channel_id":"camera", "UTC_time":140000, "content":"Motion detection stopped"},
                        {"global_channel_id":"other", "UTC_time":130000, "content":"Motion detected"}
                    ]),
                    "2" => json!([
                        {"global_channel_id":"camera", "UTC_time":120000, "content":"Motion detected"},
                        {"global_channel_id":"camera", "UTC_time":90000, "content":"Motion detected"}
                    ]),
                    _ => panic!("Unexpected page"),
                };
                serde_json::to_vec(&json!({"code":200,"totalItems":4,"items":rows}))?
            }
            _ => panic!("Unexpected request"),
        };
        Ok(http::Response::new(data).into())
    });
    let (q, _) = Qvr::login("demo.invalid", "viewer", "demo", false, 1).unwrap();
    let window = json!({"begin":100000, "end":190000});
    let result = q.motion_window(&window, &AtomicBool::new(false)).unwrap();
    assert_eq!(
        result["entries"],
        json!([{"id":"camera","start":120000,"end":125000,"motion":true,"event":true}])
    );
    assert!(q.motion_window(&window, &AtomicBool::new(true)).is_err());
}
