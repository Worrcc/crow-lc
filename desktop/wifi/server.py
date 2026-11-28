"""Crow's PC snapshot store. Run setup.py once before starting the service."""
import datetime
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import shutil
import ssl
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

ROOT = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "crow/wifi"
OBJECTS = ROOT / "objects"
LOCK = threading.Lock()


def tag(stat):
    return f'"{stat.st_ino:x}-{stat.st_mtime_ns:x}-{stat.st_size:x}"'


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def handle_object(self):
        url = urlsplit(self.path)
        if url.path != "/objects":
            return self.send_error(404)
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(), self.server.auth):
            return self.send_error(403)
        args = parse_qs(url.query)
        key = args.get("key", [""])[0]
        if self.command == "GET" and not key:
            prefix = args.get("prefix", [""])[0]
            delimiter = args.get("delimiter", [""])[0]
            rows, groups = [], set()
            with LOCK:
                for p in OBJECTS.rglob("*"):
                    name = p.relative_to(OBJECTS).as_posix()
                    if not name.startswith(prefix) or not p.is_file():
                        continue
                    rest = name[len(prefix):]
                    if delimiter and delimiter in rest:
                        groups.add(prefix + rest.split(delimiter, 1)[0] + delimiter)
                    else:
                        st = p.stat()
                        date = datetime.datetime.fromtimestamp(st.st_mtime, datetime.timezone.utc)
                        rows.append(dict(key=name, size=st.st_size, last_modified=date.strftime("%Y-%m-%dT%H:%M:%SZ")))
            body = json.dumps([rows, sorted(groups)]).encode()
            self.reply(200, len(body))
            return self.wfile.write(body)
        if not key.startswith("crow/v1/") or not all(re.fullmatch(r"[A-Za-z0-9._-]+", part) and part not in (".", "..") for part in key.split("/")):
            return self.send_error(400)
        path = OBJECTS / key
        if self.command == "GET":
            try:
                f = path.open("rb")
            except FileNotFoundError:
                return self.send_error(404)
            with f:
                st = os.fstat(f.fileno())
                self.reply(200, st.st_size, tag(st))
                shutil.copyfileobj(f, self.wfile)
        elif self.command == "DELETE":
            with LOCK:
                path.unlink(missing_ok=True)
            self.reply(204)
        else:
            length = self.headers.get("Content-Length", "")
            if not length.isdecimal():
                return self.send_error(411)
            with tempfile.NamedTemporaryFile(dir=ROOT, delete=False) as f:
                tmp = Path(f.name)
                try:
                    remaining = int(length)
                    while remaining:
                        chunk = self.rfile.read(min(1024 * 1024, remaining))
                        if not chunk:
                            return self.send_error(400)
                        f.write(chunk)
                        remaining -= len(chunk)
                    f.flush()
                    os.fsync(f.fileno())
                    with LOCK:
                        current = tag(path.stat()) if path.exists() else None
                        if (self.headers.get("If-None-Match") == "*" and current is not None or
                            "If-Match" in self.headers and self.headers["If-Match"] != current):
                            return self.send_error(412)
                        path.parent.mkdir(parents=True, exist_ok=True)
                        tmp.replace(path)
                        self.reply(200, etag=tag(path.stat()))
                finally:
                    tmp.unlink(missing_ok=True)

    def reply(self, status, length=0, etag=None):
        self.send_response(status)
        self.send_header("Content-Length", str(length))
        if etag:
            self.send_header("ETag", etag)
        self.end_headers()

    do_GET = do_PUT = do_DELETE = handle_object


if __name__ == "__main__":
    os.umask(0o077)
    OBJECTS.mkdir(exist_ok=True)
    server = ThreadingHTTPServer(("", 48319), Handler)
    server.auth = ("Bearer " + (ROOT / "token").read_text().strip()).encode()
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(ROOT / "cert.pem", ROOT / "key.pem")
    server.socket = tls.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    server.serve_forever()
