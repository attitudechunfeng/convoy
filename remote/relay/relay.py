#!/usr/bin/env python3
"""Convoy 手机远程的中继：只转发密文，不解密。

- 两端各开一条 SSE 长连接收消息（GET /api/events），用 POST /api/send 发消息。
- 每个房间、每个方向一个收件箱，消息带序号；断线重连时按 Last-Event-ID 补发。
- 带 k 的消息（状态快照）只留最新一条，补发时不会把过时的快照全推一遍。
- 只用 Python 标准库；TLS 证书文件变了（续期）自动换上，不用重启。

用法：relay.py --port 8443 --cert cert.pem --key key.pem --web ./web --token <口令>
"""
import argparse
import collections
import hmac
import json
import os
import re
import secrets
import socket
import ssl
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

ROOM_RE = re.compile(r"^[0-9a-f]{32}$")
SLOT_RE = re.compile(r"^[0-9a-f]{32}$")
ROLES = ("mac", "phone")
MAX_BODY = 16 * 1024 * 1024        # 一次 POST 最多 16 MB（手机传图片）
INBOX_BYTES = 24 * 1024 * 1024     # 每个收件箱最多留 24 MB
INBOX_COUNT = 4000                 # 每个收件箱最多留 4000 条
INBOX_AGE = 48 * 3600              # 留 48 小时
MAX_ROOMS = 8
PAIR_TTL = 600
PING_EVERY = 15
STATIC = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/index.html": ("index.html", "text/html; charset=utf-8"),
    "/chat.html": ("chat.html", "text/html; charset=utf-8"),
    "/marked.umd.js": ("marked.umd.js", "text/javascript; charset=utf-8"),
    "/markdown.js": ("markdown.js", "text/javascript; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/sw.js": ("sw.js", "text/javascript; charset=utf-8"),
    "/manifest.webmanifest": ("manifest.webmanifest", "application/manifest+json"),
    "/icon-180.png": ("icon-180.png", "image/png"),
    "/icon-512.png": ("icon-512.png", "image/png"),
}


def log(*a):
    print(time.strftime("%m-%d %H:%M:%S"), *a, flush=True)


class Inbox:
    """一个方向的消息：序号递增，带 k 的只留最新一条"""

    def __init__(self):
        self.epoch = secrets.token_hex(4)   # 中继重启后序号从头来，客户端看到 epoch 变了就全收
        self.seq = 0
        self.items = collections.deque()    # (seq, k, data, ts)
        self.bytes = 0

    def append(self, k, data):
        if k:
            kept = collections.deque()
            for it in self.items:
                if it[1] == k:
                    self.bytes -= len(it[2])
                else:
                    kept.append(it)
            self.items = kept
        self.seq += 1
        self.items.append((self.seq, k, data, time.time()))
        self.bytes += len(data)
        now = time.time()
        while self.items and (self.bytes > INBOX_BYTES or len(self.items) > INBOX_COUNT
                              or now - self.items[0][3] > INBOX_AGE):
            self.bytes -= len(self.items.popleft()[2])

    def since(self, seq):
        return [it for it in self.items if it[0] > seq]


class Room:
    def __init__(self):
        self.cond = threading.Condition()
        self.inbox = {r: Inbox() for r in ROLES}   # inbox["mac"]：发给 Mac 的
        self.online = {r: 0 for r in ROLES}
        self.presence_ver = 0
        self.used = time.time()


rooms = {}
rooms_lock = threading.Lock()
pairs = {}
pairs_lock = threading.Lock()


