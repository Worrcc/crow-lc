"""Initialize the private PC identity and display the code to paste into Crow."""
import hashlib
import os
import secrets
import socket
import ssl
import subprocess
from server import ROOT

os.umask(0o077)
ROOT.mkdir(parents=True, exist_ok=True)
if not (ROOT / "cert.pem").exists():
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
                    "-subj", "/CN=Crow PC", "-addext", "subjectAltName=IP:127.0.0.1",
                    "-addext", "basicConstraints=critical,CA:FALSE", "-keyout", str(ROOT / "key.pem"),
                    "-out", str(ROOT / "cert.pem")], check=True, stderr=subprocess.DEVNULL)
if not (ROOT / "token").exists():
    (ROOT / "token").write_text(secrets.token_urlsafe(32))
pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert((ROOT / "cert.pem").read_text())).hexdigest()
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.connect(("192.0.2.1", 9))
    address = sock.getsockname()[0]
print(f"https://{address}:48319#{pin}#{(ROOT / 'token').read_text().strip()}")
