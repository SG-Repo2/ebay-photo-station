#!/usr/bin/env python3
"""Smoke-test the intake API with existing JPEGs. No phone/Pi needed.
Usage: python3 tools/mock_upload.py [--server URL] front.jpg [back.jpg ...]
Slots are assigned in order: front, back, detail, damage, extra1, extra2...
"""
import argparse, json, os, sys, urllib.request
from pathlib import Path

SLOTS = ["front", "back", "detail", "damage", "extra1", "extra2", "extra3", "extra4"]

def req(method, url, data=None, ctype="application/json"):
    r = urllib.request.Request(url, data=data, method=method,
                               headers={"Content-Type": ctype,
                                        "X-Intake-Token": os.environ.get("INTAKE_TOKEN", "")})
    with urllib.request.urlopen(r) as resp:
        return json.loads(resp.read())

ap = argparse.ArgumentParser()
ap.add_argument("--server", default="http://localhost:8787")
ap.add_argument("--note", default="")
ap.add_argument("photos", nargs="+")
args = ap.parse_args()

sid = req("POST", f"{args.server}/sessions",
          json.dumps({"source": "mock", "note": args.note}).encode())["id"]
print("session", sid)
for slot, p in zip(SLOTS, args.photos):
    data = Path(p).read_bytes()
    out = req("PUT", f"{args.server}/sessions/{sid}/photos/{slot}", data, "image/jpeg")
    print(" ", slot, out["bytes"], "bytes")
print(req("POST", f"{args.server}/sessions/{sid}/complete", b"{}"))
