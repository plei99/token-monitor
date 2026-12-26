"""Run the compiled Blood loop and Swift adapters with no real providers or Hub.

Usage: python3 kelvin/daemon/tests/e2e.py tmp/testWorker  (compiled with -D KELVIN_TEST)
"""
import http.server
import json
import pathlib
import sqlite3
import subprocess
import sys
import tempfile
import threading


PERIODS = ("today", "month", "allTime")
SECRET = "only-for-the-loopback-fixture"
LOCAL = "fixture-macbook-pro"


class HubFixture(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj, code=200):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.server.events.append("read")
        assert self.path == "/api/devices?sessions=0"
        assert self.headers["Authorization"] == f"Bearer {SECRET}"
        if self.server.offline:
            return self.reply({}, 503)
        self.reply({"devices": self.server.rows})

    def do_POST(self):
        self.server.events.append("upload")
        assert self.path == "/api/ingest"
        assert self.headers["Authorization"] == f"Bearer {SECRET}"
        assert self.headers["x-token-monitor-response"] == "minimal"
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        assert SECRET.encode() not in raw
        record = json.loads(raw)
        assert record["deviceId"] == LOCAL and record["trackedClients"] == ["claude"]
        assert "limits" not in record and "history" not in record
        if self.server.reject:
            return self.reply({}, 503)
        record["periods"] = {name: record.pop(name) for name in PERIODS}
        self.server.rows = [self.server.rows[0], record]
        self.reply({"ok": True, "deviceId": LOCAL})


def scanner_report(day, month, total):
    windows = {}
    for name, count in zip(PERIODS, (day, month, total)):
        entry = {"client": "claude", "model": "sonnet", "input": count - 5,
                 "output": 2, "cacheRead": 2, "cacheWrite": 1, "reasoning": 0,
                 "cost": 0.25}
        windows[name] = {"groupBy": "client,model", "entries": [entry]}
    return {"schemaVersion": 1, "windows": windows}


def exercise(worker, home, server):
    original = home / "Token Monitor"
    original.mkdir()
    snapshot = home / "Token Monitor Native" / "snapshot.json"
    settings = {"hubMode": "client", "clients": "claude", "limitsEnabled": False,
                "deviceId": LOCAL, "hubUrl": f"http://127.0.0.1:{server.server_port}"}
    (original / "settings.json").write_text(json.dumps(settings))
    (original / "credentials.json").write_text(json.dumps({"credentials": {"hub": {"clientSecret": SECRET}}}))
    scanner = home / "scanner"
    scanner.write_text("""#!/opt/homebrew/bin/bash
set -eu
printf '%s\\n' "$@" > "$HOME/invoked"
/bin/cat "$HOME/report.json"
""")
    scanner.chmod(0o700)
    log = home / "invoked"
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(home),
           "KELVIN_TEST_HOME": str(home), "KELVIN_TEST_SCANNER": str(scanner),
           "PATH": "/usr/bin:/bin"}
    bench = {"totalTokens": 11, "costUsd": 0.5, "clients": {"kimi": 11}}
    server.rows = [{"deviceId": "tikz-bench-judging", "periods": {p: bench for p in PERIODS}}]
    server.offline = server.reject = False

    def run(report, status, events, *args):
        server.events = []
        log.unlink(missing_ok=True)
        (home / "report.json").write_text(json.dumps(report))
        result = subprocess.run([worker, "--once", *args], cwd=home, env=env,
                                capture_output=True, timeout=20, check=True)
        assert SECRET.encode() not in result.stdout + result.stderr
        assert server.events == events, (status, server.events)
        raw = snapshot.read_text()
        assert SECRET not in raw and "Authorization" not in raw
        assert snapshot.stat().st_mode & 0o077 == 0
        saved = json.loads(raw)
        assert saved["status"] == status, (status, saved["status"])
        assert saved["accounts"] == [] and len(saved["periods"]) == 3
        return saved

    good = scanner_report(12, 30, 90)
    synced = run(good, "Synced", ["read", "upload", "read"])
    args = log.read_text().splitlines()
    assert args[args.index("--client") + 1] == "claude"
    assert "--offline" in args
    assert [p["tokens"] for p in synced["periods"]] == [23, 41, 101]
    assert all(p["cost"] == 0.75 for p in synced["periods"])
    assert {d["name"] for d in synced["periods"][0]["devices"]} == {"MacBook Pro", "tikz-bench judging"}
    assert server.rows[-1]["periods"]["allTime"]["clients"] == {"claude": 90}
    print("Verified authenticated upload, reread, aggregate totals, private snapshot")

    viewer = run(good, "Synced", ["read"], "--viewer")
    assert not log.exists() and viewer["periods"] == synced["periods"]
    print("Verified read-only viewer without another app holding the lease")

    for bad in [scanner_report(12, 30, 89), scanner_report(11, 31, 91), {"schemaVersion": 1}]:
        held = run(bad, "Scan incomplete", ["read"])
        assert held["periods"] == synced["periods"]
    server.offline = True
    held = run(good, "Offline", ["read"])
    assert held["periods"] == synced["periods"]
    server.offline = False
    server.reject = True
    held = run(scanner_report(13, 31, 91), "Offline", ["read", "upload"])
    assert held["periods"] == synced["periods"]
    server.reject = False
    print("Verified regression guards, malformed report, disconnected Hub and failed upload")

    db = sqlite3.connect(original / "collector-lock.sqlite")
    try:
        db.execute("BEGIN IMMEDIATE")
        held = run(good, "Synced", ["read"])
        assert not log.exists() and held["periods"] == synced["periods"]
        settings["hubMode"] = "local"
        (original / "settings.json").write_text(json.dumps(settings))
        held = run(good, "Collector busy", [])
        assert not log.exists() and held["periods"] == synced["periods"]
    finally:
        db.close()
    local = run(good, "Local", [])
    assert log.exists()
    assert [p["tokens"] for p in local["periods"]] == [12, 30, 90]
    print("Verified single-writer lease, read-only fallback, local collection and recovery")


if __name__ == "__main__":
    worker = pathlib.Path(sys.argv[1]).resolve(strict=True)
    # A release binary ignores the fixture roots and could use real credentials.
    binary = worker.read_bytes()
    if not all(key in binary for key in (b"KELVIN_TEST_HOME", b"KELVIN_TEST_SCANNER")):
        sys.exit("Refusing to run a production binary. Compile with -D KELVIN_TEST.")
    with tempfile.TemporaryDirectory() as root, http.server.HTTPServer(("127.0.0.1", 0), HubFixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            exercise(worker, pathlib.Path(root), server)
        finally:
            server.shutdown()
