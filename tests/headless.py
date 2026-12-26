"""Loopback-only MCP login and reconnect checks using disposable credentials."""
import base64
import http.server
import json
import os
from pathlib import Path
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
        url = urlparse(self.path)
        q = parse_qs(url.query)
        if q["sid"][0] != f"sid{self.server.logins}":
            return self.send({}, 401)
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
                stamp = q["session"][0]
                return self.send(f"\n0\n\n{stamp}\n{76+len(packet)}\n".encode() + header + packet)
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
        server.label, server.logins = label, 0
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
        jpg = tool("snapshot", session="Home", camera="cam2", at=int(time.time()*1000)-5000)[1]
        assert base64.b64decode(jpg["data"]).startswith(b"\xff\xd8")
        client.stdin.close()
        assert client.wait(timeout=5) == 0
    for server in servers:
        server.shutdown()
        server.server_close()
    print("Headless sessions, tty, argv masking, multi-recorder routing, reconnect and replay passed")
