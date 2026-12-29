# Art House Capture — eBay photo station prototype

Goal: photograph an item -> photos land in an intake folder -> Muse identifies it,
checks verified SOLD comps, drafts the listing -> Sean approves in one tap -> post to eBay.

## Key design decision: no Pi emulator

A Pi emulator (QEMU etc.) can't test the camera or GPIO button, which are the only
Pi-specific parts. So the capture client is swappable behind one small HTTP API:

- **v1 (now): iPhone app** (`ios/`) — better camera than the Pi anyway, zero hardware cost.
- **v2 (later): Pi client** (`pi/`) — same API, picamera2 + arcade button.
- **Intake server** (`server/`) — stdlib-only Python, runs on Sean's MacBook or Muse's VM.
  Saves each session to `intake/<session-id>/` with a `manifest.json`.
- **Muse step** — a watcher/cron checks `intake/` for `status: "awaiting_muse"`,
  drafts the listing, flips status to `awaiting_approval`. Nothing posts without Sean's go.

## API

```
GET  /health
POST /sessions                      {source: "iphone"|"pi"|"mock", note?: str} -> {id}
PUT  /sessions/<id>/photos/<slot>   raw JPEG bytes; slot = front|back|detail|damage|extra1...
POST /sessions/<id>/complete        -> manifest written, status=awaiting_muse
GET  /sessions                      list sessions + status
```

Use this server only on loopback or a trusted private LAN. The default bind
address listens on all interfaces. Specify `--host 127.0.0.1` for Mac-only
use or bind to the Mac's LAN address for phone testing. Never expose intake
publicly or forward its port. HTTP provides no transport encryption.
Setting `INTAKE_TOKEN` requires the matching `X-Intake-Token` header on every
request, including health checks. The mock client reads the same environment
variable. The phone still needs a token settings screen.

### Intake behavior and recovery

- POST accepts JSON objects up to 64 KiB. The optional source, item type and
  note must be strings. PUT accepts JPEGs up to 25 MiB. The server checks
  start, scan and end markers. It does not decode pixels or guarantee the
  entire file is valid. Card slots include `corners` and `serial`.
- Use one server process per intake directory. Retakes replace the same slot
  only while `capturing`. A closed session rejects PUT with 409. Repeating
  completion returns the existing status and leaves its timestamp unchanged.
  Creating a new session still creates a separate ID.
- Each file is replaced atomically. A manifest write failure rolls back the
  photo. A crash between replacements can leave an unlisted new photo or a
  retake with a hidden `photos/.<slot>.previous` backup. Completion blocks on
  a pending retake backup. Stop the server, preserve the folder and compare
  both images with the manifest before deciding which version to keep.
  Listing skips unreadable manifests and logs a warning.

### Safe integration tests

From the repository root, run the Python standard-library suite.

```bash
python3 -B -m unittest discover -s tests -v
```

It starts temporary loopback servers on automatically assigned ports and
runs the mock uploader with two synthetic JPEGs. It requires no running
server, real photos, tracker, external network or Xcode.

## Run it

```bash
# terminal 1 — Mac-only manual run, writes to the real intake directory
cd ebay-photo-station && python3 server/intake.py --host 127.0.0.1 --port 8787

# terminal 2 — smoke test without a phone
python3 tools/mock_upload.py --server http://localhost:8787 ~/path/to/front.jpg ~/path/to/back.jpg
ls intake/   # session folder with photos + manifest.json
```

iPhone: open Xcode, create an iOS App project named `ArtHouseCapture` (SwiftUI),
replace the generated Swift files with `ios/ArtHouseCapture/*.swift`, add
`NSCameraUsageDescription` + `NSPhotoLibraryUsageDescription` to Info.plist,
set the server URL in the app to your MacBook's LAN IP (e.g. http://192.168.1.20:8787),
run on device (camera doesn't work in Simulator; photo picker does).
Allow local-network permission when iOS asks. HTTP on LAN needs an ATS exception
in Info.plist for local networking (`NSAppTransportSecurity > NSAllowsLocalNetworking = true`).

## Listing draft schema (what Muse produces per session)

`intake/<id>/draft.json`:
```json
{
  "title": "<=140 chars, keyword-front-loaded",
  "category_hint": "Entertainment Memorabilia > ...",
  "condition": "Used - ...",
  "description": "...",
  "price_usd": 0.00,
  "best_offer_min_usd": 0.00,
  "shipping": {"weight_oz": 0, "dims_in": [0,0,0]},
  "sold_comps": [{"price": 0.00, "date": "YYYY-MM-DD", "url": "..."}],
  "confidence": "high|medium|low",
  "open_questions": ["e.g. is the pressbook complete/uncut?"]
}
```

## Roadmap

1. [x] Intake API + iPhone capture + mock/Pi clients (this scaffold)
2. [ ] Muse watcher: new session -> identify + sold comps + draft.json -> approval card in chat
3. [ ] Publish step: Shelvio (manual publish tap) vs eBay Sell API (OAuth, business policies) vs browser
4. [ ] Pi hardware: Zero 2 W + Camera Module 3 + mount (~$150), swap `pi/capture.py` in
5. [ ] SKU/bin labels so sold items are findable

## Baseball cards
Yes — item_type=baseball_card switches slots to front/back/corners/serial and
the identifier extracts player/year/set/card#/parallel/serial/graded.
Card gotchas handled in agent specs: parallel ID, fake RC claims, raw vs graded
comps, Standard Envelope economics, bundle-instead-of-list under ~$5 median.

## Dedicated agents
agents/01..06: identifier -> comps -> pricing -> listing writer -> QA -> publisher (gated).
Muse orchestrates them as subagents; pipeline/pipeline.py is the deterministic
bookkeeping (status/next). Each agent reads/writes JSON in the session folder,
so any step can be re-run or inspected. There is no public API to call your
personal Muse from your own code — the intake folder + watcher is the interface.
For a standalone app instead, Meta Model API (dev.meta.ai) gives model access,
but loses Muse's memory, tools, and eBay session.

## Excel tracker
tracker/build_tracker.py -> tracker/art-house-tracker.xlsx
Sheets: Dashboard (formulas), Inventory, Comps, Listings, Sales.
Machine columns sync from session JSON; manual columns (cost, bin, sold, fees,
notes) survive rebuilds. Status column has a dropdown incl. pc_keep for
White Sox PC cards that should never be listed.

## Dual-iPhone mode (no Pi, no camera purchase)
Same app on both phones. Spare iPhone = Camera (tripod, fixed overhead,
AVCapture, shoots on command, uploads to intake). Main iPhone = Remote
(big capture button, auto-advancing slots, thumbnails, Send to Muse).
Link: MultipeerConnectivity (local WiFi/Bluetooth, no internet/account).
Info.plist needs: NSCameraUsageDescription, NSLocalNetworkUsageDescription,
NSBonjourServices = [_arthouse-cap._tcp, _arthouse-cap._udp].
Note: code is scaffold-grade, not yet compiled on a device — expect a
first-build fix pass in Xcode.
