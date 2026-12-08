#!/usr/bin/env python3
"""给服务器的公网 IP 申请 Let's Encrypt 证书（IP 证书只有 6 天有效的短期证书），只用 Python 标准库和 openssl 命令。

用 http-01 验证：申请时临时在 80 端口回应 Let's Encrypt 的验证请求，所以 80 端口要空着、能从外网访问。
证书还剩 3 天以上就什么都不做，适合放进每天跑一次的定时任务。

用法：acme_ip.py --ip 1.2.3.4 --dir /etc/convoy-relay --agree [--staging] [--force]
  --agree    同意 Let's Encrypt 的订户协议（https://letsencrypt.org/repository/），不加就不申请
  --staging  用 Let's Encrypt 的测试环境（证书不受信任，用来演练）
"""
import argparse
import base64
import hashlib
import http.server
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

PROD = "https://acme-v02.api.letsencrypt.org/directory"
STAGING = "https://acme-staging-v02.api.letsencrypt.org/directory"


def log(*a):
    print(time.strftime("%m-%d %H:%M:%S"), *a, flush=True)


def b64(b):
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def openssl(*args, inp=None):
    return subprocess.run(["openssl", *args], input=inp, capture_output=True, check=True).stdout


class Acme:
    def __init__(self, directory, account_key):
        self.key = account_key
        self.dir = json.load(urllib.request.urlopen(directory, timeout=30))
        text = openssl("rsa", "-in", account_key, "-noout", "-text").decode()
        m = re.search(r"modulus:\s*\n\s*([0-9a-f:\s]+?)\s*\npublicExponent:\s*([0-9]+)", text, re.I)
        n = bytes.fromhex(re.sub(r"[\s:]", "", m.group(1)))
        if n[0] == 0:
            n = n[1:]
        e = int(m.group(2))
        self.jwk = {"e": b64(e.to_bytes((e.bit_length() + 7) // 8, "big")), "kty": "RSA", "n": b64(n)}
        self.thumb = b64(hashlib.sha256(json.dumps(self.jwk, sort_keys=True, separators=(",", ":")).encode()).digest())
        self.kid = None
        self.nonce = None

    def _new_nonce(self):
        req = urllib.request.Request(self.dir["newNonce"], method="HEAD")
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.headers["Replay-Nonce"]

    def post(self, url, payload, accept=None, tries=3):
        """payload 为 None 是 POST-as-GET"""
        for _ in range(tries):
            nonce = self.nonce or self._new_nonce()
            self.nonce = None
            prot = {"alg": "RS256", "nonce": nonce, "url": url}
            if self.kid:
                prot["kid"] = self.kid
            else:
                prot["jwk"] = self.jwk
            p64 = b64(json.dumps(prot).encode())
            b = "" if payload is None else b64(json.dumps(payload).encode())
            sig = openssl("dgst", "-sha256", "-sign", self.key, inp=f"{p64}.{b}".encode())
            body = json.dumps({"protected": p64, "payload": b, "signature": b64(sig)}).encode()
            req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/jose+json", "User-Agent": "convoy-acme-ip"})
            if accept:
                req.add_header("Accept", accept)
            try:
                with urllib.request.urlopen(req, timeout=60) as r:
                    self.nonce = r.headers.get("Replay-Nonce")
                    data = r.read()
                    return r.status, r.headers, data
            except urllib.error.HTTPError as e:
                self.nonce = e.headers.get("Replay-Nonce")
                data = e.read()
                if b"badNonce" in data:
                    continue
                raise SystemExit(f"ACME 出错 {e.code} {url}: {data.decode(errors='replace')}")
        raise SystemExit("ACME 一直报 badNonce")

    def poll(self, url, done=("valid",), bad=("invalid",), timeout=120):
        t0 = time.time()
        while True:
            _, _, d = self.post(url, None)
            o = json.loads(d)
            if o["status"] in done:
                return o
            if o["status"] in bad:
                raise SystemExit("验证没通过：" + json.dumps(o, ensure_ascii=False))
            if time.time() - t0 > timeout:
                raise SystemExit("等太久了：" + json.dumps(o, ensure_ascii=False))
            time.sleep(2)


def serve_challenges(tokens):
    """在 80 端口回应 /.well-known/acme-challenge/<token>"""
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            t = self.path.rsplit("/", 1)[-1]
            if self.path.startswith("/.well-known/acme-challenge/") and t in tokens:
                body = tokens[t].encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                log("answered challenge from", self.client_address[0])
            else:
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

        def log_message(self, *a):
            pass

    srv = http.server.ThreadingHTTPServer(("0.0.0.0", 80), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


class TempPort80:
    """开着 ufw 防火墙、又没放行 80 端口时：验证期间临时放行，用完删掉"""

    def __enter__(self):
        self.added = False
        try:
            st = subprocess.run(["ufw", "status"], capture_output=True, text=True).stdout
        except FileNotFoundError:
            return self
        if "Status: active" in st and not re.search(r"^80/tcp\s+ALLOW", st, re.M):
            subprocess.run(["ufw", "allow", "80/tcp", "comment", "Convoy relay certificate check (temporary)"], capture_output=True, check=True)
            self.added = True
            log("opened port 80 for the check")
        return self

    def __exit__(self, *exc):
        if self.added:
            subprocess.run(["ufw", "delete", "allow", "80/tcp"], capture_output=True)
            log("closed port 80 again")


def days_left(cert):
    try:
        end = openssl("x509", "-in", cert, "-noout", "-enddate").decode().strip().split("=", 1)[1]
        return (time.mktime(time.strptime(end, "%b %d %H:%M:%S %Y %Z")) - time.time()) / 86400
    except Exception:
        return -1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ip", required=True)
    ap.add_argument("--dir", default="/etc/convoy-relay")
    ap.add_argument("--agree", action="store_true")
    ap.add_argument("--staging", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--min-days", type=float, default=3)
    a = ap.parse_args()
    cert, key = os.path.join(a.dir, "cert.pem"), os.path.join(a.dir, "key.pem")
    left = days_left(cert)
    if not a.force and left > a.min_days:
        log(f"证书还有 {left:.1f} 天，不用续")
        return
    if not a.agree:
        sys.exit("要加 --agree 表示同意 Let's Encrypt 订户协议才能申请")
    acct = os.path.join(a.dir, "acme-account.key" + (".staging" if a.staging else ""))
    if not os.path.exists(acct):
        openssl("genrsa", "-out", acct, "2048")
        os.chmod(acct, 0o600)
    acme = Acme(STAGING if a.staging else PROD, acct)
    _, h, _ = acme.post(acme.dir["newAccount"], {"termsOfServiceAgreed": True})
    acme.kid = h["Location"]
    log("account", acme.kid)
    # IP 证书只能用短期证书（shortlived，约 6 天）
    order_req = {"identifiers": [{"type": "ip", "value": a.ip}], "profile": "shortlived"}
    _, h, d = acme.post(acme.dir["newOrder"], order_req)
    order_url, order = h["Location"], json.loads(d)
    tokens, srv = {}, None
    with TempPort80():
        validate(acme, order, a.ip, tokens)
    finish(acme, order, order_url, a, cert, key)


def validate(acme, order, ip, tokens):
    srv = None
    try:
        for az_url in order["authorizations"]:
            _, _, d = acme.post(az_url, None)
            az = json.loads(d)
            if az["status"] == "valid":
                continue
            ch = next(c for c in az["challenges"] if c["type"] == "http-01")
            tokens[ch["token"]] = ch["token"] + "." + acme.thumb
            if srv is None:
                srv = serve_challenges(tokens)
            acme.post(ch["url"], {})
            acme.poll(az_url)
            log("authorization valid", ip)
    finally:
        if srv:
            srv.shutdown()
            srv.server_close()


def finish(acme, order, order_url, a, cert, key):
    # 新私钥 + CSR（主题留空，IP 只放在 subjectAltName 里）
    with tempfile.TemporaryDirectory() as td:
        nk = os.path.join(td, "key.pem")
        openssl("ecparam", "-genkey", "-name", "prime256v1", "-noout", "-out", nk)
        csr = openssl("req", "-new", "-key", nk, "-subj", "/", "-addext", f"subjectAltName=IP:{a.ip}", "-outform", "DER")
        acme.post(order["finalize"], {"csr": b64(csr)})
        order = acme.poll(order_url, bad=("invalid",))
        _, _, pem = acme.post(order["certificate"], None, accept="application/pem-certificate-chain")
        # 先换私钥再换证书，两个都用改名的方式一次写好；中继按修改时间重新加载，没对上会继续用旧的
        os.makedirs(a.dir, exist_ok=True)
        tk, tc = key + ".new", cert + ".new"
        with open(tk, "wb") as f:
            f.write(open(nk, "rb").read())
        os.chmod(tk, 0o600)
        with open(tc, "wb") as f:
            f.write(pem)
        os.replace(tk, key)
        os.replace(tc, cert)
    log(f"证书已更新，有效期 {days_left(cert):.1f} 天")


if __name__ == "__main__":
    main()
