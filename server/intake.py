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
import xml.etree.ElementTree as ET
import zipfile
from contextlib import suppress
from datetime import datetime, timezone
from functools import wraps
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INTAKE = ROOT / "intake"
TRACKER = ROOT / "tracker" / "art-house-tracker.xlsx"
SKU_PREFIX = os.environ.get("SKU_PREFIX", "AHA-").upper()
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
EDIT_ROUTE = re.compile(r"/station/sessions/([^/]+)/listing/([a-z0-9_-]{1,32})")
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


def slot_info(kind, slots):
    if slots and slots[0] == "picture_1":
        return [dict(name=name, label=f"Picture {i+1}", order=i, required=False, extra=False)
                for i, name in enumerate(slots)]
    return [{"name": name, "label": name.replace("_", " ").capitalize(), "order": i,
             "required": i < (2 if kind == "baseball_card" else 4),
             "extra": i >= 4} for i, name in enumerate(slots)]


def next_extra(slots, label):
    if label not in ("detail", "page"):
        raise IntakeError(400, "choose detail or page")
    if label == "detail" and label not in slots:
        return label
    number = 2 + sum(name.startswith(label + "_") for name in slots)
    return f"{label}_{number}"


def add_picture(s):
    name = f"picture_{len(s['slots'])+1}"
    s["slots"].append(name)
    s["slot_info"] = slot_info(None, s["slots"])
    s["current_slot"] = name


def next_slot(m):
    s = m["station"]
    return next((k for k in s["slots"] if k not in m["photos"]
                 and k not in s.get("skipped_slots", [])), None)


def validate_station(m):
    """Fail closed on incomplete station state instead of starting another item."""
    s = m.get("station")
    if (not isinstance(s, dict) or not isinstance(m.get("item_type"), str)
            or m["item_type"] not in SLOTS or not isinstance(s.get("slots"), list)
            or not isinstance(m.get("sku"), str) or not isinstance(m.get("note"), str)
            or not isinstance(s.get("client_request_id"), str)
            or not {"current_slot", "pending_capture", "unconfirmed"} <= s.keys()
            or any(type(s.get(k)) is not int for k in ("capture_seq", "upload_seq"))):
        raise IntakeError(500, "invalid station manifest")
    kind, slots = m["item_type"], s["slots"]
    if type(s.get("pictures", False)) is not bool:
        raise IntakeError(500, "invalid station layout")
    if s.get("pictures"):
        if not slots or slots != [f"picture_{i+1}" for i in range(len(slots))]:
            raise IntakeError(500, "invalid picture order")
    else:
        if slots[:4] != SLOTS[kind]:
            raise IntakeError(500, "invalid station layout")
        for i, name in enumerate(slots[4:], 4):
            if name not in (next_extra(slots[:i], "detail"), next_extra(slots[:i], "page")):
                raise IntakeError(500, "invalid extra slot")
    if "custom" in s and not valid_custom(s["custom"]):
        raise IntakeError(500, "invalid custom profile")
    for key, photo in m["photos"].items():
        if "listing_version" in photo and (
                type(photo["listing_version"]) is not int or photo["listing_version"] < 1
                or not valid_crop(photo.get("crop"))
                or photo.get("source") != f"sources/{key}-{photo.get('version')}.jpg"
                or type(photo.get("source_bytes")) is not int or not 0 < photo["source_bytes"] <= MAX_JPEG):
            raise IntakeError(500, "invalid listing edit")
    info = slot_info(kind, slots)
    skipped = s.get("skipped_slots", [])
    optional = [x["name"] for x in info if not x["required"]]
    if (s.setdefault("slot_info", info) != info or not isinstance(skipped, list)
            or any(k not in optional or k in m["photos"] for k in skipped)
            or s["current_slot"] in skipped):
        raise IntakeError(500, "invalid station slot metadata")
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


def save_photo(d, slot, data, capture_seq=None, review=None):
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
    record = {"file": f"photos/{slot}.jpg", "bytes": len(data), "uploaded_at": now()}
    if station:
        record["version"] = station["upload_seq"]
        if station.get("pictures"):
            record["label"] = m["photos"].get(slot, {}).get("label", slot.replace("_", " ").capitalize())
        if review in ("retake", "uncalibrated", "check"):
            record["framing_review"] = review
    m["photos"][slot] = record
    publish_photo(d, m, slot, data)
    if station:
        return station["upload_seq"]


