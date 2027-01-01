#!/usr/bin/env python3
"""Self-check for scripts/zurafa-live-send (python3 scripts/test-zurafa-live-send.py): a fake relay on 127.0.0.1, a scratch
HOME, the shared fixtures (apps/ios/HermesLiveFixtures.json). No network, nothing real sent."""
import http.server
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "zurafa-live-send")
FIXTURES = os.path.join(HERE, "..", "apps", "ios", "HermesLiveFixtures.json")

received = []
answer = {"code": 200, "body": b""}


class Relay(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        received.append(json.loads(self.rfile.read(int(self.headers["content-length"]))))
        self.send_response(answer["code"])
        self.end_headers()
        self.wfile.write(answer["body"])

    def log_message(self, *a):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Relay)
threading.Thread(target=server.serve_forever, daemon=True).start()
relay = f"http://127.0.0.1:{server.server_port}/api/push/"
home = tempfile.mkdtemp()
env = {**os.environ, "HOME": home}


def run(*args, stdin=""):
    r = subprocess.run([sys.executable, SCRIPT, *args], input=stdin, capture_output=True, text=True, env=env, timeout=30)
    return r.returncode, r.stdout + r.stderr


def iso(hours):
    return (datetime.now(timezone.utc) + timedelta(hours=hours)).isoformat()


notify = json.dumps({"id": "losgehen", "task": "Termine", "kind": "reminder", "title": "Jetzt losgehen"})
live = json.dumps({"id": "zahnarzt", "task": "Termine", "type": "reminder", "title": "Zahnarzt", "at": iso(1), "end_at": iso(2),
                   "alert": {"title": "Gleich losgehen"}})

# No connection yet: says how to copy it, sends nothing.
code, out = run("notify", notify)
assert code == 1 and "Verbindung neu kopieren" in out and not received, out

# connect: only a Hermes-Verbindung, stored 0600.
assert run("connect", stdin="nope")[0] == 1
assert run("connect", stdin=json.dumps({"relay": "http://evil.example/", "alert": "hermes:a"}))[0] == 1, "https only"
conn = {"relay": relay, "alert": "hermes:ALERT", "start": "hermes:START"}
code, out = run("connect", stdin=json.dumps(conn) + "\n")
path = os.path.join(home, ".config", "zurafa", "hermes-connection")
assert code == 0 and oct(os.stat(path).st_mode & 0o777) == "0o600", out
assert "hermes:ALERT" not in out, "the handle is never printed"

# A readable file is refused.
os.chmod(path, 0o644)
code, out = run("notify", notify)
assert code == 1 and "0600" in out, out
os.chmod(path, 0o600)

# notify and live: the right handle each, the alert apart from the block.
assert run("notify", notify)[0] == 0
assert received[-1] == {"kind": "hermes-notify", "handle": "hermes:ALERT", "block": json.loads(notify)}
assert run("live", stdin=live)[0] == 0
assert received[-1]["kind"] == "hermes-live" and received[-1]["handle"] == "hermes:START"
assert received[-1]["alert"] == {"title": "Gleich losgehen"} and "alert" not in received[-1]["block"]

# Refused blocks never reach the relay.
n = len(received)
for args in (["notify", '{"id":"x","task":"T","kind":"urgent","title":"t"}'], ["notify", "not json"],
             ["live", json.dumps({"id": "x", "task": "T", "type": "flight"})],
             ["live", json.dumps({"id": "x", "task": "T", "type": "reminder", "title": "t", "at": iso(-3), "end_at": iso(-2)})],
             ["live", json.dumps({"id": "x", "type": "reminder", "title": "t", "at": iso(1)})]):
    code, out = run(*args)
    assert code == 4, (args, out)
assert len(received) == n

# 400 and 410 from the relay: "Verbindung neu kopieren", exit 2.
for status in (400, 410):
    answer.update(code=status, body=b'{"error":"invalid handle"}')
    code, out = run("notify", notify)
    assert code == 2 and "Verbindung neu kopieren" in out, out
answer.update(code=429, body=b"")
assert run("notify", notify)[0] == 3
answer.update(code=200, body=b"")

# The brake: 10 an hour, counted locally (5 sent above), then 5 more pass and the 11th stops before the relay.
for _ in range(5):
    assert run("notify", notify)[0] == 0
n = len(received)
code, out = run("notify", notify)
assert code == 3 and "Limit" in out and len(received) == n, out

# Shared fixtures, read with the relay's rules (a run started 2026-12-31T07:00Z; B's live blocks name their task).
spec = importlib.util.spec_from_loader("zls", importlib.machinery.SourceFileLoader("zls", SCRIPT))
zls = importlib.util.module_from_spec(spec)
spec.loader.exec_module(zls)
fx = json.load(open(FIXTURES, encoding="utf-8"))
now = datetime(2026, 12, 31, 7, tzinfo=timezone.utc).timestamp()


def refused(check, b):
    try:
        if len(json.dumps(b, ensure_ascii=False, separators=(",", ":")).encode()) > zls.MOST:
            raise zls.Refused("size")
        check(b)
        return False
    except zls.Refused:
        return True


for b in fx["valid"]:
    assert not refused(lambda x: zls.check_live(x, now), {**b, "task": "T"}), b
for b in fx["invalid"] + fx["none"]:
    assert refused(lambda x: zls.check_live(x, now), {**b, "task": "T"}), b
for b in fx["notify"]["valid"]:
    assert not refused(zls.check_notify, b), b
for b in fx["notify"]["invalid"]:
    assert refused(zls.check_notify, b), b
assert zls.date("17:54") is None and zls.date("2026-12-31T17:40") is None
assert zls.date("2026-12-31T17:40+01:00") == datetime(2026, 12, 31, 16, 40, tzinfo=timezone.utc).timestamp()

# The task against Hermes' jobs file (read only), named as the app's approvals are: a warning, and sent all the same.
jobs_dir = tempfile.mkdtemp()
os.makedirs(os.path.join(jobs_dir, "cron"))
with open(os.path.join(jobs_dir, "cron", "jobs.json"), "w", encoding="utf-8") as f:
    json.dump({"jobs": [{"id": "j1", "name": "Termine"}, {"id": "j2", "name": "Briefing 7 Uhr"}]}, f)
zls.JOBS = os.path.join(jobs_dir, "cron", "jobs.json")
assert zls.name("Briefing 7 Uhr") == "Briefing Uhr" and zls.name("Termine 2026-12-31 07:00") == "Termine"
assert zls.task_warning("Termine") is None and zls.task_warning("Briefing 7 Uhr") is None, "named like the app: no false warning"
assert "Termine" in (zls.task_warning("Zahnarzt") or ""), "a task no job has"
zls.JOBS = os.path.join(jobs_dir, "missing.json")
assert zls.task_warning("Zahnarzt") is None, "no jobs file: no check"
home2 = tempfile.mkdtemp()
env = {**os.environ, "HOME": home2, "HERMES_HOME": jobs_dir}
assert run("connect", stdin=json.dumps(conn))[0] == 0
n = len(received)
code, out = run("live", json.dumps({**json.loads(live), "task": "Zahnarzt"}))
assert code == 0 and "Warnung" in out and len(received) == n + 1, out
assert "hermes:START" not in out and "hermes:ALERT" not in out, "no handle in the warning"
code, out = run("live", live)
assert code == 0 and "Warnung" not in out, out

server.shutdown()
print(f"zurafa-live-send checked: {len(received)} requests to the fake relay")
