"""Loopback-only MCP login and reconnect checks using disposable credentials."""
import base64
import http.server
import json
import os
from pathlib import Path
import select
import socket
import ssl
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse

import pexpect

app = os.path.abspath(os.getenv("QVRPLAY_MCP_BIN", "target/debug/qvrplay-mcp"))
password = "test-" + os.urandom(16).hex()
packet = Path("assets/demo.h264").read_bytes()
packet = packet[:packet.index(b"\0\0\0\1\x09", 5)]


class FakeQvr(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, body, status=200):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path != "/cgi-bin/authLogin.cgi":
            return self.send({}, 404)
        form = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        if base64.b64decode(form["pwd"][0]) != password.encode():
            return self.send(b"<authPassed>0</authPassed>")
        self.server.logins += 1
        self.send(f"<authPassed>1</authPassed><authSid>sid{self.server.logins}</authSid>".encode())

    def do_GET(self):
        self.server.reads += 1
        url = urlparse(self.path)
        q = parse_qs(url.query)
        if q["sid"][0] != f"sid{self.server.logins}":
            return self.send({}, 401)
        if url.path.endswith("/camera/snapshot/cam1") and hasattr(self.server, "jpeg"):
            return self.send(self.server.jpeg)
        if url.path.endswith("/camera/list"):
            return self.send({"datas": [{"guid": "cam1", "name": self.server.label}]})
        if url.path.endswith("/logs/logs"):
            return self.send({"code": 200, "items": []})
        if url.path.endswith("/qplay.cgi"):
            cmd = q["cmd"][0]
            if cmd == "open":
                return self.send(b"0\n" + q["start_time"][0].encode())
            if cmd == "get":
                header = bytearray(76)
                header[4] = 11
                header[8] = 2
                header[12:16] = b"q264"
                header[68:] = len(packet).to_bytes(8, "little")
                start = int(q["session"][0])
                return self.send(b"\n0\n" + b"".join(
                    f"\n{start+dt}\n{76+len(packet)}\n".encode() + header + packet
                    for dt in [-100, 0, 100, 200, 300, 400]))
            return self.send(b"0\n")
        return self.send({}, 403)


def run(*args, failure=False, env=None):
    p = subprocess.run([app, *args], env=env or environment, capture_output=True, input=b"", timeout=8)
    assert (p.returncode != 0) == failure, (p.returncode, p.stderr)
    assert password.encode() not in p.stderr and not p.stdout
    return p.stderr


def rpc(method, **params):
    print(json.dumps(dict(id=1, jsonrpc="2.0", method=method, params=params)), file=client.stdin, flush=True)
    return json.loads(client.stdout.readline())


def tool(name, **args):
    result = rpc("tools/call", name=name, arguments=args)["result"]
    assert not result.get("isError"), result
    return result["content"]


def data(name, **args):
    return json.loads(tool(name, **args)[0]["text"])


