#!/usr/bin/env python3
"""Pi capture client (v2). Same intake API as the iPhone app.

On the Pi: pip install picamera2 gpiozero (usually preinstalled on Pi OS).
Without picamera2 it runs in mock mode using --mock-dir JPEGs, so the
upload flow can be tested on a laptop today.

Button: arcade button between GPIO17 and GND. Press = capture next slot
(front -> back -> detail -> damage), long-press / 5th press = complete+upload.
For now: run with --once to capture all slots from mock dir and upload.
"""
import argparse, json, os, sys, time, urllib.request
from pathlib import Path

SLOTS = ["front", "back", "detail", "damage"]

def req(method, url, data=None, ctype="application/json"):
    r = urllib.request.Request(url, data=data, method=method,
                               headers={"Content-Type": ctype,
                                        "X-Intake-Token": os.environ.get("INTAKE_TOKEN", "")})
    with urllib.request.urlopen(r) as resp:
        return json.loads(resp.read())

def capture_slots(mock_dir=None):
    """Return {slot: jpeg_bytes}. Real camera on Pi, files in mock mode."""
    if mock_dir:
        files = sorted(Path(mock_dir).glob("*.jpg"))
        return {slot: f.read_bytes() for slot, f in zip(SLOTS, files)}
    from picamera2 import Picamera2  # Pi only
    import io
    cam = Picamera2()
    cam.configure(cam.create_still_configuration())
    cam.start(); time.sleep(1)  # let autofocus/exposure settle
    shots = {}
    for slot in SLOTS:
        input(f"[{slot}] position item, press Enter to shoot... ")  # TODO: GPIO button
        buf = io.BytesIO()
        cam.capture_file(buf, format="jpeg")
        shots[slot] = buf.getvalue()
    cam.stop()
    return shots

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default=os.environ.get("INTAKE_SERVER", "http://localhost:8787"))
    ap.add_argument("--mock-dir", help="use JPEGs from this folder instead of the camera")
    args = ap.parse_args()
    shots = capture_slots(args.mock_dir)
    sid = req("POST", f"{args.server}/sessions",
              json.dumps({"source": "pi" if not args.mock_dir else "pi-mock"}).encode())["id"]
    for slot, data in shots.items():
        req("PUT", f"{args.server}/sessions/{sid}/photos/{slot}", data, "image/jpeg")
        print("uploaded", slot, len(data))
    print(req("POST", f"{args.server}/sessions/{sid}/complete", b"{}"))
