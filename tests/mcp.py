"""Offline desktop MCP integration test. Build with cargo build --features smoke first."""
import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

app = "target/debug/qvrplay"
with tempfile.TemporaryDirectory() as runtime:
    env = dict(os.environ, XDG_RUNTIME_DIR=runtime, QT_QPA_PLATFORM="offscreen",
               QVRPLAY_SOFTWARE="1", QT_QUICK_BACKEND="software", QVRPLAY_TEST_MCP=runtime, QT_FORCE_STDERR_LOGGING="1")
    client = subprocess.Popen([app, "--mcp"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    viewer = None

    def rpc(method, params=None, notify=False):
        msg = dict(jsonrpc="2.0", method=method, params=params or {})
        if not notify:
            msg["id"] = 42
        print(json.dumps(msg), file=client.stdin, flush=True)
        if not notify:
            response = json.loads(client.stdout.readline())
            assert response["id"] == 42
            return response

    def call(name, **args):
        return rpc("tools/call", dict(name=name, arguments=args))["result"]

    def data(name, **args):
        result = call(name, **args)
        assert not result.get("isError"), result
        return json.loads(result["content"][0]["text"])

    def failure(name, code, **args):
        result = call(name, **args)
        detail = json.loads(result["content"][0]["text"])
        assert result["isError"] and detail["code"] == code, result
        assert result["structuredContent"] == detail
        return detail

    def wait_for_access(control):
        for _ in range(150):
            result = call("list_cameras")
            if not result.get("isError"):
                obj = json.loads(result["content"][0]["text"])
                if obj["viewer_control"] == control:
                    return obj
            time.sleep(.1)
        raise AssertionError(result)

    try:
        version = "2025-06-18"
        assert rpc("initialize", dict(protocolVersion=version))["result"]["protocolVersion"] == version
        rpc("notifications/initialized", notify=True)
        assert rpc("ping")["result"] == {}
        tools = {t["name"]: t for t in rpc("tools/list")["result"]["tools"]}
        assert "get_status" in tools and "session_id" in tools["show_camera"]["inputSchema"]["properties"]
        offline = data("get_status")
        assert offline["connected"] is False and offline["signed_in"] is None
        assert offline["adapter_version"] and offline["code"] == "VIEWER_UNAVAILABLE"
        failure("list_cameras", "VIEWER_UNAVAILABLE")
        viewer = subprocess.Popen([app, "--demo"], env=env)
        info = wait_for_access(False)
        assert [c["alias"] for c in info["cameras"]] == ["cam1", "cam2", "cam3", "cam4"]
        partial = failure("snapshot", "UNKNOWN_CAMERA", camera="emo1")
        assert partial["suggested_alias"] == "cam2" and "cam2" in partial["error"]
        at = info["now"] - 60000
        status = data("get_status")
        assert status["viewer_pid"] == viewer.pid and status["connected"] and status["signed_in"]
        assert status["adapter_version"] == status["viewer_version"] and status["camera_count"] == 4
        assert info["session_id"] == status["session_id"] and not status["viewer_control"]
        unknown = failure("snapshot", "UNKNOWN_CAMERA", camera="unknown")
        assert unknown["camera"] == "unknown" and unknown["available_ids"] == [c["id"] for c in info["cameras"]]
        failure("show_camera", "CONTROL_DISABLED", camera="demo1")
        assert call("add_bookmark", camera="demo1", at=at)["isError"]
        assert rpc("tools/call", dict(name="snapshot", arguments=dict(camera="demo1", path="/tmp/file")))["error"]["code"] == -32602
        assert rpc("tools/call", dict(name="watch_camera", arguments=dict(camera="demo1", count=300)))["error"]["code"] == -32602
        current = wait_for_access(True)
        assert data("get_status")["session_generation"] != status["session_generation"]
        failure("show_camera", "SESSION_CHANGED", camera="demo1", session_id=info["session_id"])
        assert "entries" in data("list_events", session_id=current["session_id"])
        assert "entries" in data("list_events", camera="Workshop")
        assert "states" in data("camera_health")
        assert data("recordings", camera="cam2", start=at, end=at+3000)["id"] == "demo1"
        for name, args, expected in [("snapshot", {}, 1), ("watch_camera", dict(at=at, count=2), 2),
                                     ("watch_camera", dict(count=2, interval_ms=1000), 2)]:
            result = call(name, camera="cam2", **args)
            assert not result.get("isError"), result
            images = [base64.b64decode(item["data"], validate=True)
                      for item in result["content"] if item["type"] == "image"]
            assert len(images) == expected
            assert all(img.startswith(b"\xff\xd8") and img.endswith(b"\xff\xd9") for img in images)
        assert data("add_bookmark", camera="Workshop", at=at)["saved"]
        assert data("list_bookmarks", camera="cam2") == [dict(id="demo1", stamp=at)]
        for invalid in [dict(paused=1), dict(wait_for_frame="yes"), dict(zoom=9), dict(center_x=-0.1), dict(center_y="0"), dict(at=at, keep_time=True)]:
            assert rpc("tools/call", dict(name="show_camera", arguments=dict(camera="demo1", **invalid)))["error"]["code"] == -32602
        live = data("show_camera", session_id=current["session_id"], camera="demo2", paused=True, wait_for_frame=True)
        assert live["paused"] and live["requested_time"] is None and live["actual_frame_time"] > at, live
        # The demo viewer simulates a user taking over before the new decoder opens.
        interrupted = call("show_camera", camera="demo3", at=at, paused=True, wait_for_frame=True)
        assert interrupted["structuredContent"]["code"] == "VIEW_CHANGED"
        assert interrupted["isError"] and "changed" in interrupted["content"][0]["text"], interrupted
        assert data("show_camera", camera="demo0", at=at-5000)["queued"]
        drawings = [dict(type="box", x1=.1, y1=.2, x2=.45, y2=.65),
                    dict(type="arrow", color="red", x1=.8, y1=.75, x2=.48, y2=.45)]
        held = data("show_camera", camera="cam2", at=at, fullscreen=True, snapshot_window=True,
                    annotations=drawings, wait_for_frame=True, zoom=2)
        assert held["annotation_count"] == 2 and held["snapshot_window"], held
        assert held["displayed"] and held["paused"] and held["fullscreen"] and held["zoom"] == 2, held
        assert held["requested_time"] == at and 0 <= at - held["actual_frame_time"] < 100, held
        time.sleep(.35)
        same = data("show_camera", camera="Workshop", keep_time=True, wait_for_frame=True, zoom=3)
        assert same["actual_frame_time"] == held["actual_frame_time"] and same["paused"], same
        assert same["annotation_count"] == 2 and same["snapshot_window"], same
        assert list(Path(runtime).glob("QVR-2-*.png")), "Missing annotated snapshot"
        resumed = data("show_camera", camera="demo1", keep_time=True, paused=False, wait_for_frame=True)
        assert resumed["annotation_count"] == 0 and not resumed["snapshot_window"], resumed
        assert resumed["displayed"] and not resumed["paused"] and resumed["actual_frame_time"] > held["actual_frame_time"], resumed
        assert data("show_camera", camera="demo1", at=at, fullscreen=True, paused=True)["queued"]
        assert data("show_camera", camera="demo1", keep_time=True, zoom=3.5, center_x=0.7, center_y=0.4)["queued"]
        assert viewer.wait(timeout=10) == 0
        assert call("list_cameras")["isError"]
        print("Desktop MCP demo passed")
    finally:
        client.stdin.close()
        if viewer and viewer.poll() is None:
            viewer.terminate()
            viewer.wait()
        client.wait(timeout=5)