def publish_photo(d, m, slot, data):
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


def crop_source(d, m, slot):
    current = photo_path(d, m, slot)
    photo = m["photos"][slot]
    if not photo.get("listing_version"):
        return current
    source = d / "sources" / f"{slot}-{photo['version']}.jpg"
    if (source.parent.is_symlink() or source.is_symlink() or not source.is_file()
            or source.stat().st_size != photo.get("source_bytes")):
        raise IntakeError(500, "missing crop source")
    return source


def valid_crop(recipe):
    return (isinstance(recipe, dict) and set(recipe) == {"rect", "rotation"}
            and type(recipe["rotation"]) is int and recipe["rotation"] in (0, 90, 180, 270)
            and valid_adjustment("guide_rect", recipe["rect"]))


def edit_listing(d, slot, data, headers):
    m = read_manifest(d)
    s = m.get("station")
    if not s or m["status"] != "capturing" or s["pending_capture"] or s["unconfirmed"]:
        raise IntakeError(409, "wait for an active, confirmed photo")
    photo = m["photos"].get(slot)
    if not photo or headers.get("If-Match") != f'"{photo["version"]}-{photo.get("listing_version", 0)}"':
        raise IntakeError(409, "photo changed, reopen the editor")
    try:
        recipe = json.loads(headers.get("X-Crop", "null"))
    except (ValueError, RecursionError):
        recipe = None
    if not valid_crop(recipe):
        raise IntakeError(400, "invalid crop")
    source = crop_source(d, m, slot)
    if not photo.get("listing_version"):
        folder = d / "sources"
        folder.mkdir(exist_ok=True)
        original = folder / f"{slot}-{photo['version']}.jpg"
        if folder.is_symlink() or original.is_symlink():
            raise IntakeError(500, "unsafe crop source")
        # Retry safely if a previous manifest write failed after linking.
        if not original.exists():
            os.link(source, original)
        elif not original.samefile(source):
            raise IntakeError(409, "inspect conflicting crop source")
        photo.update(source=str(original.relative_to(d)), source_bytes=photo["bytes"])
    photo.update(bytes=len(data), crop=recipe, listing_version=photo.get("listing_version", 0)+1)
    publish_photo(d, m, slot, data)
    return {"listing_version": photo["listing_version"]}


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
        missing = [x["name"] for x in station["slot_info"]
                   if x["required"] and x["name"] not in m["photos"]]
        if missing and allow_missing is not True:
            raise IntakeError(409, "missing photos: " + ", ".join(missing))
        m["photos"] = {k: m["photos"][k] for k in station["slots"] if k in m["photos"]}
    for slot in m["photos"]:
        crop_source(d, m, slot)
    m["status"] = "awaiting_muse"
    m["completed_at"] = now()
    write_manifest(d, m)


def tracker_skus():
    """Read only Inventory.sku from the local workbook, including Excel shared strings."""
    if not TRACKER.exists():
        return set()
    try:
        with zipfile.ZipFile(TRACKER) as book:
            def xml(path):
                if book.getinfo(path).file_size > 32 * 1024 * 1024:
                    raise ValueError
                return ET.fromstring(book.read(path))

            sheet = next(x for x in xml("xl/workbook.xml").iterfind(".//{*}sheet")
                         if x.get("name") == "Inventory")
            rid = next(v for k, v in sheet.items() if k.endswith("}id"))
            target = next(x.attrib["Target"] for x in xml("xl/_rels/workbook.xml.rels")
                          if x.get("Id") == rid)
            path = target.lstrip("/") if target.startswith("/") else "xl/" + target
            strings = []
            if "xl/sharedStrings.xml" in book.namelist():
                strings = ["".join(x.itertext()) for x in xml("xl/sharedStrings.xml")]

            def value(cell):
                if cell.get("t") == "inlineStr":
                    return "".join(cell.find("{*}is").itertext())
                raw = cell.findtext("{*}v", "")
                return strings[int(raw)] if cell.get("t") == "s" else raw

            rows = xml(path).iterfind(".//{*}row")
            header = next(c for c in next(rows).findall("{*}c") if value(c).strip().lower() == "sku")
            column = header.attrib["r"].rstrip("0123456789")
            skus = set()
            for row in rows:
                for cell in row.findall("{*}c"):
                    if cell.attrib["r"].rstrip("0123456789") == column:
                        if cell.find("{*}f") is not None:
                            raise ValueError  # cached formula values may be stale
                        skus.add(value(cell).strip().upper())
            return skus
    except (OSError, zipfile.BadZipFile, ET.ParseError, KeyError, StopIteration,
            AttributeError, IndexError, ValueError, RuntimeError) as exc:
        raise IntakeError(503, "cannot verify Inventory SKUs, check the tracker") from exc


