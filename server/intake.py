#!/usr/bin/env python3
"""Art House Capture intake server. Stdlib only.

Receives photo sessions from the iPhone app (v1) or Pi client (v2),
saves them under intake/<session-id>/ with manifest.json for Muse to process.
"""
import argparse
import json
import os
import re
import secrets
import sys
import tempfile
import threading
from contextlib import suppress
from datetime import datetime, timezone
from functools import wraps
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INTAKE = ROOT / "intake"
TOKEN = os.environ.get("INTAKE_TOKEN", "")
SLOT_RE = re.compile(r"[a-z0-9_-]{1,32}")
ID_RE = re.compile(r"[a-z0-9-]{8,64}")
MAX_JPEG = 25 * 1024 * 1024
MAX_JSON = 64 * 1024
# Bounded lock pool for one server process. Network reads happen outside locks.
LOCKS = [threading.Lock() for _ in range(64)]


class IntakeError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def now():
    return datetime.now(timezone.utc).isoformat()


def session_dir(sid):
    d = INTAKE / sid
    if not ID_RE.fullmatch(sid) or d.is_symlink() or not d.is_dir():
        raise IntakeError(404, "no session")
    return d


def session_lock(d):
    return LOCKS[hash(d) % len(LOCKS)]


def reject_constant(value):
    # json.loads otherwise accepts NaN and Infinity outside the JSON grammar.
    raise ValueError(value)


def read_manifest(d):
    path = d / "manifest.json"
    if path.is_symlink():
        raise IntakeError(500, "invalid manifest")
    try:
        m = json.loads(path.read_bytes(), parse_constant=reject_constant)
    except (OSError, ValueError, RecursionError) as exc:
        raise IntakeError(500, "cannot read manifest") from exc
    if (not isinstance(m, dict) or m.get("id") != d.name
            or not all(isinstance(m.get(k), str) for k in ("status", "source", "created_at"))
            or not isinstance(m.get("photos"), dict)):
        raise IntakeError(500, "invalid manifest")
    for slot, photo in m["photos"].items():
        if (not SLOT_RE.fullmatch(slot) or not isinstance(photo, dict)
                or photo.get("file") != f"photos/{slot}.jpg"
                or not isinstance(photo.get("bytes"), int) or photo["bytes"] <= 0):
            raise IntakeError(500, "invalid photo record")
    return m


def atomic_write(path, data):
    # Close the complete temporary file on the same filesystem before publishing.
    tmp = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    try:
        with tmp:
            tmp.write(data)
        os.replace(tmp.name, path)
    except OSError:
        with suppress(FileNotFoundError):
            os.unlink(tmp.name)
        raise


def write_manifest(d, m):
    atomic_write(d / "manifest.json", json.dumps(m, indent=2).encode())


def save_photo(d, slot, data):
    m = read_manifest(d)
    if m["status"] != "capturing":
        raise IntakeError(409, "session is closed")
    path = d / "photos" / f"{slot}.jpg"
    if path.parent.is_symlink() or path.is_symlink():
        raise IntakeError(500, "invalid photo path")

    # Keep a hard link to the old bytes until the manifest commit succeeds.
    backup = path.with_name(f".{slot}.previous")
    replacing = path.exists()
    if replacing:
        os.link(path, backup)
    try:
        atomic_write(path, data)
    except OSError:
        if replacing:
            backup.unlink()
        raise
    m["photos"][slot] = {"file": f"photos/{slot}.jpg", "bytes": len(data),
                         "uploaded_at": now()}
    try:
        write_manifest(d, m)
    except OSError:
        if replacing:
            os.replace(backup, path)
        else:
            path.unlink()
        raise
    if replacing:
        # Both files are committed. A leftover backup needs inspection, but a
        # cleanup error must not report the upload itself as failed.
        try:
            backup.unlink()
        except OSError:
            print("Retake saved. Inspect the previous photo backup.", file=sys.stderr)


def endpoint(method):
    @wraps(method)
    def handle(self):
        try:
            if TOKEN and self.headers.get("X-Intake-Token") != TOKEN:
                raise IntakeError(401, "bad token")
            status, result = method(self)
        except IntakeError as exc:
            status, result = exc.status, {"error": str(exc)}
        except OSError:
            status, result = 500, {"error": "intake storage unavailable"}
        self.send_json(status, result)
    return handle


