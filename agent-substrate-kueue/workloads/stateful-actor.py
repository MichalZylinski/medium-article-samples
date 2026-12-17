"""Minimal stateful HTTP actor server used to verify Agent Substrate drain & restore behavior."""

import http.server
import json
import os
import signal
import socket
import time
import uuid

STATE = {
    "session_id": uuid.uuid4().hex[:8],
    "turns": 0,
    "sigterm_received": False,
    "sigterm_at": None,
    "boot_host": socket.gethostname(),
}


def on_sigterm(signum, frame):
    STATE["sigterm_received"] = True
    STATE["sigterm_at"] = time.time()
    print(
        f"SIGTERM caught; holding state turns={STATE['turns']} "
        f"session={STATE['session_id']} for SuspendActor",
        flush=True,
    )


signal.signal(signal.SIGTERM, on_sigterm)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        if self.path == "/readyz":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")
            return
        payload = json.dumps(
            {**STATE, "current_host": socket.gethostname(), "pid": os.getpid()}
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(payload + b"\n")

    def do_POST(self):
        STATE["turns"] += 1
        with open("/tmp/turns.txt", "w") as f:
            f.write(str(STATE["turns"]))
        payload = json.dumps(
            {**STATE, "current_host": socket.gethostname(), "pid": os.getpid()}
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(payload + b"\n")


if __name__ == "__main__":
    print("listening on :80", flush=True)
    http.server.ThreadingHTTPServer(("0.0.0.0", 80), Handler).serve_forever()
