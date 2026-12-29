#!/usr/bin/env python3
"""Art House Capture intake server. Stdlib only.

Serves the desktop controller and accepts JPEGs from station and standalone
clients. Each intake/<session-id>/manifest.json is the durable session record.
"""
import argparse
import json
import os
import re
import secrets
import sys
import tempfile
import threading
import time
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
STATION_LOCK = threading.Lock()
SLOTS = {
    "baseball_card": ["front", "back", "corners", "serial"],
    "memorabilia": ["front", "back", "detail", "damage"],
}
PHOTO_ROUTE = re.compile(r"/sessions/([^/]+)/photos/([^/]+)")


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
    if d.name.startswith("station-"):
        validate_station(m)
    return m


def validate_station(m):
    """Fail closed on incomplete station state instead of starting another item."""
    s = m.get("station")
    if (not isinstance(s, dict) or not isinstance(m.get("item_type"), str)
            or m["item_type"] not in SLOTS or s.get("slots") != SLOTS[m["item_type"]]
            or not isinstance(m.get("sku"), str) or not isinstance(m.get("note"), str)
            or not isinstance(s.get("client_request_id"), str)
            or not {"current_slot", "pending_capture", "unconfirmed"} <= s.keys()
            or any(type(s.get(k)) is not int for k in ("capture_seq", "upload_seq"))):
        raise IntakeError(500, "invalid station manifest")
    slot = s["current_slot"]
    if (slot is not None and slot not in s["slots"]
            or s["pending_capture"] not in (None, {"seq": s["capture_seq"], "slot": slot})
            or s["unconfirmed"] not in (None, slot)
            or s["unconfirmed"] and slot not in m["photos"]
            or any(k not in s["slots"] or type(v.get("version")) is not int
                   for k, v in m["photos"].items())):
        raise IntakeError(500, "invalid station slot state")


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


def photo_path(d, m, slot):
    photo = m["photos"].get(slot)
    if not photo:
        raise IntakeError(404, "photo not uploaded")
    path = d / photo["file"]  # read_manifest checks the exact relative path
    if path.with_name(f".{slot}.previous").exists():
        raise IntakeError(409, "inspect interrupted retake before completion")
    if (path.parent.is_symlink() or path.is_symlink() or not path.is_file()
            or path.stat().st_size != photo["bytes"] or photo["bytes"] > MAX_JPEG):
        raise IntakeError(500, "photo missing or incomplete")
    return path


def save_photo(d, slot, data, capture_seq=None):
    m = read_manifest(d)
    if m["status"] != "capturing":
        raise IntakeError(409, "session is closed")
    station = m.get("station")
    if station:
        if slot != station["current_slot"]:
            raise IntakeError(409, "upload the selected slot")
        pending = station["pending_capture"]
        if capture_seq is not None and (not pending or str(pending["seq"]) != capture_seq):
            raise IntakeError(409, "stale capture")
        if station["unconfirmed"]:
            if photo_path(d, m, slot).read_bytes() == data:
                return station["upload_seq"]  # retry after a lost PUT response
            raise IntakeError(409, "confirm the previous upload first")
        station["upload_seq"] += 1
        station["unconfirmed"] = slot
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
    if station:
        m["photos"][slot]["version"] = station["upload_seq"]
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
    if station:
        return station["upload_seq"]


def create_session(source, item_type, note, **extra):
    prefix = "station-" if "station" in extra else ""
    sid = prefix + datetime.now().strftime("%Y%m%d-%H%M%S") + "-" + secrets.token_hex(3)
    d = INTAKE / sid
    m = {"id": sid, "source": source, "note": note, "item_type": item_type,
         "status": "capturing", "created_at": now(), "photos": {}, **extra}
    d.mkdir(parents=True)
    try:
        (d / "photos").mkdir()
        write_manifest(d, m)
    except OSError:
        with suppress(OSError):
            (d / "photos").rmdir()
        with suppress(OSError):
            d.rmdir()
        raise
    return m


def complete_session(d, m, allow_missing=False):
    if not m["photos"]:
        raise IntakeError(400, "upload at least one photo")
    if m["status"] != "capturing":
        return
    if "station" in m:
        station = m["station"]
        if station["pending_capture"] or station["unconfirmed"]:
            raise IntakeError(409, "wait for the camera to confirm the photo")
        missing = [s for s in station["slots"] if s not in m["photos"]]
        if missing and allow_missing is not True:
            raise IntakeError(409, "missing photos: " + ", ".join(missing))
    for slot in m["photos"]:
        photo_path(d, m, slot)
    m["status"] = "awaiting_muse"
    m["completed_at"] = now()
    write_manifest(d, m)