def sku_number(sku):
    if not isinstance(sku, str) or not sku.startswith(SKU_PREFIX):
        return None
    suffix = sku[len(SKU_PREFIX):]
    if re.fullmatch(r"[0-9]{4,32}", suffix):
        return int(suffix)
    return None


def sku_info(candidate=None):
    if not re.fullmatch(r"[A-Z][A-Z0-9_-]{0,14}-", SKU_PREFIX):
        raise IntakeError(503, "configure SKU_PREFIX like AHA-")
    used = tracker_skus()
    for path in INTAKE.glob("*/manifest.json"):
        if path.parent.is_symlink() or path.is_symlink():
            raise IntakeError(503, "cannot verify linked intake manifest")
        try:
            record = json.loads(path.read_bytes())
            if not isinstance(record, dict):
                raise ValueError
            if record.get("status") != "abandoned" and isinstance(record.get("sku"), str):
                used.add(record["sku"].strip().upper())
        except (ValueError, RecursionError, OSError) as exc:
            raise IntakeError(503, "cannot verify intake SKUs") from exc
    numbers = {sku_number(k) for k in used} - {None}
    last = max(numbers, default=0)
    number = sku_number(candidate)
    return {"prefix": SKU_PREFIX, "last_used": f"{SKU_PREFIX}{last:04d}" if numbers else None,
            "next_sku": f"{SKU_PREFIX}{last + 1:04d}", "duplicate": number in numbers,
            "valid": number is not None}


CAMERA = "/station/camera/"
PROFILES = ("card", "memorabilia_portrait", "memorabilia_landscape")
FRAME_CHANGED = threading.Condition(STATION_LOCK)
FRAME_LIMIT = 384 * 1024


def valid_adjustment(key, value):
    def number(n, lo, hi):
        return type(n) in (int, float) and lo <= n <= hi
    if key == "framing_profile":
        return value in PROFILES
    if key == "mode":
        return isinstance(value, str) and value in SLOTS
    if key == "zoom_factor":
        return number(value, 0.1, 1000)
    if key == "inset":
        return number(value, 0, 0.1)
    if key == "exclusion_width":
        return number(value, 0, 0.85)
    if key == "exclusion_edge":
        return value in ("top", "right", "bottom", "left")
    if key in ("focus_point", "guide_rect"):
        if not isinstance(value, list) or not all(number(n, 0, 1) for n in value):
            return False
        if key == "focus_point":
            return len(value) == 2
        return len(value) == 4 and value[2]-value[0] >= .14999 and value[3]-value[1] >= .14999
    if key == "lock_focus_exposure":
        return type(value) is bool
    return key == "action" and value in ("save", "reset")


def valid_custom(patch):
    fields = {"guide_rect", "inset", "exclusion_edge", "exclusion_width", "focus_point",
              "lock_focus_exposure", "zoom_factor"}
    return isinstance(patch, dict) and set(patch) == fields and all(
        valid_adjustment(k, v) for k, v in patch.items())


