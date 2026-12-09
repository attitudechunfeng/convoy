#!/usr/bin/env python3
"""Convoy 手机远程的中继：只转发密文，不解密。

- 两端各开一条 SSE 长连接收消息（GET /api/events），用 POST /api/send 发消息。
- 每个房间、每个方向一个收件箱，消息带序号；断线重连时按 Last-Event-ID 补发。
- 带 k 的消息（状态快照）只留最新一条，补发时不会把过时的快照全推一遍。
- 按人授权：中继主人（--token）给指定的人发邀请码，没有口令或有效邀请码的请求一律拒绝；
  收回某人后，他的 Mac 和手机马上断开、再也连不上。
- 防转借：邀请码长期有效、可以反复用，但第一次使用时绑定那台 Mac 的硬件标识（硬件 UUID 的哈希），
  之后只有这台 Mac 能用（重装、换密钥都行），别的 Mac 拿去用会被拒绝；主人可以解除绑定让它换一台。
  同一个房间同一时间只认一条 Mac 连接，后连的把先连的顶掉；每台 Mac 最多同时连 5 部手机。
- 只用 Python 标准库；TLS 证书文件变了（续期）自动换上，不用重启。

用法：relay.py --port 8443 --cert cert.pem --key key.pem --web ./web --token <主人口令> --state /var/lib/convoy-relay
"""
import argparse
import collections
import hashlib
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
MAX_BODY = 12 * 1024 * 1024        # 一次 POST 最多 12 MB（手机传图片）
INBOX_BYTES = 8 * 1024 * 1024      # 每个收件箱最多留 8 MB
INBOX_COUNT = 4000                 # 每个收件箱最多留 4000 条
INBOX_AGE = 48 * 3600              # 留 48 小时
MAX_ROOMS = 24                     # 整个中继最多同时留这么多房间（一台 Mac 一个）
ROOMS_PER_USER = 3                 # 每个人最多几台 Mac
PAIR_TTL = 600
PING_EVERY = 15
PHONES_PER_ROOM = 5
OWNER = "owner"
STATIC = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/index.html": ("index.html", "text/html; charset=utf-8"),
    "/chat.html": ("chat.html", "text/html; charset=utf-8"),
    "/marked.umd.js": ("marked.umd.js", "text/javascript; charset=utf-8"),
    "/markdown.js": ("markdown.js", "text/javascript; charset=utf-8"),
    "/GoogleSansFlex.woff2": ("GoogleSansFlex.woff2", "font/woff2"),
    "/GoogleSansCode.woff2": ("GoogleSansCode.woff2", "font/woff2"),
    "/GoogleSansCode-Italic.woff2": ("GoogleSansCode-Italic.woff2", "font/woff2"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/sw.js": ("sw.js", "text/javascript; charset=utf-8"),
    "/manifest.webmanifest": ("manifest.webmanifest", "application/manifest+json"),
    "/icon-180.png": ("icon-180.png", "image/png"),
    "/icon-512.png": ("icon-512.png", "image/png"),
}


def log(*a):
    print(time.strftime("%m-%d %H:%M:%S"), *a, flush=True)


def h(s):
    return hashlib.sha256(s.encode()).hexdigest()


# ---------- 授权的人 ----------

