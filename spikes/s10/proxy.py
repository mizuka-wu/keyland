#!/usr/bin/env python3
"""记录型转发代理（S10：抓官方 infisical CLI 的 HTTP 请求面）。

监听 127.0.0.1:18099，把请求原样转发到 127.0.0.1:18081（真实实例），
每次交互完整落盘到 captured/NNN-<path-slug>.json。

用法:
  python3 proxy.py [--port 18099] [--upstream http://127.0.0.1:18081] [--out captured]
  MARK=<标签> python3 proxy.py        # 文件名前加标签，便于按命令分组

代理自身控制端点（不转发、不落盘为普通记录）:
  GET  /__proxy/mark/<name>   打分隔标记（写 captured/ZZZ-mark-<name>.json）
  GET  /__proxy/state         当前 mark / 记录序号 / mangle 规则
  POST /__proxy/mangle        整体替换响应改写规则（JSON 数组，见 apply_mangle 文档）
  GET  /__proxy/mangle        读取当前规则

响应改写规则（用于"删字段"破坏性实验），每条:
  {"path_ends": "/api/v3/secrets/raw",      # 前缀匹配（去掉查询串后）的路径
   "method": "GET",                          # 可选
   "drop": ["secrets.0.metadata.something"], # 点号路径，列表下标用数字；删除命中项
   "set":  {"workspace.name": "mangled"},    # 点号路径，覆盖/新增
   "status": 500}                            # 可选，强制改状态码
"""
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REDIRECT_CODES = (301, 302, 303, 307, 308)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
              "te", "trailers", "transfer-encoding", "upgrade", "host", "content-length"}

# 头里的凭据只留前缀+长度；正文里命中这些键名的长字符串同样脱敏
SENSITIVE_HEADERS = {"authorization", "proxy-authorization", "cookie", "set-cookie",
                     "x-access-token", "x-auth", "x-api-key", "x-infisical-pt",
                     "x-infisical-client-identity-access-token"}
SENSITIVE_BODY_KEYS = re.compile(
    r"(token|secret|password|passphrase|apikey|api_key|credential|privatekey|private_key|"
    r"clientsecret|client_secret| accesstoken)", re.I)

_seq_lock = threading.Lock()
_seq = 0
_state = {"mark": None, "mangle": []}
_state_lock = threading.Lock()


def next_seq():
    global _seq
    with _seq_lock:
        _seq += 1
        return _seq


def _set_seq(n):
    global _seq
    with _seq_lock:
        _seq = max(_seq, n)


def mask_value(v):
    """凭据脱敏：保留可读前缀与总长度，绝不保留全文。"""
    if not isinstance(v, str):
        v = str(v)
    return {"len": len(v), "prefix": v[:10], "redacted": True}


def redact_headers(hdrs):
    items = hdrs.items() if hasattr(hdrs, "items") else hdrs
    out = {}
    for k, v in items:
        lk = k.lower()
        if lk in SENSITIVE_HEADERS or "authorization" in lk or "token" in lk:
            out[lk] = mask_value(v)
        else:
            out[lk] = v
    return out


def scrub_body(obj, token=None):
    """正文脱敏：已知令牌全文一律替换；键名像凭据且值较长(>=40)的记前缀+长度。"""
    if isinstance(obj, dict):
        out = {}
        for k, v in obj.items():
            if isinstance(v, str):
                if token and token in v:
                    v = v.replace(token, "<<TOKEN_REMOVED>>")
                if len(v) >= 40 and SENSITIVE_BODY_KEYS.search(str(k)) and not v.startswith("<<"):
                    v = mask_value(v)
            out[k] = scrub_body(v, token)
        return out
    if isinstance(obj, list):
        return [scrub_body(v, token) for v in obj]
    if isinstance(obj, str) and token and token in obj:
        return obj.replace(token, "<<TOKEN_REMOVED>>")
    return obj


def parse_body(raw):
    if raw is None or raw == b"":
        return None, None
    text = raw.decode("utf-8", "replace")
    try:
        return json.loads(text), "json"
    except Exception:
        return text, "text"


def slug(path):
    parts = [p for p in re.split(r"[/?&=]+", path) if p]
    s = "_".join(parts)[:70].strip("_")
    return re.sub(r"[^A-Za-z0-9._-]", "-", s) or "root"


