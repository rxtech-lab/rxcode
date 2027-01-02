"""Run from Runtime on Linux with port 3000 free after building both executables:

swift build -c debug
(cd service && go build -o ../.build/debug/rxcode-service .)

The real worker runs without a Mac client. Synthetic Flowcy and model responses
allow killing it at each journal boundary without real accounts or messages.
"""

import json
import os
import platform
import subprocess
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

WORKER = Path(".build/debug/rxcode").resolve()


def exercise(interruption):
    agent, event, key = (str(uuid.uuid4()) for _ in range(3))
    calls = []
    claims = set()
    errors = []

    class Endpoint(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def respond(self, data, status=200):
            body = json.dumps(data).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def authenticate(self):
            assert self.headers["X-WhatsApp-Host"] == key
            assert self.headers["X-WhatsApp-Agent"] == agent

        def do_GET(self):
            self.authenticate()
            assert self.path == "/api/v1/whatsapp/events"
            calls.append("events")
            refs = [] if claims else [{"id": event, "version": 7}]
            self.respond({"events": refs})

        def do_PUT(self):
            self.authenticate()
            assert self.path == "/api/v1/whatsapp/tools"
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert payload == {"tools": []}
            self.respond({"ok": True})

        def do_POST(self):
            self.authenticate()
            path, operation = self.path.rsplit("/", 1)
            assert path == "/api/v1/whatsapp/events/" + event
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            claims.add(payload["claim"])
            assert len(claims) == 1 and payload["version"] == 7
            calls.append(operation)
            if interruption == "handoff" and operation == "claim":
                return self.respond({}, 503 if calls.count("claim") == 1 else 403)
            if operation == interruption and calls.count(operation) == 1:
                return self.respond({}, 503)
            if operation == "claim":
                self.respond({
                    "event": {"text": "Fixture", "key": {"remoteJid": "123@s.whatsapp.net"}},
                    "settings": {"autoReply": True},
                    "chat": {"group": True, "prompt": "Answer the fixture", "tools": []},
                })
            elif operation == "progress":
                assert payload["state"] == "processing"
                self.respond({"state": "processing"})
            elif operation == "answer":
                assert payload["text"] == "Fixture answer"
                self.respond({"state": "accepted"})
            elif operation == "ack":
                self.respond({"state": "completed"})
            else:
                raise AssertionError(operation)

    class Server(HTTPServer):
        def handle_error(self, *args):
            errors.append("Unexpected request")
            super().handle_error(*args)

    with Server(("127.0.0.1", 3000), Endpoint) as server, tempfile.TemporaryDirectory() as temp:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(temp)
        config = root / "config.json"
        profile = {"id": agent, "name": "Test", "provider": "claude", "instructions": ""}
        config.write_text(json.dumps({
            "devices": {}, "isolated": False, "agents": [agent, profile],
            "setups": [], "folders": [], "replay": [],
        }))
        registration = root / "whatsapp.json"
        registration.write_text(json.dumps({"agent": agent, "key": key}))
        registration.chmod(0o600)
        provider = root / "claude"
        provider.write_text("""#!/bin/sh
case " $* " in *" --tools= "*) ;; *) exit 1 ;; esac
read -r prompt
echo run >> launches
echo '{"type":"system","subtype":"init","session_id":"test"}'
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Fixture answer"}]}}'
echo '{"type":"result","is_error":false,"session_id":"test"}'
""")
        provider.chmod(0o700)

        def run_until(condition):
            env = {"PATH": temp + ":" + os.environ["PATH"], "HOME": temp}
            with subprocess.Popen([WORKER, "worker", root], stdin=subprocess.PIPE, env=env) as proc:
                try:
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline and proc.poll() is None and not errors:
                        if condition():
                            return
                        time.sleep(0.05)
                    raise AssertionError((proc.poll(), calls, errors))
                finally:
                    proc.kill()

        def completed():
            runs = [json.loads(p.read_text()) for p in (root / "tasks").glob("*.json")]
            return len(runs) == 1 and runs[0]["phase"] == "completed"

        def settled():
            return json.loads(config.read_text()).get("whatsApp") is None

        if interruption == "handoff":
            run_until(lambda: calls.count("claim") == 1)
            run_until(lambda: calls.count("claim") == 2 and settled())
            assert not list((root / "tasks").glob("*.json")) and "answer" not in calls
        else:
            if interruption == "progress":
                run_until(lambda: "progress" in calls)
            run_until(completed)
            if interruption == "answer":
                run_until(lambda: "answer" in calls)
            run_until(lambda: "answer" in calls and settled())
            run_until(lambda: calls.count("events") == 2)
            assert completed() and len(claims) == 1
            assert (root / "agents" / agent.upper() / "launches").read_text().splitlines() == ["run"]
            assert calls.count("answer") == (2 if interruption == "answer" else 1), calls
            assert "ack" not in calls
        server.shutdown()
        assert not errors
        print("PASS", interruption, calls)


if __name__ == "__main__":
    assert platform.system() == "Linux" and WORKER.exists()
    for failure in ("progress", "answer", "handoff"):
        exercise(failure)