class People:
    """授权名单：存在 state 目录的 people.json 里（只有 root 可读）。
    每人一个邀请码，长期有效、主人随时能再查看；第一次被 Mac 使用时绑定那台 Mac 的硬件标识"""

    def __init__(self, state):
        self.path = os.path.join(state, "people.json") if state else None
        self.lock = threading.Lock()
        self.items = {}           # id -> {id, name, created, code, device, device_name, last_seen}
        self.by_code = {}         # 邀请码哈希 -> id
        if self.path and os.path.exists(self.path):
            with open(self.path) as f:
                for p in json.load(f):
                    self.items[p["id"]] = p
        self._index()

    def _index(self):
        self.by_code = {p["code"]: i for i, p in self.items.items() if p.get("code")}

    def _save(self):
        if not self.path:
            return
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(list(self.items.values()), f, ensure_ascii=False, indent=1)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.path)

    def who(self, code):
        if not code:
            return None
        with self.lock:
            return self.by_code.get(h(code))

    def name(self, uid):
        return "owner" if uid == OWNER else self.items.get(uid, {}).get("name", "?")

    def seen(self, uid):
        if uid == OWNER:
            return
        with self.lock:
            p = self.items.get(uid)
            if not p:
                return
            now = int(time.time())
            # 最近在线时间：10 分钟写一次盘就够了
            if now - p.get("last_seen", 0) > 600:
                p["last_seen"] = now
                self._save()

    def invite(self, name):
        code = "cv-" + secrets.token_urlsafe(18)
        uid = secrets.token_hex(6)
        with self.lock:
            self.items[uid] = {"id": uid, "name": name[:40], "created": int(time.time()), "code": h(code),
                               "code_text": code, "device": "", "device_name": "", "last_seen": 0}
            self._index()
            self._save()
        return uid, code

    def check_device(self, uid, device, device_name):
        """Mac 的请求：还没绑定就绑定到这台 Mac；绑定过就只认这台"""
        if not re.match(r"^[0-9a-f]{32}$", device or ""):
            return False
        with self.lock:
            p = self.items.get(uid)
            if not p:
                return False
            if not p.get("device"):
                p["device"], p["device_name"] = device, (device_name or "")[:60]
                self._save()
                log("bound", p["name"], "to", p["device_name"] or device[:8])
                return True
            if not hmac.compare_digest(p["device"], device):
                return False
            if device_name and p.get("device_name") != device_name:
                p["device_name"] = device_name[:60]
                self._save()
            return True

    def unbind(self, uid):
        with self.lock:
            p = self.items.get(uid)
            if not p:
                return False
            p["device"], p["device_name"] = "", ""
            self._save()
            return True

    def remove(self, uid):
        with self.lock:
            p = self.items.pop(uid, None)
            self._index()
            self._save()
        return p

    def listing(self):
        with self.lock:
            out = [{"id": p["id"], "name": p["name"], "created": p["created"], "lastSeen": p.get("last_seen", 0),
                    "bound": bool(p.get("device")), "device": p.get("device_name", ""), "code": p.get("code_text", "")}
                   for p in self.items.values()]
        return sorted(out, key=lambda x: x["created"])


people = None   # main() 里创建


# ---------- 房间 ----------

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
    def __init__(self, uid):
        self.uid = uid                      # 房间属于谁：别人的钥匙进不来
        self.cond = threading.Condition()
        self.inbox = {r: Inbox() for r in ROLES}   # inbox["mac"]：发给 Mac 的
        self.online = {r: 0 for r in ROLES}
        self.presence_ver = 0
        self.used = time.time()
        self.closed = False                 # 主人收回了这个人：连着的马上断开
        self.mac_gen = 0                    # 同一时间只认最新的一条 Mac 连接


rooms = {}
rooms_lock = threading.Lock()
pairs = {}          # slot -> (blob, 过期时间, uid)
pairs_lock = threading.Lock()


def get_room(rid, uid):
    """返回 (房间, 错误码)"""
    with rooms_lock:
        r = rooms.get(rid)
        if r is not None and r.uid != uid:
            return None, 403
        if r is None:
            mine = [k for k, v in rooms.items() if v.uid == uid]
            if len(mine) >= ROOMS_PER_USER or len(rooms) >= MAX_ROOMS:
                # 挤掉最久没人用、两端都不在线的房间：先挤自己的
                pool = mine if len(mine) >= ROOMS_PER_USER else list(rooms)
                idle = [(rooms[k].used, k) for k in pool if not any(rooms[k].online.values())]
                if not idle:
                    return None, 503
                del rooms[min(idle)[1]]
            r = rooms[rid] = Room(uid)
        r.used = time.time()
        return r, 0


def close_rooms_of(uid):
    with rooms_lock:
        gone = [k for k, v in rooms.items() if v.uid == uid]
        for k in gone:
            r = rooms.pop(k)
            with r.cond:
                r.closed = True
                r.cond.notify_all()
    with pairs_lock:
        for k in [k for k, v in pairs.items() if v[2] == uid]:
            del pairs[k]
    return len(gone)


