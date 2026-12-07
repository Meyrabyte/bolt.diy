#!/usr/bin/env python3
"""
Laptop Wi-Fi rescue server - run this on your PC.

  python server.py                 start the server (default port 8000)
  python server.py --port 8080     use another port
  python server.py send "netsh wlan show interfaces"
                                   queue a command for the laptop agent
                                   (works from a second terminal, or for Claude
                                   if this folder is shared with it)

What it does
  * Serves a page at http://<this-PC-IP>:<port>/ with the laptop scripts.
  * The scripts it serves have this PC's address and a secret token baked in,
    so the laptop knows where to send its report.
  * Receives the laptop's diagnostic report and saves it in ./reports/<laptop>/
  * Optional "agent" mode: the laptop polls this server for commands that you
    type here, runs them, and sends the output back. Nothing runs on the laptop
    unless its agent window is open, and every command is shown on its screen.

Only the Python standard library is used (Python 3.8+).
"""
import argparse
import datetime as dt
import http.server
import io
import json
import os
import re
import secrets
import socket
import sys
import threading
import time
import zipfile
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "reports")
OUTBOX = os.path.join(DATA, "outbox")
TOKEN_FILE = os.path.join(DATA, ".token")
MAX_UPLOAD = 50 * 1024 * 1024  # 50 MB

LAPTOP_FILES = ["diag.ps1", "run-diag.cmd", "run-agent.cmd"]
HOST_RE = re.compile(r"^[A-Za-z0-9.\-:\[\]]{1,100}$")
print_lock = threading.Lock()
last_seen = {}


def log(msg):
    with print_lock:
        print(f"[{dt.datetime.now():%H:%M:%S}] {msg}", flush=True)


def safe_name(s, default="unknown"):
    s = re.sub(r"[^A-Za-z0-9._-]", "_", s or "")[:60].strip("._")
    return s or default


def get_token():
    os.makedirs(DATA, exist_ok=True)
    if os.path.exists(TOKEN_FILE):
        with open(TOKEN_FILE) as f:
            tok = f.read().strip()
            if tok:
                return tok
    tok = secrets.token_urlsafe(16)
    with open(TOKEN_FILE, "w") as f:
        f.write(tok)
    return tok


