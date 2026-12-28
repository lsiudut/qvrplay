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
        assert "snapshot_crop" in tools and "frame_id" in tools["snapshot_crop"]["inputSchema"]["properties"]
        resources = {r["name"]:r["uri"] for r in rpc("resources/list")["result"]["resources"]}
        prompts = {p["name"] for p in rpc("prompts/list")["result"]["prompts"]}
        for skill, guide_tool in [("reading-car-plates","get_plate_reading_guide"),
                                  ("image-manipulation","get_image_manipulation_guide")]:
            assert guide_tool in tools and skill in prompts
            guide = Path("skills", skill, "SKILL.md").read_text()
            assert call(guide_tool)["content"][0]["text"] == guide
            assert resources[skill] == f"qvrplay://skills/{skill}/SKILL.md"
            assert rpc("resources/read", {"uri":resources[skill]})["result"]["contents"][0]["text"] == guide
            message = rpc("prompts/get", {"name":skill})["result"]["messages"][0]
            assert message["role"] == "user" and message["content"]["text"].startswith(guide)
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
        # A crop may reuse the last live snapshot without fetching another frame.
        overview = data("snapshot", camera="cam2")
        assert (overview["source_width"], overview["source_height"]) == (480, 270)
        box = dict(padding=0, x=11, y=13, width=201, height=119, frame_id=overview["frame_id"])
        for bad in [dict(at=at), dict(padding=-1), dict(padding=1.1), dict(count=2),
                    dict(selection="sharpest", time_window_ms=5001), dict(selection="sharpest", width=2),
                    dict(enhancement={"perspective":[{"x":0,"y":0}]*3}),
                    dict(enhancement={"rotation_degrees":361}), dict(enhancement={"aspect_ratio":3}),
                    dict(enhancement={"slope":0.2,"rotation_degrees":-10}),
                    dict(enhancement={"upscale":7}), dict(enhancement={"slope":1.1}),
                    dict(enhancement={"stack_frames":5}), dict(enhancement={"invalid":True}),
                    dict(enhancement="yes"), dict(enhancement={"auto_contrast":"yes"}),
                    dict(selection="sharpest", count=2, enhancement={"stack_frames":2}),
                    dict(selection="sharpest", count=4), dict(selection="bogus"), dict(x=-1), dict(y=0.25), dict(width=0), dict(width=4096, height=2160)]:
            request = dict(name="snapshot_crop", arguments=dict(camera="cam2", **(box | bad)))
            assert rpc("tools/call", request)["error"]["code"] == -32602
        assert call("snapshot_crop", camera="cam3", **box)["isError"]
        assert call("snapshot_crop", camera="cam2", **(box | dict(x=400)))["isError"]
        cropped = call("snapshot_crop", camera="Workshop", **box)
        assert cropped["structuredContent"]["frame_id"] == overview["frame_id"]
        image = cropped["content"][1]
        assert image["mimeType"] == "image/png"
        png = base64.b64decode(image["data"], validate=True)
        assert png[:8] == b"\x89PNG\r\n\x1a\n"
        assert int.from_bytes(png[16:20], "big") == 201 and int.from_bytes(png[20:24], "big") == 119
        assert call("snapshot_crop", camera="cam2", **box)["content"][1] == image
        edge = data("snapshot_crop", camera="cam2", at=at, padding=0, x=479, y=269, width=1, height=1)
        assert edge["width"] == edge["height"] == 1 and not edge["live"]
        assert call("snapshot_crop", camera="cam2", **box)["isError"]
        sharp = call("snapshot_crop", camera="cam2", frame_id=edge["frame_id"],
                     x=10, y=50, width=200, height=100, selection="sharpest", count=3)
        assert not sharp.get("isError"), sharp
        ranked = sharp["structuredContent"]["results"]
        assert len(ranked) == 3 and len(sharp["content"]) == 6
        for i, item in enumerate(ranked):
            assert item["rank"] == i + 1 and item["frames_analyzed"] == 10
            assert (item["x"], item["y"], item["width"], item["height"]) == (0, 30, 250, 140)
            assert item["actual_frame_time"] == at + item["offset_ms"]
            assert -500 <= item["offset_ms"] < 500
            assert all(abs(item["offset_ms"]-other["offset_ms"]) >= 300 and
                       item["sharpness_score"] <= other["sharpness_score"] for other in ranked[:i])
        assert ranked[0]["sharpness_score"] > 0
        assert "frame_id" not in ranked[1]
        again = call("snapshot_crop", camera="cam2", frame_id=ranked[0]["frame_id"],
                     x=10, y=50, width=200, height=100)
        assert again["content"][1] == sharp["content"][1]
        corners = [dict(x=x, y=y) for x,y in [(20,20),(180,20),(200,60),(0,60)]]
        for transform, size in [(dict(rotation_degrees=-90), (140,250)),
                                (dict(perspective=corners, upscale=2), (400,90))]:
            pair = call("snapshot_crop", camera="cam2", frame_id=ranked[0]["frame_id"],
                        x=10, y=50, width=200, height=100, enhancement=transform)
            assert pair["content"][1] == again["content"][1]
            info = pair["structuredContent"]["enhancement"]
            assert (info["width"], info["height"]) == size
            png = base64.b64decode(pair["content"][2]["data"])
            assert (int.from_bytes(png[16:20], "big"), int.from_bytes(png[20:24], "big")) == size
        options = dict(grayscale=True, auto_contrast=True, upscale=4, slope=-0.08)
        pair = call("snapshot_crop", camera="cam2", frame_id=ranked[0]["frame_id"],
                    x=10, y=50, width=200, height=100, enhancement=options)
        assert pair["content"][1] == again["content"][1]
        enlarged = base64.b64decode(pair["content"][2]["data"])
        assert int.from_bytes(enlarged[16:20], "big") == 1000 and int.from_bytes(enlarged[20:24], "big") == 560
        stack = call("snapshot_crop", camera="cam2", at=at, selection="sharpest",
                     x=12, y=50, width=100, height=50, enhancement=dict(**options, stack_frames=7))
        assert not stack.get("isError"), stack
        assert stack["structuredContent"]["enhancement"]["frames_used"] >= 1
        assert len(stack["content"]) == 3
        assert call("snapshot_crop", camera="cam2", frame_id=stack["structuredContent"]["frame_id"],
                    x=12, y=50, width=100, height=50)["content"][1] == stack["content"][1]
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
