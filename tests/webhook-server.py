#!/usr/bin/env python3
"""Record webhook requests in order for the container smoke test."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import threading

requests = []
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        try:
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        except (KeyError, ValueError, json.JSONDecodeError):
            self.send_error(400)
            return
        with lock:
            requests.append({"path": self.path, "body": body})
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        with lock:
            body = json.dumps(requests).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