def get_room(rid):
    with rooms_lock:
        r = rooms.get(rid)
        if r is None:
            if len(rooms) >= MAX_ROOMS:
                # 挤掉最久没人用、两端都不在线的房间
                idle = [(v.used, k) for k, v in rooms.items() if not any(v.online.values())]
                if not idle:
                    return None
                del rooms[min(idle)[1]]
            r = rooms[rid] = Room()
        r.used = time.time()
        return r


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "convoy-relay"
    sys_version = ""

    def log_message(self, fmt, *args):
        pass

    # ---------- 小工具 ----------

    def q(self):
        u = urlparse(self.path)
        return u.path, {k: v[0] for k, v in parse_qs(u.query).items()}

    def send_json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def authed(self, params):
        tok = self.server.token
        return not tok or hmac.compare_digest(params.get("t", ""), tok)

    def read_body(self, limit):
        n = int(self.headers.get("Content-Length") or 0)
        if n > limit:
            self.send_json(413, {"error": "too large"})
            return None
        return self.rfile.read(n) if n else b""

    # ---------- 路由 ----------

    def do_GET(self):
        path, p = self.q()
        if path == "/api/events":
            return self.events(p)
        if path == "/api/ping":
            return self.send_json(200, {"ok": True})
        m = re.match(r"^/api/pair/([0-9a-f]+)$", path)
        if m:
            return self.pair_get(m.group(1))
        if path in STATIC:
            return self.static(*STATIC[path])
        self.send_json(404, {"error": "not found"})

    def do_POST(self):
        path, p = self.q()
        if path == "/api/send":
            return self.post_send(p)
        m = re.match(r"^/api/pair/([0-9a-f]+)$", path)
        if m:
            return self.pair_put(m.group(1), p)
        self.send_json(404, {"error": "not found"})

    def static(self, name, ctype):
        f = os.path.join(self.server.web, name)
        try:
            with open(f, "rb") as fh:
                body = fh.read()
        except OSError:
            return self.send_json(404, {"error": "not found"})
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if name == "sw.js":
            self.send_header("Service-Worker-Allowed", "/")
        self.end_headers()
        self.wfile.write(body)

    # ---------- 配对：Mac 放一份用配对码加密的密钥，手机凭配对码取一次 ----------

    def pair_put(self, slot, p):
        if not SLOT_RE.match(slot) or not self.authed(p):
            return self.send_json(403, {"error": "forbidden"})
        body = self.read_body(16 * 1024)
        if body is None:
            return
        now = time.time()
        with pairs_lock:
            for k in [k for k, v in pairs.items() if v[1] < now]:
                del pairs[k]
            pairs[slot] = (body, now + PAIR_TTL)
        self.send_json(200, {"ok": True})

    def pair_get(self, slot):
        with pairs_lock:
            v = pairs.pop(slot, None)
        if not v or v[1] < time.time():
            return self.send_json(404, {"error": "no such code"})
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(v[0])))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(v[0])

    # ---------- 收发 ----------

    def room_role(self, p):
        rid, role = p.get("room", ""), p.get("role", "")
        if not ROOM_RE.match(rid) or role not in ROLES or not self.authed(p):
            self.send_json(403, {"error": "forbidden"})
            return None, None
        room = get_room(rid)
        if room is None:
            self.send_json(503, {"error": "busy"})
            return None, None
        return room, role

    def post_send(self, p):
        room, role = self.room_role(p)
        if not room:
            return
        body = self.read_body(MAX_BODY)
        if body is None:
            return
        try:
            msgs = json.loads(body)["m"]
            assert isinstance(msgs, list)
        except Exception:
            return self.send_json(400, {"error": "bad body"})
        other = "phone" if role == "mac" else "mac"
        with room.cond:
            box = room.inbox[other]
            for m in msgs:
                c = m.get("c")
                if isinstance(c, str) and c:
                    k = m.get("k")
                    box.append(k if isinstance(k, str) and len(k) <= 64 else None, c.encode())
            room.cond.notify_all()
            seq = box.seq
        self.send_json(200, {"ok": True, "seq": seq})

    def events(self, p):
        room, role = self.room_role(p)
        if not room:
            return
        other = "phone" if role == "mac" else "mac"
        box = room.inbox[role]
        last = self.headers.get("Last-Event-ID") or p.get("since", "")
        since = 0
        if ":" in last:
            ep, _, n = last.partition(":")
            if ep == box.epoch and n.isdigit():
                since = int(n)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()
        self.close_connection = True
        with room.cond:
            room.online[role] += 1
            room.presence_ver += 1
            room.cond.notify_all()
        log("open", role, p["room"][:6], "since", since, "online", dict(room.online))
        sent_ver, sent_pres = -1, None
        try:
            self.wfile.write(b"retry: 1500\n\n")
            self.wfile.flush()
            while True:
                with room.cond:
                    items = box.since(since)
                    if not items and room.presence_ver == sent_ver:
                        room.cond.wait(PING_EVERY)
                        items = box.since(since)
                    pv = room.presence_ver
                    pres = {"peer": room.online[other] > 0}
                out = []
                if pv != sent_ver:
                    sent_ver = pv
                if pres != sent_pres:
                    sent_pres = pres
                    out.append(b"event: presence\ndata: " + json.dumps(pres).encode() + b"\n\n")
                for seq, _k, data, _ts in items:
                    out.append(b"id: " + f"{box.epoch}:{seq}".encode() + b"\ndata: " + data + b"\n\n")
                    since = seq
                if not out:
                    out.append(b"event: ping\ndata: 1\n\n")   # 心跳：两端靠它判断连接还活着
                self.wfile.write(b"".join(out))
                self.wfile.flush()
                room.used = time.time()
        except (OSError, ValueError):
            pass
        finally:
            with room.cond:
                room.online[role] -= 1
                room.presence_ver += 1
                room.cond.notify_all()
            log("close", role, p["room"][:6], "online", dict(room.online))


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    address_family = socket.AF_INET6

    def __init__(self, addr, cert, key, web, token):
        self.cert, self.key, self.web, self.token = cert, key, web, token
        self._ctx, self._mt = None, None
        super().__init__(addr, Handler)

    def server_bind(self):
        # 同时听 IPv4 和 IPv6
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()

    def ctx(self):
        """证书续期后文件会变：按修改时间重新加载，新连接用新证书"""
        mt = (os.path.getmtime(self.cert), os.path.getmtime(self.key)) if self.cert else None
        if mt != self._mt:
            try:
                c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                c.minimum_version = ssl.TLSVersion.TLSv1_2
                c.load_cert_chain(self.cert, self.key)
                c.set_alpn_protocols(["http/1.1"])
                self._ctx, self._mt = c, mt
                log("loaded certificate")
            except (OSError, ssl.SSLError) as e:
                # 续期时私钥和证书正好换了一半：先用旧的，下个连接再试
                log("certificate not loaded yet:", e)
                if self._ctx is None:
                    raise
        return self._ctx

    def finish_request(self, request, client_address):
        request.settimeout(30)
        if self.cert:
            try:
                request = self.ctx().wrap_socket(request, server_side=True)
            except (OSError, ssl.SSLError):
                request.close()
                return
        request.settimeout(None)
        # 长连接收不到东西时靠 TCP keepalive 发现对端掉了
        request.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        super().finish_request(request, client_address)

    def handle_error(self, request, client_address):
        pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8443)
    ap.add_argument("--cert", default="")
    ap.add_argument("--key", default="")
    ap.add_argument("--web", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "web"))
    ap.add_argument("--token", default=os.environ.get("CONVOY_RELAY_TOKEN", ""))
    a = ap.parse_args()
    if bool(a.cert) != bool(a.key):
        sys.exit("--cert 和 --key 要一起给")
    srv = Server(("::", a.port), a.cert, a.key, a.web, a.token)
    log(f"convoy relay on :{a.port} tls={'on' if a.cert else 'off'} token={'set' if a.token else 'none'}")
    srv.serve_forever()


if __name__ == "__main__":
    main()