class Station:
    """One server process. Rebuild the index from committed manifests on first use.

    Hold STATION_LOCK before any session lock. PUT only needs the session lock.
    The capturing status is the durable active pointer, so finishing needs one write.
    """

    def __init__(self):
        self.active = None
        self.requests = {}
        self.skus = set()
        self.heartbeat = None
        for d in INTAKE.glob("station-*"):
            if not d.is_dir() or d.is_symlink() or not ID_RE.fullmatch(d.name):
                continue
            self.index(read_manifest(d))

    def index(self, m):
        key = m["station"]["client_request_id"]
        if key in self.requests:
            raise IntakeError(409, "duplicate station request IDs need review")
        self.requests[key] = m["id"]
        if m["status"] != "abandoned":
            self.skus.add(m["sku"])
        if m["status"] == "capturing":
            if self.active:
                raise IntakeError(409, "multiple active station sessions need review")
            self.active = m["id"]

    def state(self, m=None):
        connected = self.heartbeat is not None and time.monotonic() - self.heartbeat < 5
        if not m:
            return {"id": None, "status": "idle", "camera_connected": connected}
        return {**m["station"], "id": m["id"], "status": m["status"],
                "item_type": m["item_type"], "sku": m["sku"], "note": m["note"],
                "uploaded_slots": [s for s in m["station"]["slots"] if s in m["photos"]],
                "versions": {k: v["version"] for k, v in m["photos"].items()},
                "camera_connected": connected}

    def current(self):
        if not self.active:
            return self.state()
        d = session_dir(self.active)
        with session_lock(d):
            return self.state(read_manifest(d))

    def create(self, data):
        kind, sku = data.get("item_type"), data.get("sku")
        note, key = data.get("note", ""), data.get("client_request_id")
        if not isinstance(kind, str) or kind not in SLOTS:
            raise IntakeError(400, "choose baseball_card or memorabilia")
        if not isinstance(sku, str) or not re.fullmatch(r"AHA-[0-9]{4,}", sku):
            raise IntakeError(400, "enter a SKU such as AHA-0001")
        if not isinstance(note, str) or not isinstance(key, str) or not key.strip():
            raise IntakeError(400, "provide a client_request_id and a text note")
        if key in self.requests:
            d = session_dir(self.requests[key])
            with session_lock(d):
                m = read_manifest(d)
                if (kind, sku, note) != (m["item_type"], m["sku"], m["note"]):
                    raise IntakeError(409, "request ID already used for different details")
                return 200, self.state(m)
        if self.active:
            raise IntakeError(409, "finish or abandon the current session first")
        if sku in self.skus:
            raise IntakeError(409, "this SKU already has a station session")
        station = {"client_request_id": key, "slots": SLOTS[kind], "current_slot": "front",
                   "capture_seq": 0, "pending_capture": None, "upload_seq": 0,
                   "unconfirmed": None}
        m = create_session("desktop", kind, note, sku=sku, station=station)
        self.index(m)
        return 201, self.state(m)

    def update(self, sid, action, data):
        d = session_dir(sid)
        with session_lock(d):
            m = read_manifest(d)
            if "station" not in m:
                raise IntakeError(404, "not a station session")
            if action == "finish" and m["status"] != "abandoned":
                complete_session(d, m, data.get("allow_missing"))
                if self.active == sid:
                    self.active = None
                return self.state(m)
            if sid != self.active or m["status"] != "capturing":
                raise IntakeError(409, "session is no longer active")
            s = m["station"]
            slot = data.get("slot")
            pending = s["pending_capture"]
            if action == "abandon":
                if data.get("confirm") is not True:
                    raise IntakeError(400, "confirm abandonment explicitly")
                m["status"] = "abandoned"
                s["pending_capture"] = None
            elif action == "photo-complete":
                if slot not in s["slots"]:
                    raise IntakeError(400, "invalid slot")
                if slot != s["unconfirmed"] or slot != s["current_slot"]:
                    raise IntakeError(409, "no new upload for this slot")
                if pending and data.get("capture_seq", pending["seq"]) != pending["seq"]:
                    raise IntakeError(409, "wrong capture sequence")
                if not pending and data.get("capture_seq") is not None:
                    raise IntakeError(409, "no pending desktop capture")
                if data.get("upload_seq", s["upload_seq"]) != s["upload_seq"]:
                    raise IntakeError(409, "stale upload")
                photo_path(d, m, slot)
                s["unconfirmed"] = s["pending_capture"] = None
                s["current_slot"] = next((k for k in s["slots"] if k not in m["photos"]), None)
            elif s["unconfirmed"]:
                raise IntakeError(409, "wait for photo confirmation")
            elif action == "cancel-capture":
                if not pending or data.get("capture_seq") != pending["seq"]:
                    raise IntakeError(409, "no matching pending capture")
                s["pending_capture"] = None
            elif action == "capture":
                if not s["current_slot"] or ("slot" in data and slot != s["current_slot"]):
                    raise IntakeError(409, "select a slot before capturing")
                if pending:
                    return self.state(m)
                s["capture_seq"] += 1
                s["pending_capture"] = {"seq": s["capture_seq"], "slot": s["current_slot"]}
            elif action == "select-slot":
                if pending:
                    raise IntakeError(409, "a capture is pending")
                if slot not in s["slots"]:
                    raise IntakeError(400, "invalid slot")
                s["current_slot"] = slot
            else:
                raise IntakeError(404, "unknown station action")
            write_manifest(d, m)
            if action == "abandon":
                self.active = None
                self.skus.discard(m["sku"])
            return self.state(m)