class CameraRelay:
    """Volatile, single-controller lease. All calls run under STATION_LOCK."""
    def __init__(self):
        self.timer = None
        self.frame_id = 0
        self.clear()

    def clear(self):
        if self.timer:
            self.timer.cancel()
        self.timer = self.frame = self.actual = self.desired = self.lease = None
        self.deadline = self.frame_until = self.report_until = 0
        self.revision = secrets.token_hex(12)

    def expire(self):
        with STATION_LOCK:
            self.timer = None
            self.check()
            if self.lease:
                self.schedule()

    def schedule(self):
        if not self.timer:
            self.timer = threading.Timer(1, self.expire)
            self.timer.daemon = True
            self.timer.start()

    def check(self):
        now = time.monotonic()
        if self.lease and now >= self.deadline:
            self.clear()
        if now >= self.frame_until:
            self.frame = None
        if self.actual and now >= self.report_until:
            self.actual = self.desired = self.frame = None
            self.revision = secrets.token_hex(12)

    def latest(self, lease, after):
        self.check()
        if after is not None and lease and lease == self.lease and after == str(self.frame_id):
            # Release the station lock while waiting. Never keep a per-viewer queue.
            FRAME_CHANGED.wait_for(lambda: lease != self.lease or after != str(self.frame_id), 0.8)
            if lease == self.lease and after == str(self.frame_id):
                return 204, b""
        return 200, self.image(lease)

    def image(self, lease, data=None, sampled=None):
        self.check()
        if not self.lease or lease != self.lease:
            raise IntakeError(409, "preview disabled")
        if data is None:
            if not self.frame:
                raise IntakeError(404, "waiting for camera")
            return self.frame
        if not (data.startswith(b"\xff\xd8\xff") and b"\xff\xda" in data and data.endswith(b"\xff\xd9")):
            raise IntakeError(400, "invalid preview JPEG")
        self.frame = data
        self.frame_id += 1
        self.sampled = sampled or str(int(time.time()*1000))
        FRAME_CHANGED.notify_all()
        self.frame_until = time.monotonic() + 2
        return {"ok": True}

    def post(self, action, data, station):
        self.check()
        now = time.monotonic()
        if action == "watch":
            if data.get("enabled") is False:
                if data.get("lease") == self.lease:
                    self.clear()
                return {"enabled": False}
            if data.get("enabled") is not True or data.get("lease") != self.lease:
                raise IntakeError(409, "preview lease changed or in use by another tab")
            self.lease = self.lease or secrets.token_hex(12)
            self.deadline = now + 4
            self.schedule()
        elif action == "report":
            if not self.lease:
                return {"enabled": False}
            actual = data.get("actual_camera_state")
            if data.get("lease") == self.lease and isinstance(actual, dict):
                self.actual = actual
                self.report_until = now + 3
                if data.get("applied") == self.revision:
                    self.desired = None
        elif action == "adjust":
            if not self.lease or not self.actual or data.get("lease") != self.lease:
                raise IntakeError(409, "wait for camera preview")
            if data.get("calibration_revision") != self.revision or self.desired:
                raise IntakeError(409, "camera adjustment pending or stale")
            patch = data.get("changes")
            if not isinstance(patch, dict) or not patch or not all(
                    valid_adjustment(k, v) for k, v in patch.items()):
                raise IntakeError(400, "invalid camera adjustment")
            current = station.current()
            if current.get("pending_capture") or current.get("unconfirmed") or self.actual.get("busy"):
                raise IntakeError(409, "wait for capture or calibration to finish")
            if current.get("id") and current["item_type"] != patch.get("mode", self.actual.get("mode")):
                raise IntakeError(409, "mode follows the active session")
            if "framing_profile" in patch:
                custom = {k: v for k, v in patch.items() if k != "framing_profile"}
                if (custom and not valid_custom(custom)) or not self.actual.get("framing_profile"):
                    raise IntakeError(409, "switch profiles separately on an updated phone")
                if current.get("id"):
                    station.set_profile(patch["framing_profile"], custom)
            self.desired = patch
            self.revision = secrets.token_hex(12)
        else:
            raise IntakeError(404, "unknown camera route")
        return {"enabled": True, "lease": self.lease, "calibration_revision": self.revision,
                "desired_camera_state": self.desired, "actual_camera_state": self.actual,
                "frame_ready": self.frame is not None}