def drop_one(obj, segs):
    """按已拆分的点号段删除字段/元素；命中返回 True。"""
    cur = obj
    try:
        for seg in segs[:-1]:
            cur = cur[int(seg)] if isinstance(cur, list) else cur[seg]
        last = segs[-1]
        if isinstance(cur, list):
            idx = int(last)
            if not 0 <= idx < len(cur):
                return False
            cur.pop(idx)
        else:
            if last not in cur:
                return False
            del cur[last]
        return True
    except Exception:
        return False


def apply_drop(obj, dotted):
    """删掉点号路径指向的字段/元素；路径里可用 `*` 遍历列表元素。命中返回 True。"""
    segs = dotted.split(".")
    if "*" not in segs:
        return drop_one(obj, segs)
    i = segs.index("*")
    container = obj
    try:
        for seg in segs[:i]:
            container = container[int(seg)] if isinstance(container, list) else container[seg]
    except Exception:
        return False
    if not isinstance(container, list):
        return False
    tail = segs[i + 1:]
    hit = False
    for item in list(container):
        if drop_one(item, tail):
            hit = True
    return hit


def apply_set(obj, dotted, value):
    segs = dotted.split(".")
    cur = obj
    for seg in segs[:-1]:
        if isinstance(cur, list):
            cur = cur[int(seg)]
        else:
            cur = cur.setdefault(seg, {})
    if isinstance(cur, list):
        cur[int(segs[-1])] = value
    else:
        cur[segs[-1]] = value


