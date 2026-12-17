"""Launch a disposable profile and require two page loads plus a rendered JavaScript callback."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import signal
import subprocess
import sys
import tempfile
import time


class Page(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        if self.path == "/":
            self.wfile.write(b'<a id="next" href="/next">Next</a><script>document.querySelector("a").click()</script>')
        elif self.path == "/next":
            self.wfile.write(b'<body>WebKit<script>requestAnimationFrame(()=>fetch("/rendered"))</script>')
        elif self.path == "/rendered":
            self.server.rendered = True


app = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as profile, ThreadingHTTPServer(("127.0.0.1", 0), Page) as server:
    server.timeout = 0.5
    server.rendered = False
    flag = "--user-data-dir=" + profile
    subprocess.run(["open", "-n", str(app), "--args", flag, "--settings-in-profile",
                    "--use-mock-keychain", "--skip-onboarding", f"http://127.0.0.1:{server.server_port}/"], check=True)
    try:
        deadline = time.monotonic() + 20
        while not server.rendered and time.monotonic() < deadline:
            server.handle_request()
        if not server.rendered:
            sys.exit("No render callback from the second page")
    finally:
        lock = Path(profile) / "Dew.lock"
        if lock.exists() and lock.read_text().strip().isdigit():
            pid = int(lock.read_text())
            command = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout
            if pid > 1 and flag in command and str(app) in command:
                os.kill(pid, signal.SIGTERM)
                for _ in range(50):
                    try:
                        os.kill(pid, 0)
                    except ProcessLookupError:
                        break
                    time.sleep(0.1)
