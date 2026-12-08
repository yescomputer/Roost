#!/usr/bin/env python3
"""Serve a short-lived, deliberately untrusted HTTPS page on loopback only.

No trust store or ATS settings are changed. Use a new ignored output directory;
ready.json supplies the port and counts.json records aggregate observations only.
Create output/stop to finish, or wait for the bounded lifetime. The generated
private key and certificate are removed on exit. Do not use real account data.
"""

import argparse
import http.server
import json
import os
from pathlib import Path
import ssl
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--seconds", type=int, default=1800)
    args = parser.parse_args()
    if not 1 <= args.seconds <= 7200:
        parser.error("--seconds must be between 1 and 7200")
    os.umask(0o077)
    args.output.mkdir(mode=0o700, parents=True, exist_ok=False)
    key, cert = [args.output / name for name in ("key.pem", "cert.pem")]
    counts = {"handshakeAttempts": 0, "handshakeFailures": 0,
              "handshakeSuccesses": 0, "httpRequests": 0, "finished": False}

    def record():
        temporary = args.output / "counts.tmp"
        temporary.write_text(json.dumps(counts, indent=2) + "\n")
        temporary.replace(args.output / "counts.json")

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            counts["httpRequests"] += 1
            record()
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"SYNTHETIC: this untrusted page must not load.")

        def log_message(self, *_):
            pass

    try:
        subprocess.run([
            "/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-days", "1", "-subj", "/CN=Roost Local TLS Validation",
            "-keyout", str(key), "-out", str(cert),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)

        class Server(http.server.HTTPServer):
            def get_request(self):
                connection, address = super().get_request()
                connection.settimeout(5)
                counts["handshakeAttempts"] += 1
                try:
                    wrapped = context.wrap_socket(connection, server_side=True)
                except OSError:
                    counts["handshakeFailures"] += 1
                    connection.close()
                    record()
                    raise
                counts["handshakeSuccesses"] += 1
                record()
                return wrapped, address

            def handle_error(self, *_):
                pass

        with Server(("127.0.0.1", 0), Handler) as server:
            server.timeout = 0.5
            ready = {"port": server.server_port, "pid": os.getpid(), "host": "127.0.0.1"}
            (args.output / "ready.json").write_text(json.dumps(ready) + "\n")
            record()
            print(json.dumps(ready), flush=True)
            deadline = time.monotonic() + args.seconds
            while time.monotonic() < deadline and not (args.output / "stop").exists():
                server.handle_request()
    finally:
        for path in (key, cert):
            path.unlink(missing_ok=True)
        counts.update(finished=True, certificateFilesRemoved=not key.exists() and not cert.exists())
        record()


if __name__ == "__main__":
    main()