with tempfile.TemporaryDirectory() as work:
    root = Path(work)
    state = root/"state"
    key = root/"key"
    key.write_bytes(os.urandom(32))
    key.chmod(0o600)
    secret = root/"pass"
    secret.write_text(password + "\n")
    secret.chmod(0o600)
    environment = dict(os.environ, XDG_STATE_HOME=str(state), QVRPLAY_KEY_FILE=str(key))
    subprocess.run(["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "1",
                    "-subj", "/CN=localhost", "-keyout", "server.key", "-out", "server.pem"],
                   cwd=root, check=True, stderr=subprocess.DEVNULL)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(root/"server.pem", root/"server.key")
    servers = []
    for label in ["Home", "Office"]:
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeQvr)
        server.socket = ctx.wrap_socket(server.socket, server_side=True)
        server.label, server.logins, server.reads = label, 0, 0
        threading.Thread(target=server.serve_forever, daemon=True).start()
        servers.append(server)
    home, office = [f"127.0.0.1:{s.server_port}/viewer" for s in servers]
    assert b"No recorder" in run(failure=True)
    assert b"Unknown session" in run(home, failure=True)
    run("--force-login", home, "--password", password, failure=True)  # TLS
    run("--force-login", home, "--password", "wrong", "--insecure", failure=True)
    run("--force-login", home, "--insecure", "--password="+password, "--temporary")
    assert not state.exists()
    run("--force-login", home, "--name", "Home", "--insecure", "--password-file", str(secret),
        "--remember-password", "--save-only")
    run("--force-login", office, "--name", "Office", "--insecure", "--password", password, "--save-only")
    assert b"Password required" in run("Office", failure=True)
    assert b"unlock" in run(home, env={**environment, "QVRPLAY_KEY_FILE": str(root/"missing")}, failure=True)
    for path in state.rglob("*"):
        if path.is_file():
            assert password.encode() not in path.read_bytes()
    terminal = pexpect.spawn(app, [], env=environment, timeout=6)
    terminal.expect("Select session number:")
    terminal.sendline("1")
    terminal.expect("Password for Office:")
    terminal.sendline(password)
    terminal.sendline(json.dumps(dict(id=1, jsonrpc="2.0", method="initialize")))
    terminal.expect("serverInfo")
    assert password.encode() not in terminal.before
    terminal.sendeof()
    terminal.expect(pexpect.EOF)
    with subprocess.Popen([app, "--qvr", home, "--qvr", "Office", "--password", password],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=environment, text=True) as client:
        assert "result" in rpc("initialize")
        assert password.encode() not in Path(f"/proc/{client.pid}/cmdline").read_bytes()
        guides = {"reading-car-plates":"get_plate_reading_guide",
                  "image-manipulation":"get_image_manipulation_guide"}
        for skill, guide_tool in guides.items():
            assert tool(guide_tool)[0]["text"] == Path("skills", skill, "SKILL.md").read_text()
        assert "get_image_manipulation_guide" in tool("get_plate_reading_guide")[0]["text"]
        assert data("list_sessions")["sessions"] == ["Home","Office"]
        assert "error" in rpc("tools/call", name="list_cameras", arguments={})
        for label in ("Home", "Office"):
            camera = data("list_cameras", session=label)["cameras"][0]
            assert camera["name"] == label and camera["alias"] == "cam2" and camera["id"] == "cam1"
            assert "entries" in data("list_events", session=label, camera=label)
        result = rpc("tools/call", name="snapshot", arguments=dict(camera="am1", session="Home"))["result"]
        assert result["isError"] and result["structuredContent"]["suggested_alias"] == "cam2"
        servers[0].logins += 1  # expire just Home
        previous = [s.logins for s in servers]
        assert data("list_events", session="Home", camera="cam2")["entries"] == []
        assert [s.logins for s in servers] == [previous[0]+1,previous[1]]
        result = tool("snapshot", session="Home", camera="cam2", at=int(time.time()*1000)-5000)
        metadata, jpg = json.loads(result[0]["text"]), result[1]
        assert metadata["source_width"] == 480 and metadata["source_height"] == 270
        before = [s.reads for s in servers]
        box = dict(padding=0, camera="cam2", frame_id=metadata["frame_id"], x=31, y=27, width=199, height=101)
        assert rpc("tools/call", name="snapshot_crop", arguments=dict(session="Office", **box))["result"]["isError"]
        crop = tool("snapshot_crop", session="Home", **box)[1]
        assert crop["mimeType"] == "image/png"
        png = base64.b64decode(crop["data"], validate=True)
        assert int.from_bytes(png[16:20], "big") == 199 and int.from_bytes(png[20:24], "big") == 101
        corners = [dict(x=x, y=y) for x,y in [(0,0),(199,0),(199,101),(0,101)]]
        flat = tool("snapshot_crop", session="Home", **box, enhancement=dict(perspective=corners))
        assert flat[1] == flat[2] == crop
        assert before == [s.reads for s in servers]
        best = tool("snapshot_crop", session="Home", **box, selection="sharpest", time_window_ms=400)
        winner = json.loads(best[0]["text"])
        assert winner["frames_analyzed"] == 4 and winner["offset_ms"] == 0, winner
        assert winner["actual_frame_time"] == metadata["requested_ms"]
        assert winner["sharpness_score"] > 0 and best[1] == crop
        box["frame_id"] = winner["frame_id"]
        stacked = tool("snapshot_crop", session="Home", **box, selection="sharpest", time_window_ms=400,
                       enhancement=dict(stack_frames=5, grayscale=True, auto_contrast=True, upscale=4))
        info = json.loads(stacked[0]["text"])["enhancement"]
        assert info["frames_used"] == 4 and len(set(info["source_times_ms"])) == 4, info
        assert stacked[1] == crop and len(stacked) == 3
        assert (info["width"], info["height"]) == (796, 404)
        before = [s.reads for s in servers]
        servers[0].jpeg = base64.b64decode(jpg["data"])
        assert servers[0].jpeg.startswith(b"\xff\xd8")
        live = tool("snapshot_crop", session="Home", camera="cam2", x=1, y=1, width=200, height=200)
        assert json.loads(live[0]["text"])["live"] and live[1]["mimeType"] == "image/png"
        assert servers[0].reads == before[0] + 1
        client.stdin.close()
        assert client.wait(timeout=5) == 0
    runtime = root / "runtime"
    runtime.mkdir(mode=0o700)
    env = dict(environment, XDG_RUNTIME_DIR=str(runtime))
    path = runtime / "qvrplay-mcp"
    lock = runtime / "qvrplay-mcp.lock"
    runtime.chmod(0o755)
    assert b"0700" in run("--listen", home, failure=True, env=env)
    runtime.chmod(0o700)

    def start_listener(*selectors):
        proc = subprocess.Popen([app, "--listen", *selectors], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        if select.select([proc.stderr], [], [], 8)[0]:
            line = proc.stderr.readline()
            assert b"Read-only MCP listening" in line, line
            assert path.is_socket() and int(lock.read_text().splitlines()[0]) == proc.pid
            return proc
        proc.kill()
        raise RuntimeError("socket startup timed out")

    daemon = start_listener(home, "Office", "--password-file", str(secret))
    try:
        logins = [s.logins for s in servers]
        assert path.stat().st_mode & 0o777 == 0o600
        assert b"already in use" in run("--listen", home, failure=True, env=env)
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(4)
            sock.connect(str(path))
            sock.sendall(b'{"name":"get_status","arguments":{}}\n')
            assert json.loads(sock.makefile().readline())["structuredContent"]["viewer_pid"] == daemon.pid
        adapters = [app]
        desktop = Path("target/debug/qvrplay")
        if desktop.exists():
            adapters.append(str(desktop))
        for adapter in adapters:
            with subprocess.Popen([adapter, "--mcp"], env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, text=True) as client:
                assert rpc("initialize")["result"]["serverInfo"]["name"] == "qvrplay-mcp"
                names = {t["name"] for t in rpc("tools/list")["result"]["tools"]}
                assert "list_sessions" in names and "show_camera" not in names
                resources = {r["name"]:r["uri"] for r in rpc("resources/list")["result"]["resources"]}
                for skill, guide_tool in guides.items():
                    guide = Path("skills", skill, "SKILL.md").read_text()
                    assert guide_tool in names and tool(guide_tool)[0]["text"] == guide
                    assert rpc("resources/read", uri=resources[skill])["result"]["contents"][0]["text"] == guide
                    prompt = rpc("prompts/get", name=skill)["result"]["messages"][0]
                    assert prompt["content"]["text"].startswith(guide)
                assert data("list_sessions")["sessions"] == ["Home","Office"]
                status = data("get_status")
                assert status["viewer_pid"] == daemon.pid and not status["viewer_control"]
                first = data("list_cameras", session="Home")
                assert first["cameras"][0]["name"] == "Home"
                args = dict(session="Office", session_id=first["session_id"], camera="cam2")
                stale = rpc("tools/call", name="snapshot", arguments=args)["result"]
                assert stale["structuredContent"]["code"] == "SESSION_CHANGED"
                args["session"] = "Home"
                assert tool("snapshot", **args)[1]["type"] == "image"
                client.stdin.close()
                assert client.wait(timeout=5) == 0
        assert [s.logins for s in servers] == logins
        daemon.kill()
        daemon.wait(timeout=5)
        daemon = start_listener(home)
        with subprocess.Popen([app, "--mcp"], env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as client:
            assert "result" in rpc("initialize")
            assert data("list_cameras")["session_id"] != first["session_id"]
            status = data("get_status")
            assert status["camera_count"] == 1
            servers[0].logins += 1
            guarded = dict(camera="cam2", session_id=status["session_id"])
            reply = rpc("tools/call", name="list_events", arguments=guarded)["result"]
            assert reply["structuredContent"]["code"] == "SESSION_CHANGED"
            assert data("list_cameras")["session_id"] != status["session_id"]
            client.stdin.close()
            assert client.wait(timeout=5) == 0
    finally:
        daemon.terminate()
        daemon.wait(timeout=5)
    assert not path.exists() and not lock.exists()
    print("Headless socket, adapter discovery, persistent sessions and crash recovery passed")
    for server in servers:
        server.shutdown()
        server.server_close()
    print("Headless sessions, tty, argv masking, multi-recorder routing, reconnect and replay passed")