class Station:
    """One server process. Rebuild the index from committed manifests on first use.

    Hold STATION_LOCK before any session lock. PUT only needs the session lock.
    The capturing status is the durable active pointer, so finishing needs one write.
    """

    def __init__(self):
        self.active = None
        self.camera = CameraRelay()
        self.requests = {}
        self.last_media = None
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
        profile = m.get("framing_profile")
        if profile in PROFILES[1:] and (not self.last_media or m["id"] > self.last_media[0]):
            self.last_media = (m["id"], profile)
        if m["status"] == "capturing":
            if self.active:
                raise IntakeError(409, "multiple active station sessions need review")
            self.active = m["id"]

    def state(self, m=None):
        connected = self.heartbeat is not None and time.monotonic() - self.heartbeat < 5
        if not m:
            return {"id": None, "status": "idle", "camera_connected": connected, "supports_pictures": True,
                    **({"last_media_profile": self.last_media[1]} if self.last_media else {})}
        slots = m["station"]["slot_info"]
        if m["station"].get("pictures"):
            slots = [{**x, "label": m["photos"].get(x["name"], {}).get("label", x["label"])}
                     for x in slots]
        return {**m["station"], "slot_info": slots, "id": m["id"], "status": m["status"],
                **({"framing_profile": m["framing_profile"]} if "framing_profile" in m else {}),
                "item_type": m["item_type"], "sku": m["sku"], "note": m["note"],
                "uploaded_slots": [s for s in m["station"]["slots"] if s in m["photos"]],
                "framing_review": {k: v["framing_review"] for k, v in m["photos"].items()
                                   if "framing_review" in v},
                "edits": {k: {"version": v["listing_version"], "crop": v["crop"]}
                          for k, v in m["photos"].items() if v.get("listing_version")},
                "versions": {k: v["version"] for k, v in m["photos"].items()},
                "camera_connected": connected}

    def current(self):
        if not self.active:
            return self.state()
        d = session_dir(self.active)
        with session_lock(d):
            return self.state(read_manifest(d))

    def set_profile(self, profile, custom):
        d = session_dir(self.active)
        with session_lock(d):
            m = read_manifest(d)
            if m["station"]["unconfirmed"] or m["station"]["pending_capture"]:
                raise IntakeError(409, "wait for capture")
            m["framing_profile"] = profile
            if custom:
                m["station"]["custom"] = custom
            else:
                m["station"].pop("custom", None)
            write_manifest(d, m)
            if profile != "card":
                self.last_media = (m["id"], profile)

    def create(self, data):
        kind, sku = data.get("item_type"), data.get("sku")
        note, key = data.get("note", ""), data.get("client_request_id")
        if not isinstance(kind, str) or kind not in SLOTS:
            raise IntakeError(400, "choose baseball_card or memorabilia")
        pictures = data.get("pictures", False)
        if type(pictures) is not bool:
            raise IntakeError(400, "invalid pictures mode")
        custom = data.get("custom")
        if custom is not None and not valid_custom(custom):
            raise IntakeError(400, "invalid custom profile")
        profile = data.get("framing_profile")
        if "framing_profile" in data and profile not in PROFILES:
            raise IntakeError(400, "invalid framing profile")
        if not isinstance(sku, str):
            raise IntakeError(400, "enter a SKU such as AHA-0001")
        if not isinstance(note, str) or not isinstance(key, str) or not key.strip():
            raise IntakeError(400, "provide a client_request_id and a text note")
        if key in self.requests:
            d = session_dir(self.requests[key])
            with session_lock(d):
                m = read_manifest(d)
                if pictures != m["station"].get("pictures", False) or custom != m["station"].get("initial_custom"):
                    raise IntakeError(409, "request ID already used for another layout")
                if (kind, sku, note, profile) != (m["item_type"], m["sku"], m["note"], m["station"].get("initial_profile")):
                    raise IntakeError(409, "request ID already used for different details")
                return 200, self.state(m)
        if self.active:
            raise IntakeError(409, "finish or abandon the current session first")
        info = sku_info(sku)
        if not info["valid"]:
            raise IntakeError(400, f"enter a SKU such as {info['next_sku']}")
        if info["duplicate"]:
            raise IntakeError(409, "this SKU is already in intake or Inventory")
        station = {"client_request_id": key, "slots": SLOTS[kind].copy(), "current_slot": "front",
                   "slot_info": slot_info(kind, SLOTS[kind]), "skipped_slots": [],
                   "capture_seq": 0, "pending_capture": None, "upload_seq": 0,
                   "unconfirmed": None}
        if pictures:
            station.update(pictures=True, slots=[])
            add_picture(station)
        if custom:
            station.update(custom=custom, initial_custom=custom)
        if profile:
            station["initial_profile"] = profile
        m = create_session("desktop", kind, note, sku=sku, station=station,
                           **({"framing_profile": profile} if profile else {}))
        self.camera.clear()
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
                    self.camera.clear()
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
                s["current_slot"] = next_slot(m)
                if s.get("pictures") and not s["current_slot"]:
                    add_picture(s)
            elif s["unconfirmed"]:
                raise IntakeError(409, "wait for photo confirmation")
            elif action == "label":
                label = data.get("label")
                if not s.get("pictures") or not isinstance(slot, str) or slot not in m["photos"]:
                    raise IntakeError(400, "select a saved picture")
                if pending or data.get("version") != m["photos"][slot]["version"]:
                    raise IntakeError(409, "picture changed or capture pending")
                if not isinstance(label, str) or len(label) > 60 or (label and not label.isprintable()):
                    raise IntakeError(400, "enter up to 60 printable characters")
                m["photos"][slot]["label"] = label.strip() or slot.replace("_", " ").capitalize()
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
            elif action in ("select-slot", "add-slot", "skip-slot"):
                if pending:
                    raise IntakeError(409, "a capture is pending")
                skipped = s.setdefault("skipped_slots", [])
                if action == "add-slot":
                    if data.get("expected_count", len(s["slots"])) != len(s["slots"]):
                        raise IntakeError(409, "slot list changed, refresh before adding")
                    if s.get("pictures"):
                        add_picture(s)
                        write_manifest(d, m)
                        return self.state(m)
                    slot = next_extra(s["slots"], data.get("label", "detail"))
                    s["slots"].append(slot)
                    s["slot_info"] = slot_info(m["item_type"], s["slots"])
                    s["current_slot"] = slot
                elif slot not in s["slots"]:
                    raise IntakeError(400, "invalid slot")
                elif action == "skip-slot":
                    if s.get("pictures") or slot in m["photos"] or s["slot_info"][s["slots"].index(slot)]["required"]:
                        raise IntakeError(409, "only empty optional slots can be skipped")
                    if slot not in skipped:
                        skipped.append(slot)
                    if slot == s["current_slot"]:
                        s["current_slot"] = next_slot(m)
                else:
                    if slot in skipped:
                        skipped.remove(slot)
                    s["current_slot"] = slot
            else:
                raise IntakeError(404, "unknown station action")
            write_manifest(d, m)
            if action == "abandon":
                self.active = None
                self.camera.clear()
            return self.state(m)