class Handler(BaseHTTPRequestHandler):
    timeout = 15

    def send_json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def read_body(self, maximum):
        sizes = self.headers.get_all("Content-Length", [])
        if (self.headers.get("Transfer-Encoding") is not None or len(sizes) > 1
                or (sizes and not re.fullmatch(r"[0-9]{1,10}", sizes[0]))):
            raise IntakeError(400, "invalid body length")
        length = int(sizes[0]) if sizes else 0
        if length > maximum:
            raise IntakeError(400, "body too large")
        try:
            data = self.rfile.read(length)
        except TimeoutError as exc:
            raise IntakeError(408, "body read timed out") from exc
        if len(data) != length:
            raise IntakeError(400, "incomplete body")
        return data

    @endpoint
    def do_GET(self):
        if self.path == "/health":
            return 200, {"ok": True, "time": now()}
        if self.path != "/sessions":
            raise IntakeError(404, "not found")
        out = []
        for d in sorted(INTAKE.iterdir()) if INTAKE.exists() else []:
            if not ID_RE.fullmatch(d.name) or d.is_symlink() or not d.is_dir():
                continue
            try:
                m = read_manifest(d)
            except IntakeError:
                self.log_error("skipping unreadable session %s", d.name)
                continue
            out.append({"id": m["id"], "status": m["status"], "source": m["source"],
                        "photos": list(m["photos"]), "created_at": m["created_at"]})
        return 200, {"sessions": out}

    @endpoint
    def do_POST(self):
        raw = self.read_body(MAX_JSON)
        try:
            payload = json.loads(raw or b"{}", parse_constant=reject_constant)
        except (ValueError, RecursionError) as exc:
            raise IntakeError(400, "invalid JSON") from exc
        if not isinstance(payload, dict):
            raise IntakeError(400, "expected JSON object")
        if self.path == "/sessions":
            for key in ("source", "note", "item_type"):
                if key in payload and not isinstance(payload[key], str):
                    raise IntakeError(400, f"invalid {key}")
            sid = datetime.now().strftime("%Y%m%d-%H%M%S") + "-" + secrets.token_hex(3)
            d = INTAKE / sid
            m = {"id": sid, "source": payload.get("source", "unknown"),
                 "note": payload.get("note", ""), "item_type": payload.get("item_type", "memorabilia"),
                 "status": "capturing", "created_at": now(), "photos": {}}
            d.mkdir(parents=True)
            try:
                (d / "photos").mkdir()
                write_manifest(d, m)
            except OSError:
                # Only remove the empty directories from this failed creation.
                with suppress(OSError):
                    (d / "photos").rmdir()
                with suppress(OSError):
                    d.rmdir()
                raise
            return 201, {"id": sid}
        match = re.fullmatch(r"/sessions/([^/]+)/complete", self.path)
        if not match:
            raise IntakeError(404, "not found")
        d = session_dir(match[1])
        with session_lock(d):
            m = read_manifest(d)
            if not m["photos"]:
                raise IntakeError(400, "no photos yet")
            if m["status"] == "capturing":
                for photo in m["photos"].values():
                    path = d / photo["file"]
                    if path.with_name(f".{path.stem}.previous").exists():
                        raise IntakeError(409, "inspect interrupted retake before completion")
                    if (path.parent.is_symlink() or path.is_symlink() or not path.is_file()
                            or path.stat().st_size != photo["bytes"]):
                        raise IntakeError(500, "photo missing or incomplete")
                m["status"] = "awaiting_muse"
                m["completed_at"] = now()
                write_manifest(d, m)
            return 200, {"id": m["id"], "status": m["status"], "photos": list(m["photos"])}

    @endpoint
    def do_PUT(self):
        match = re.fullmatch(r"/sessions/([^/]+)/photos/([^/]+)", self.path)
        if not match:
            raise IntakeError(404, "not found")
        sid, slot = match.groups()
        if not SLOT_RE.fullmatch(slot):
            raise IntakeError(400, "bad slot")
        d = session_dir(sid)
        data = self.read_body(MAX_JPEG)
        if not (data.startswith(b"\xff\xd8\xff") and b"\xff\xda" in data
                and data.endswith(b"\xff\xd9")):
            raise IntakeError(400, "expected a complete JPEG")
        with session_lock(d):
            save_photo(d, slot, data)
        return 200, {"slot": slot, "bytes": len(data)}


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8787)
    args = ap.parse_args()
    INTAKE.mkdir(exist_ok=True)
    print(f"intake server on http://{args.host}:{args.port}  dir={INTAKE}"
          f"  token={'set' if TOKEN else 'NOT set (LAN/local only)'}")
    ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()
