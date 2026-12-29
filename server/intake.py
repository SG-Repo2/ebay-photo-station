#!/usr/bin/env python3
"""Art House Capture intake server. Stdlib only.

Receives photo sessions from the iPhone app (v1) or Pi client (v2),
saves them under intake/<session-id>/ with manifest.json for Muse to process.
"""
import argparse, json, os, re, secrets, sys
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INTAKE = ROOT / "intake"
TOKEN = os.environ.get("INTAKE_TOKEN", "")
SLOT_RE = re.compile(r"^[a-z0-9_-]{1,32}$")
ID_RE = re.compile(r"^[a-z0-9-]{8,64}$")

def now():
    return datetime.now(timezone.utc).isoformat()

def session_dir(sid):
    if not ID_RE.match(sid):
        return None
    d = INTAKE / sid
    return d if d.is_dir() else None

def read_manifest(d):
    p = d / "manifest.json"
    return json.loads(p.read_text()) if p.exists() else None

def write_manifest(d, m):
    (d / "manifest.json").write_text(json.dumps(m, indent=2))

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.command, self.path))

    def send_json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def authed(self):
        return not TOKEN or self.headers.get("X-Intake-Token") == TOKEN

    def do_GET(self):
        if not self.authed():
            return self.send_json(401, {"error": "bad token"})
        if self.path == "/health":
            return self.send_json(200, {"ok": True, "time": now()})
        if self.path == "/sessions":
            out = []
            for d in sorted(INTAKE.iterdir()) if INTAKE.exists() else []:
                m = read_manifest(d) if d.is_dir() else None
                if m:
                    out.append({"id": m["id"], "status": m["status"],
                                "source": m["source"], "photos": list(m["photos"]),
                                "created_at": m["created_at"]})
            return self.send_json(200, {"sessions": out})
        return self.send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self.authed():
            return self.send_json(401, {"error": "bad token"})
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            payload = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            payload = {}
        if self.path == "/sessions":
            sid = datetime.now().strftime("%Y%m%d-%H%M%S") + "-" + secrets.token_hex(3)
            d = INTAKE / sid
            (d / "photos").mkdir(parents=True)
            m = {"id": sid, "source": payload.get("source", "unknown"),
                 "note": payload.get("note", ""), "item_type": payload.get("item_type", "memorabilia"),
                 "status": "capturing",
                 "created_at": now(), "photos": {}}
            write_manifest(d, m)
            return self.send_json(201, {"id": sid})
        mobj = re.match(r"^/sessions/([^/]+)/complete$", self.path)
        if mobj:
            d = session_dir(mobj.group(1))
            if not d:
                return self.send_json(404, {"error": "no session"})
            m = read_manifest(d)
            if not m["photos"]:
                return self.send_json(400, {"error": "no photos yet"})
            m["status"] = "awaiting_muse"
            m["completed_at"] = now()
            write_manifest(d, m)
            return self.send_json(200, {"id": m["id"], "status": m["status"],
                                        "photos": list(m["photos"])})
        return self.send_json(404, {"error": "not found"})

    def do_PUT(self):
        if not self.authed():
            return self.send_json(401, {"error": "bad token"})
        mobj = re.match(r"^/sessions/([^/]+)/photos/([^/]+)$", self.path)
        if not mobj:
            return self.send_json(404, {"error": "not found"})
        sid, slot = mobj.group(1), mobj.group(2)
        if not SLOT_RE.match(slot):
            return self.send_json(400, {"error": "bad slot"})
        d = session_dir(sid)
        if not d:
            return self.send_json(404, {"error": "no session"})
        length = int(self.headers.get("Content-Length") or 0)
        if length == 0 or length > 25 * 1024 * 1024:
            return self.send_json(400, {"error": "bad size"})
        data = self.rfile.read(length)
        if data[:3] != b"\xff\xd8\xff":
            return self.send_json(400, {"error": "not a JPEG"})
        path = d / "photos" / f"{slot}.jpg"
        path.write_bytes(data)
        m = read_manifest(d)
        m["photos"][slot] = {"file": f"photos/{slot}.jpg", "bytes": len(data),
                             "uploaded_at": now()}
        write_manifest(d, m)
        return self.send_json(200, {"slot": slot, "bytes": len(data)})

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8787)
    args = ap.parse_args()
    INTAKE.mkdir(exist_ok=True)
    print(f"intake server on http://{args.host}:{args.port}  dir={INTAKE}"
          f"  token={'set' if TOKEN else 'NOT set (LAN/local only)'}")
    ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()