def lan_ips():
    ips = set()
    try:  # the address used for the default route (no packet is sent)
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))
        ips.add(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ips.add(info[4][0])
    except OSError:
        pass
    return sorted(ip for ip in ips if not ip.startswith("127."))


# ---------------------------------------------------------------- command queue
def queue_command(command):
    os.makedirs(OUTBOX, exist_ok=True)
    cid = f"{time.time_ns()}"
    path = os.path.join(OUTBOX, cid + ".json")
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump({"id": cid, "command": command}, f)
    os.replace(path + ".tmp", path)
    return cid


queue_lock = threading.Lock()


def next_command():
    with queue_lock:
        if not os.path.isdir(OUTBOX):
            return None
        pending = sorted(n for n in os.listdir(OUTBOX) if n.endswith(".json"))
        if not pending:
            return None
        path = os.path.join(OUTBOX, pending[0])
        with open(path, encoding="utf-8") as f:
            task = json.load(f)
        os.replace(path, path[:-5] + ".sent")
        return task


# ---------------------------------------------------------------- HTTP handler
class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "WifiRescue/1.0"
    token = ""

    def log_message(self, fmt, *args):  # keep the console readable
        pass

    # -- helpers
    def base_url(self):
        host = self.headers.get("Host", "")
        if not HOST_RE.match(host):
            host = f"{lan_ips()[0] if lan_ips() else '127.0.0.1'}:{self.server.server_port}"
        return f"http://{host}"

    def send(self, code, body=b"", ctype="text/plain; charset=utf-8", extra=None):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def params(self):
        q = parse_qs(urlparse(self.path).query)
        return {k: v[0] for k, v in q.items()}

    def authorised(self, p):
        if secrets.compare_digest(p.get("token", ""), self.token):
            return True
        self.send(403, "bad token - download the scripts again from this server\n")
        log(f"Rejected request from {self.client_address[0]} (bad token)")
        return False

    def laptop_file(self, name):
        with open(os.path.join(HERE, name), "rb") as f:
            text = f.read().decode("utf-8")
        text = text.replace("__SERVER_URL__", self.base_url()).replace("__TOKEN__", self.token)
        if name.endswith(".cmd"):
            text = text.replace("\r\n", "\n").replace("\n", "\r\n")
        return text.encode("utf-8")

    def read_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_UPLOAD:
            self.send(413, "too large\n")
            return None
        return self.rfile.read(length)

    # -- routes
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        route = urlparse(self.path).path
        if route == "/":
            return self.send(200, self.index_page(), "text/html; charset=utf-8")
        if route == "/ping":
            log(f"Ping from {self.client_address[0]} - the laptop can reach this PC")
            return self.send(200, "ok - the laptop can reach the PC server\n")
        if route.lstrip("/") in LAPTOP_FILES:
            name = route.lstrip("/")
            log(f"{self.client_address[0]} downloaded {name}")
            return self.send(200, self.laptop_file(name), "application/octet-stream",
                             {"Content-Disposition": f'attachment; filename="{name}"'})
        if route == "/kit.zip":
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
                for name in LAPTOP_FILES:
                    z.writestr(f"wifi-rescue/{name}", self.laptop_file(name))
            log(f"{self.client_address[0]} downloaded kit.zip")
            return self.send(200, buf.getvalue(), "application/zip",
                             {"Content-Disposition": 'attachment; filename="wifi-rescue.zip"'})
        if route == "/task":
            p = self.params()
            if not self.authorised(p):
                return
            host = safe_name(p.get("host"))
            if host not in last_seen:
                log(f"Agent on {host} ({self.client_address[0]}) connected - type commands at the prompt")
            last_seen[host] = time.time()
            task = next_command()
            if not task:
                return self.send(204)
            log(f"-> {host}: {task['command']}")
            return self.send(200, json.dumps(task), "application/json")
        return self.send(404, "not found\n")

    def do_POST(self):
        route = urlparse(self.path).path
        p = self.params()
        if route not in ("/upload", "/result"):
            return self.send(404, "not found\n")
        if not self.authorised(p):
            return
        body = self.read_body()
        if body is None:
            return
        host = safe_name(p.get("host"))
        folder = os.path.join(DATA, host)
        stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        if route == "/upload":
            name = safe_name(p.get("name"), "upload.bin")
            os.makedirs(folder, exist_ok=True)
            path = os.path.join(folder, f"{stamp}-{name}")
            with open(path, "wb") as f:
                f.write(body)
            log(f"Received {name} from {host} ({len(body):,} bytes) -> {path}")
            if name.endswith(".txt"):
                m = re.search(r"== QUICK SUMMARY[ \t]*\r?\n=+\r?\n(.*?)(?:\r?\n={10,}|\Z)",
                              body.decode("utf-8-sig", "replace"), re.S)
                if m:
                    with print_lock:
                        print("\n== QUICK SUMMARY ==\n" + m.group(1).rstrip() + "\n", flush=True)
            return self.send(200, "saved\n")
        # /result
        cid = safe_name(p.get("id"), "result")
        os.makedirs(os.path.join(folder, "results"), exist_ok=True)
        path = os.path.join(folder, "results", f"{cid}.txt")
        with open(path, "wb") as f:
            f.write(body)
        with print_lock:
            print(f"\n----- output from {host} (saved to {path}) -----", flush=True)
            print(body.decode("utf-8", "replace").rstrip(), flush=True)
            print("-----", flush=True)
        return self.send(200, "saved\n")

    def index_page(self):
        base = self.base_url()
        oneliner = (f"powershell -NoProfile -ExecutionPolicy Bypass -Command \"iwr {base}/diag.ps1 "
                    f"-UseBasicParsing -OutFile $env:TEMP\\diag.ps1; & $env:TEMP\\diag.ps1\"")
        agent = oneliner[:-1] + " -Agent\""
        return f"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Wi-Fi rescue</title>
<style>body{{font:16px/1.5 system-ui,sans-serif;max-width:52rem;margin:2rem auto;padding:0 1rem;color:#222}}
code,pre{{background:#f3f3f3;padding:.15rem .35rem;border-radius:4px}}pre{{padding:.8rem;white-space:pre-wrap;word-break:break-all}}
a.btn{{display:inline-block;background:#0b5;color:#fff;padding:.6rem 1rem;border-radius:6px;text-decoration:none;margin:.2rem 0}}</style>
</head><body><h1>Wi-Fi rescue kit</h1>
<p>If you can read this page on the laptop, the laptop can reach the PC.</p>
<h2>Option 1 - download and double-click</h2>
<p><a class="btn" href="/kit.zip">Download wifi-rescue.zip</a></p>
<ol><li>Right-click the zip, choose <b>Extract All</b>.</li>
<li>Double-click <code>run-diag.cmd</code> and click <b>Yes</b> to the admin prompt.
If Windows says "Windows protected your PC", click <b>More info</b>, then <b>Run anyway</b>.</li>
<li>The report is sent to the PC automatically, and a copy is saved on the laptop's Desktop.</li>
<li>To let the PC send commands to the laptop, double-click <code>run-agent.cmd</code> instead.</li></ol>
<h2>Option 2 - one command</h2>
<p>Right-click Start, open <b>Terminal (Admin)</b>, and paste:</p>
<pre>{oneliner}</pre>
<p>Remote-command (agent) mode:</p><pre>{agent}</pre>
</body></html>"""


def serve(port):
    token = get_token()
    Handler.token = token
    httpd = http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler)
    ips = lan_ips()
    print("=" * 70)
    print(" Laptop Wi-Fi rescue server is running")
    print("=" * 70)
    if ips:
        print(" On the laptop, open one of these in a browser:")
        for ip in ips:
            print(f"     http://{ip}:{port}/")
    else:
        print(f" Could not detect this PC's IP. Run 'ipconfig' and use http://<IPv4>:{port}/")
    print(f"\n Reports are saved in: {DATA}")
    print(" If Windows Firewall asks, tick 'Private networks' and click Allow.")
    print(" Type a command and press Enter to run it on the laptop (agent mode).")
    print(" Prefix nothing - commands run in PowerShell on the laptop. Ctrl+C quits.")
    print("=" * 70, flush=True)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    try:
        if sys.stdin and sys.stdin.isatty():
            while True:
                cmd = input().strip()
                if cmd:
                    if not last_seen:
                        log("No agent has connected yet; the command will wait in the queue.")
                    queue_command(cmd)
                    log(f"Queued: {cmd}")
        else:
            while True:
                time.sleep(3600)
    except (KeyboardInterrupt, EOFError):
        print("\nStopping.")
        httpd.shutdown()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=8000)
    ap.add_argument("action", nargs="?", default="serve", choices=["serve", "send"])
    ap.add_argument("command", nargs="*", help="command to queue (with 'send')")
    a = ap.parse_args()
    if a.action == "send":
        if not a.command:
            ap.error("give the command to send, in quotes")
        cmd = " ".join(a.command)
        cid = queue_command(cmd)
        print(f"Queued {cid}: {cmd}\nOutput will appear in {os.path.join(DATA, '<laptop>', 'results', cid + '.txt')}")
        return
    serve(a.port)


if __name__ == "__main__":
    main()