def endpoint(method):
    @wraps(method)
    def handle(self):
        try:
            shell = self.command == "GET" and self.path == "/control"
            if self.path.startswith(CAMERA) and self.path != CAMERA + "heartbeat" and not TOKEN:
                raise IntakeError(403, "set INTAKE_TOKEN to enable remote camera")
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
        if self.path.startswith(CAMERA):
            return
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
        if hasattr(self, "frame_headers"):
            for key, value in self.frame_headers.items():
                self.send_header(key, value)
        if self.path == "/control":
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; connect-src 'self'; img-src blob:; "
                             "style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
                             "form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
        self.send_header("Content-Length", str(len(body)))
        if self.path == CAMERA + "frame":
            # A viewer can close the tab while a long poll is sleeping.
            with suppress(BrokenPipeError, ConnectionResetError):
                self.end_headers()
                if body:
                    self.wfile.write(body)
            return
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
        if self.path == CAMERA + "frame":
            with STATION_LOCK:
                camera = self.station().camera
                result = camera.latest(self.headers.get("X-Preview-Lease"), self.headers.get("X-After-Frame"))
                if result[0] == 200:
                    self.frame_headers = {"X-Frame-ID": str(camera.frame_id), "X-Sampled-Ms": camera.sampled}
                return result
        if self.path == "/control":
            return 200, Path(__file__).with_name("control.html").read_bytes()
        if self.path == "/station/next-sku":
            with STATION_LOCK:
                return 200, sku_info()
        if self.path == "/station":
            with STATION_LOCK:
                return 200, self.station().current()
        match = EDIT_ROUTE.fullmatch(self.path)
        if match:
            sid, slot = match.groups()
            d = session_dir(sid)
            with session_lock(d):
                return 200, crop_source(d, read_manifest(d), slot).read_bytes()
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
                if self.path.startswith(CAMERA):
                    return 200, station.camera.post(self.path[len(CAMERA):], payload, station)
                if self.path == "/station/next-sku":
                    return 200, sku_info(payload.get("sku"))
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
        if self.path == CAMERA + "frame":
            sampled = self.headers.get("X-Sampled-Ms")
            if sampled is not None and not re.fullmatch(r"[0-9]{13}", sampled):
                raise IntakeError(400, "invalid preview timestamp")
            data = self.read_body(FRAME_LIMIT)
            with STATION_LOCK:
                return 200, self.station().camera.image(self.headers.get("X-Preview-Lease"), data, sampled)
        edit = EDIT_ROUTE.fullmatch(self.path)
        match = edit or PHOTO_ROUTE.fullmatch(self.path)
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
            if edit:
                return 200, edit_listing(d, slot, data, self.headers)
            version = save_photo(d, slot, data, self.headers.get("X-Capture-Seq"),
                                 self.headers.get("X-Framing-Review"))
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