def pick_rule(method, path):
    p = path.split("?")[0]
    with _state_lock:
        rules = list(_state["mangle"])
    for r in rules:
        if r.get("path_ends") and not p.startswith(r["path_ends"]):
            continue
        if r.get("method") and r["method"].upper() != method:
            continue
        return r
    return None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "s10-recorder/1"

    def log_message(self, fmt, *args):
        sys.stderr.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    # ---- 控制端点 -------------------------------------------------------
    def _ctrl(self, name):
        with _state_lock:
            _state["mark"] = name
        d = {"mark": name, "t": time.strftime("%Y-%m-%dT%H:%M:%S")}
        self._respond(204, b"", {})
        with open(os.path.join(OUT, "ZZZ-mark-%s.json" % slug(name)), "w") as f:
            json.dump(d, f)
        with _state_lock:
            print("[mark] %s (seq now %d)" % (name, _seq), flush=True)

    def _json_out(self, code, obj):
        raw = json.dumps(obj).encode()
        self._respond(code, raw, {"Content-Type": "application/json"})

    # ---- 转发 -----------------------------------------------------------
    def _handle(self, raw_body):
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path.startswith("/__proxy/"):
            if parsed.path.startswith("/__proxy/mark/"):
                self._ctrl(urllib.parse.unquote(parsed.path[len("/__proxy/mark/"):]))
            elif parsed.path == "/__proxy/state":
                with _state_lock:
                    self._json_out(200, {"mark": _state["mark"], "seq": _seq,
                                         "mangle": _state["mangle"]})
            elif parsed.path == "/__proxy/mangle" and self.command == "GET":
                with _state_lock:
                    self._json_out(200, _state["mangle"])
            elif parsed.path == "/__proxy/mangle":
                try:
                    rules = json.loads(raw_body.decode() or "[]")
                    assert isinstance(rules, list)
                except Exception as e:
                    self._json_out(400, {"error": str(e)})
                    return
                with _state_lock:
                    _state["mangle"] = rules
                print("[mangle] %d rule(s)" % len(rules), flush=True)
                self._json_out(200, {"ok": True, "rules": rules})
            else:
                self._respond(404, b"no such control endpoint", {})
            return

        url = UPSTREAM + self.path
        body = raw_body if raw_body else None
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
        headers["Host"] = urllib.parse.urlsplit(UPSTREAM).netloc
        req = urllib.request.Request(url, data=body, method=self.command, headers=headers)
        opener = urllib.request.build_opener(NoRedirect)
        t0 = time.time()
        status, reason, resp_headers, resp_body, err = 502, "Bad Gateway", {}, b"", None
        try:
            resp = opener.open(req, timeout=120)
            status, reason = resp.status, resp.reason
            resp_headers = dict(resp.headers.items())
            resp_body = resp.read()
        except urllib.error.HTTPError as e:
            status, reason = e.code, e.reason
            resp_headers = dict(e.headers.items())
            resp_body = e.read()
        except Exception as e:  # 上游不可达等
            err = "%s: %s" % (type(e).__name__, e)
        elapsed_ms = round((time.time() - t0) * 1000, 1)

        rule = pick_rule(self.command, self.path)
        mangled = None
        if rule and resp_body:
            try:
                obj = json.loads(resp_body.decode())
            except Exception:
                obj = None
            if obj is not None:
                hit, missed = [], []
                for d in rule.get("drop", []):
                    (hit if apply_drop(obj, d) else missed).append(d)
                for k, v in (rule.get("set") or {}).items():
                    apply_set(obj, k, v)
                if "status" in rule:
                    status = rule["status"]
                resp_body = json.dumps(obj).encode()
                resp_headers["Content-Length"] = str(len(resp_body))
                mangled = {"dropped": hit, "drop_missed": missed,
                           "set": list((rule.get("set") or {}).keys()),
                           "status_override": rule.get("status")}

        tok = os.environ.get("S10_TOKEN_MASK") or os.environ.get("INFISICAL_TOKEN") or None
        req_obj, req_kind = parse_body(body)
        resp_obj, resp_kind = parse_body(resp_body)
        rec = {
            "seq": next_seq(),
            "mark": (self.headers.get("X-S10-Mark") or _state["mark"]),
            "t": time.strftime("%Y-%m-%dT%H:%M:%S"),
            "elapsed_ms": elapsed_ms,
            "request": {
                "method": self.command,
                "path": parsed.path,
                "query": dict(urllib.parse.parse_qsl(parsed.query, keep_blank_values=True)),
                "raw_target": self.path,
                "http_version": self.request_version,
                "headers": redact_headers(self.headers),
                "body": scrub_body(req_obj, tok),
                "body_kind": req_kind,
            },
            "response": {
                "status": status,
                "reason": reason,
                "headers": redact_headers(resp_headers),
                "body": scrub_body(resp_obj, tok),
                "body_kind": resp_kind,
                "bytes": len(resp_body),
            },
            "mangle": mangled,
            "upstream_error": err,
        }
        name = "%03d-%s-%s.json" % (rec["seq"], slug(rec["request"]["path"]), self.command.lower())
        if rec["mark"]:
            name = "%03d-%s-%s-%s.json" % (rec["seq"], slug(rec["mark"]),
                                           slug(rec["request"]["path"]), self.command.lower())
        with open(os.path.join(OUT, name), "w") as f:
            json.dump(rec, f, indent=1, ensure_ascii=False)
        self.log_message("%s %s -> %s (%s ms) %s", self.command, parsed.path, status,
                         elapsed_ms, name)

        # 回给客户端
        try:
            self.send_response(status, reason)
            for k, v in resp_headers.items():
                if k.lower() in HOP_BY_HOP or k.lower() == "matched cli":
                    continue
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(resp_body)))
            self.end_headers()
            if resp_body:
                self.wfile.write(resp_body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _respond(self, code, body, headers):
        try:
            self.send_response(code)
            for k, v in headers.items():
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if body:
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        self._handle(None)

    def do_HEAD(self):
        self._handle(None)

    def do_DELETE(self):
        self._handle(read_body(self))

    def do_POST(self):
        self._handle(read_body(self))

    def do_PUT(self):
        self._handle(read_body(self))

    def do_PATCH(self):
        self._handle(read_body(self))

    def do_OPTIONS(self):
        self._handle(read_body(self))


def read_body(h):
    n = h.headers.get("Content-Length")
    if n:
        return h.rfile.read(int(n))
    if h.headers.get("Transfer-Encoding", "").lower() == "chunked":
        chunks = b""
        while True:
            line = h.rfile.readline().strip()
            size = int(line.split(b";")[0] or b"0", 16)
            if size == 0:
                h.rfile.readline()
                break
            chunks += h.rfile.read(size)
            h.rfile.readline()
        return chunks
    return b""


def main():
    global UPSTREAM, OUT
    port, upstream, out = 18099, "http://127.0.0.1:18081", "captured"
    a = sys.argv[1:]
    i = 0
    while i < len(a):
        if a[i] == "--port":
            port = int(a[i + 1]); i += 2
        elif a[i] == "--upstream":
            upstream = a[i + 1]; i += 2
        elif a[i] == "--out":
            out = a[i + 1]; i += 2
        else:
            i += 1
    UPSTREAM = upstream
    OUT = out
    os.makedirs(OUT, exist_ok=True)
    for f in os.listdir(OUT):  # 重启后接着上次的序号编，避免文件名撞车
        m = re.match(r"(\d{3,})-", f)
        if m:
            _set_seq(max(_seq, int(m.group(1))))
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    srv.daemon_threads = True
    print("[proxy] 127.0.0.1:%d -> %s ; out=%s" % (port, UPSTREAM, OUT), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
