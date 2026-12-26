"""Run with python3 kelvin/daemon/tests/test-hub.py [--live-read]."""
import gzip
import http.server
import json
import pathlib
import subprocess
import sys
import tempfile
import threading


class Mock(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.paths.append(self.path)
        assert self.headers["Authorization"] == "Bearer fixture"
        assert self.path.endswith("/api/devices?sessions=0")
        scenario = self.path.split("/")[1]
        self.send_response({"redirect": 302, "unauthorized": 401}.get(scenario, 200))
        if scenario == "redirect":
            self.send_header("Location", "/test/api/devices?sessions=0")
        if scenario == "large":
            body = gzip.compress(b" " * (17 * 1024 * 1024))
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.end_headers()
        self.wfile.write({"bad": b"invalid", "missing": b'{"devices":[{}]}'}.get(
            scenario, b'{"devices":[{"deviceId":"test"}]}'))

    def do_POST(self):
        self.server.paths.append(self.path)
        assert self.path == "/test/api/ingest"
        assert self.headers["Authorization"] == "Bearer fixture"
        assert self.headers["x-token-monitor-response"] == "minimal"
        assert self.headers["Content-Type"] == "application/json"
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert body["deviceId"] in {"test", "wrong"}
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"ok":true,"deviceId":"test"}')


tests = pathlib.Path(__file__).parent
with tempfile.TemporaryDirectory() as temp, http.server.HTTPServer(("127.0.0.1", 0), Mock) as server:
    exe = pathlib.Path(temp) / "HubTests"
    subprocess.run(["swiftc", "-swift-version", "5", "-warnings-as-errors",
                    tests.parent / "Hub.swift", tests / "HubTests.swift", "-o", exe], check=True)
    server.paths = []
    threading.Thread(target=server.serve_forever, daemon=True).start()
    subprocess.run([exe, str(server.server_port)], check=True, timeout=40)
    server.shutdown()
    assert len(server.paths) == 8, "Unexpected retry or followed redirect"
    if "--live-read" in sys.argv:
        subprocess.run([exe, "--live-read"], check=True, timeout=30)