def people_online():
    on = collections.Counter()
    with rooms_lock:
        for r in rooms.values():
            if any(r.online.values()):
                on[r.uid] += 1
    return on


# ---------- 请求 ----------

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
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def user(self, params):
        """这个请求是谁：主人、某个授权的人，或者 None（拒绝）"""
        t = params.get("t", "")
        if t and hmac.compare_digest(t, self.server.token):
            return OWNER
        return people.who(t)

    def read_body(self, limit):
        n = int(self.headers.get("Content-Length") or 0)
        if n > limit:
            self.send_json(413, {"error": "too large"})
            return None
        return self.rfile.read(n) if n else b""

    def read_json(self, limit=16 * 1024):
        body = self.read_body(limit)
        if body is None:
            return None
        try:
            o = json.loads(body or b"{}")
            assert isinstance(o, dict)
            return o
        except Exception:
            self.send_json(400, {"error": "bad body"})
            return None

    # ---------- 路由 ----------

    def do_GET(self):
        path, p = self.q()
        if path == "/api/events":
            return self.events(p)
        if path == "/api/ping":
            return self.send_json(200, {"ok": True})
        if path == "/api/whoami":
            uid = self.user(p)
            return self.send_json(200 if uid else 403, {"owner": uid == OWNER, "name": people.name(uid)} if uid else {"error": "forbidden"})
        if path == "/api/people":
            return self.people_list(p)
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
        if path == "/api/people/invite":
            return self.people_invite(p)
        if path == "/api/people/remove":
            return self.people_remove(p)
        if path == "/api/people/unbind":
            return self.people_unbind(p)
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
        # 字体不会常变，让手机缓存 30 天；页面和脚本每次都要最新的
        self.send_header("Cache-Control", "public, max-age=2592000" if ctype.startswith("font/") else "no-cache")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if name == "sw.js":
            self.send_header("Service-Worker-Allowed", "/")
        self.end_headers()
        self.wfile.write(body)

    # ---------- 授权管理：只有主人能做 ----------

    def people_list(self, p):
        if self.user(p) != OWNER:
            return self.send_json(403, {"error": "forbidden"})
        on = people_online()
        items = people.listing()
        for it in items:
            it["online"] = on.get(it["id"], 0) > 0
        self.send_json(200, {"people": items})

    def people_invite(self, p):
        if self.user(p) != OWNER:
            return self.send_json(403, {"error": "forbidden"})
        o = self.read_json()
        if o is None:
            return
        name = str(o.get("name", "")).strip()
        if not name:
            return self.send_json(400, {"error": "name required"})
        uid, code = people.invite(name)
        log("invite", uid, name)
        self.send_json(200, {"id": uid, "code": code})

    def people_remove(self, p):
        if self.user(p) != OWNER:
            return self.send_json(403, {"error": "forbidden"})
        o = self.read_json()
        if o is None:
            return
        uid = str(o.get("id", ""))
        gone = people.remove(uid)
        if not gone:
            return self.send_json(404, {"error": "no such person"})
        n = close_rooms_of(uid)
        log("removed", uid, gone["name"], "closed rooms", n)
        self.send_json(200, {"ok": True})

    def people_unbind(self, p):
        """解除绑定：这个人要换一台 Mac 时用；他现在连着的会断开，邀请码下次被哪台 Mac 用就绑哪台"""
        if self.user(p) != OWNER:
            return self.send_json(403, {"error": "forbidden"})
        o = self.read_json()
        if o is None:
            return
        uid = str(o.get("id", ""))
        if not people.unbind(uid):
            return self.send_json(404, {"error": "no such person"})
        close_rooms_of(uid)
        log("unbound", uid, people.name(uid))
        self.send_json(200, {"ok": True})

    # ---------- 配对：Mac 放一份用配对码加密的密钥，手机凭配对码取一次 ----------

    def pair_put(self, slot, p):
        uid = self.user(p)
        if not SLOT_RE.match(slot) or not uid:
            return self.send_json(403, {"error": "forbidden"})
        if uid != OWNER and not people.check_device(uid, p.get("d", ""), p.get("dev", "")):
            return self.send_json(403, {"error": "bound to another mac"})
        body = self.read_body(16 * 1024)
        if body is None:
            return
        now = time.time()
        with pairs_lock:
            for k in [k for k, v in pairs.items() if v[1] < now]:
                del pairs[k]
            pairs[slot] = (body, now + PAIR_TTL, uid)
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
        uid = self.user(p)
        if not ROOM_RE.match(rid) or role not in ROLES or not uid:
            self.send_json(403, {"error": "forbidden"})
            return None, None, None
        if uid != OWNER and role == "mac" and not people.check_device(uid, p.get("d", ""), p.get("dev", "")):
            # 邀请码绑定在第一台用它的 Mac 上，别的 Mac 进不来
            self.send_json(403, {"error": "bound to another mac"})
            return None, None, None
        room, err = get_room(rid, uid)
        if room is None:
            self.send_json(err, {"error": "forbidden" if err == 403 else "busy"})
            return None, None, None
        people.seen(uid)
        return room, role, uid

    def post_send(self, p):
        room, role, _ = self.room_role(p)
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
            if room.closed:
                return self.send_json(403, {"error": "forbidden"})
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
        room, role, uid = self.room_role(p)
        if not room:
            return
        other = "phone" if role == "mac" else "mac"
        if role == "phone" and room.online["phone"] >= PHONES_PER_ROOM:
            return self.send_json(429, {"error": "too many phones"})
        box = room.inbox[role]
        last = self.headers.get("Last-Event-ID") or p.get("since", "")
        since = 0
        if last == "now":
            # 客户端从没读过（新装、换了密钥）：只要从现在起的新消息，攒着的旧指令不补发
            since = box.seq
        elif ":" in last:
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
            if role == "mac":
                room.mac_gen += 1
            my_gen = room.mac_gen
            room.cond.notify_all()
        who = people.name(uid)
        log("open", who, role, p["room"][:6], "since", since, "online", dict(room.online))
        sent_ver, sent_pres = -1, None
        try:
            self.wfile.write(b"retry: 1500\n\n")
            self.wfile.flush()
            while True:
                with room.cond:
                    items = box.since(since)
                    if not items and room.presence_ver == sent_ver and not room.closed and (role != "mac" or room.mac_gen == my_gen):
                        room.cond.wait(PING_EVERY)
                        items = box.since(since)
                    if room.closed:
                        # 被收回了：告诉客户端，然后断开
                        self.wfile.write(b"event: revoked\ndata: 1\n\n")
                        self.wfile.flush()
                        break
                    if role == "mac" and room.mac_gen != my_gen:
                        # 有新的 Mac 连接进了这个房间：这条让位
                        self.wfile.write(b"event: replaced\ndata: 1\n\n")
                        self.wfile.flush()
                        break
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
                    people.seen(uid)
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
            log("close", who, role, p["room"][:6], "online", dict(room.online))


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
    global people
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8443)
    ap.add_argument("--cert", default="")
    ap.add_argument("--key", default="")
    ap.add_argument("--web", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "web"))
    ap.add_argument("--token", default=os.environ.get("CONVOY_RELAY_TOKEN", ""), help="中继主人的口令")
    ap.add_argument("--state", default="", help="授权名单存在这个目录（不给就只存在内存里）")
    a = ap.parse_args()
    if bool(a.cert) != bool(a.key):
        sys.exit("--cert 和 --key 要一起给")
    if len(a.token) < 16:
        sys.exit("--token 至少 16 个字符：没有主人口令就谁都管不了")
    if a.state:
        os.makedirs(a.state, exist_ok=True)
    people = People(a.state)
    srv = Server(("::", a.port), a.cert, a.key, a.web, a.token)
    log(f"convoy relay on :{a.port} tls={'on' if a.cert else 'off'} people={len(people.items)}")
    srv.serve_forever()


if __name__ == "__main__":
    main()
