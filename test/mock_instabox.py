#!/usr/bin/env python3
"""本地测试用的假 InstaBox API，覆盖 keeper.sh 用到的端点。

账号/API key：
  x       -> m_test        （旧单机测试）
  key_a   -> m_a
  key_b   -> m_b1,m_b2     （列表强制分页，用来测 nextCursor）
"""
import json
import sys
import time
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlsplit, parse_qs


def new_machine():
    return {"state": "running", "startedAt": None, "cooldownUntil": None}


STATE = new_machine()
ACCOUNTS = {
    "x": {"m_test": STATE},
    "key_a": {"m_a": new_machine()},
    "key_b": {"m_b1": new_machine(), "m_b2": new_machine()},
    "key_empty": {},
}
EVENTS = []
LOCK = threading.Lock()


def iso(epoch):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _body(self, mid, m):
        return {
            "id": mid,
            "name": mid.replace("_", "-"),
            "state": m["state"],
            "startedAt": iso(m["startedAt"]) if m["startedAt"] else None,
            "cooldownUntil": m["cooldownUntil"],
        }

    def _account(self):
        return self.headers.get("X-API-Key", "")

    def _lookup(self, mid):
        account = ACCOUNTS.get(self._account())
        if account is None:
            return None, (401, {"error": {"code": "invalid_key"}})
        machine = account.get(mid)
        if machine is None:
            return None, (404, {"error": {"code": "not_found"}})
        return machine, None

    def do_GET(self):
        u = urlsplit(self.path)
        p = u.path
        q = parse_qs(u.query)
        with LOCK:
            if p == "/__events":
                return self._send(200, EVENTS)
            if p == "/__body":
                key = q.get("key", ["x"])[0]
                account = ACCOUNTS.get(key, ACCOUNTS["x"])
                mid = q.get("machine", [sorted(account)[0]])[0]
                return self._send(200, self._body(mid, account[mid]))
            if p == "/v1/machines":
                key = self._account()
                if key not in ACCOUNTS:
                    return self._send(401, {"error": {"code": "invalid_key"}})
                ids = sorted(ACCOUNTS[key])
                next_cursor = None
                if key == "key_b" and ids:
                    cursor = int(q.get("cursor", ["0"])[0] or "0")
                    page = ids[cursor:cursor + 1]
                    if cursor + 1 < len(ids):
                        next_cursor = str(cursor + 1)
                else:
                    page = ids
                return self._send(200, {
                    "machines": [self._body(mid, ACCOUNTS[key][mid]) for mid in page],
                    "nextCursor": next_cursor,
                })
            if p.startswith("/v1/machines/"):
                mid = p.rsplit("/", 1)[1]
                machine, err = self._lookup(mid)
                if err:
                    return self._send(*err)
                return self._send(200, self._body(mid, machine))
        self._send(404, {"error": "not found"})

    def do_POST(self):
        u = urlsplit(self.path)
        p = u.path
        q = parse_qs(u.query)
        with LOCK:
            if p == "/__set":
                key = q.get("key", ["x"])[0]
                account = ACCOUNTS.get(key)
                if account is None or not account:
                    return self._send(404, {"error": "unknown account"})
                mid = q.get("machine", [sorted(account)[0]])[0]
                machine = account.get(mid)
                if machine is None:
                    return self._send(404, {"error": "unknown machine"})
                if "state" in q:
                    machine["state"] = q["state"][0]
                if "startedAgoMin" in q:
                    machine["startedAt"] = time.time() - float(q["startedAgoMin"][0]) * 60
                if "cooldown" in q:
                    machine["cooldownUntil"] = q["cooldown"][0] or None
                return self._send(200, {"ok": True})
            if p.endswith("/start") or p.endswith("/stop"):
                action = p.rsplit("/", 1)[1]
                mid = p.rsplit("/", 2)[1]
                machine, err = self._lookup(mid)
                if err:
                    return self._send(*err)
                EVENTS.append({
                    "t": time.time(),
                    "action": action,
                    "key": self._account(),
                    "machine": mid,
                })
                if action == "start":
                    machine["state"] = "running"
                    machine["startedAt"] = time.time()
                    machine["cooldownUntil"] = None
                    return self._send(202, {"id": mid})
                machine["state"] = "suspended"
                machine["cooldownUntil"] = iso(time.time() + 600)
                return self._send(202, {"id": mid})
        self._send(404, {"error": "not found"})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8899
    STATE["startedAt"] = time.time()
    HTTPServer(("127.0.0.1", port), H).serve_forever()