def endpoint(method):
    @wraps(method)
    def handle(self):
        try:
            shell = self.command == "GET" and self.path == "/control"
            if not shell and TOKEN and self.headers.get("X-Intake-Token") != TOKEN:
                raise IntakeError(401, "bad token")
            status, result = method(self)
        except IntakeError as exc:
            status, result = exc.status, {"error": str(exc)}
        except OSError:
            status, result = 500, {"error": "intake storage unavailable"}
        if isinstance(result, bytes):
            content_type = "text/html; charset=utf-8" if self.path == "/control" else "image/jpeg"
            self.respond(status, content_type, result)
        else:
            self.respond(status, "application/json", json.dumps(result).encode())
    return handle


class Handler(BaseHTTPRequestHandler):
    timeout = 15

    def log_request(self, code="-", size="-"):
        if code == 200 and self.path in ("/station", "/station/camera/heartbeat"):
            return
        super().log_request(code, size)

    def station(self):
        # Called under STATION_LOCK. Keep the volatile index local to this server.
        if not hasattr(self.server, "station"):
            self.server.station = Station()
        return self.server.station

    def respond(self, code, content_type, body):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        if self.path == "/control":
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; connect-src 'self'; img-src blob:; "
                             "style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
                             "form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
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
        if self.path == "/control":
            return 200, Path(__file__).with_name("control.html").read_bytes()
        if self.path == "/station":
            with STATION_LOCK:
                return 200, self.station().current()
        match = PHOTO_ROUTE.fullmatch(self.path)
        if match:
            sid, slot = match.groups()
            if not SLOT_RE.fullmatch(slot):
                raise IntakeError(400, "bad slot")
            d = session_dir(sid)
            with session_lock(d):
                return 200, photo_path(d, read_manifest(d), slot).read_bytes()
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
        if self.path.startswith("/station/"):
            if self.headers.get("Sec-Fetch-Site") == "cross-site":
                raise IntakeError(403, "use the local control page")
            with STATION_LOCK:
                station = self.station()
                if self.path == "/station/camera/heartbeat":
                    station.heartbeat = time.monotonic()
                    return 200, {"ok": True}
                if self.path == "/station/sessions":
                    return station.create(payload)
                match = re.fullmatch(r"/station/sessions/([^/]+)/([^/]+)", self.path)
                if match:
                    return 200, station.update(match[1], match[2], payload)
            raise IntakeError(404, "unknown station route")
        if self.path == "/sessions":
            for key in ("source", "note", "item_type"):
                if key in payload and not isinstance(payload[key], str):
                    raise IntakeError(400, f"invalid {key}")
            m = create_session(payload.get("source", "unknown"),
                               payload.get("item_type", "memorabilia"), payload.get("note", ""))
            return 201, {"id": m["id"]}
        match = re.fullmatch(r"/sessions/([^/]+)/complete", self.path)
        if not match:
            raise IntakeError(404, "not found")
        d = session_dir(match[1])
        if d.name.startswith("station-"):
            with STATION_LOCK:
                state = self.station().update(d.name, "finish", payload)
            return 200, {"id": d.name, "status": state["status"], "photos": state["uploaded_slots"]}
        with session_lock(d):
            m = read_manifest(d)
            complete_session(d, m)
            return 200, {"id": m["id"], "status": m["status"], "photos": list(m["photos"])}

    @endpoint
    def do_PUT(self):
        match = PHOTO_ROUTE.fullmatch(self.path)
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
            version = save_photo(d, slot, data, self.headers.get("X-Capture-Seq"))
        result = {"slot": slot, "bytes": len(data)}
        if version is not None:
            result["upload_seq"] = version
        return 200, result


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8787)
    args = ap.parse_args()
    INTAKE.mkdir(exist_ok=True)
    print(f"intake server on http://{args.host}:{args.port}  dir={INTAKE}"
          f"  token={'set' if TOKEN else 'NOT set (LAN/local only)'}")
    ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()
