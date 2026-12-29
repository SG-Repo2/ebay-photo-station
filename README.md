# Art House Capture

The primary setup pairs a **desktop web controller on the Mac** with an
overhead camera-only iPhone and a detachable Bluetooth volume-up shutter.
The Mac serves the controller and owns session state. The camera phone will
keep the original photos, show a preview and upload JPEGs over the trusted LAN.

**Available now (DESKTOP-01)** — The Mac controller, persistent station API
and isolated integration tests. The camera-station client, custom-app shutter
handling, Xcode build and physical tests are next (DESKTOP-02). Sean verified
the shutter raises volume and triggers Apple Camera. Pair it only to the
camera phone. Apple Camera alone cannot upload into this station.

## Run the desktop controller

From the repository root on the Mac, run the standard-library server with Python 3.

```sh
python3 -B server/intake.py --host 127.0.0.1 --port 8787
```

Open [the controller](http://127.0.0.1:8787/control) in a browser. This uses
the real local intake directory. For disposable testing use the isolated suite
below. Stop the server with Ctrl-C. Refreshing the page or restarting the
server resumes the current station session.

1. If authentication is configured, select **Token** and enter the intake
   token. Select **Clear** to forget it. The page uses tab-scoped
   `sessionStorage` and sends the token as a header, never in a URL.
2. Choose Baseball card or Memorabilia, enter the physical label's sequential
   `AHA-####` SKU and an optional note, then select **Start session**.
3. The Mac shows the current slot. **Capture** or **Space** queues a request.
   With no station client connected it will stay pending. Use **Cancel pending
   capture** to withdraw it. A camera heartbeat indicates recent contact,
   not a successful shot or Bluetooth pairing.
4. A camera upload and confirmation advance to the first missing slot. Select
   an uploaded thumbnail to review and retake it. These are saved JPEGs,
   not a live stream. Keep originals until the Mac confirms completion.
5. **Send to Muse** requires all four photos unless you explicitly confirm
   the listed omissions. At least one photo is required. The Mac sets
   `awaiting_muse`. Drafting and publishing are not implemented. Nothing
   posts to eBay without Sean's explicit approval for that item.
6. To stop without sending, **Abandon session** and confirm. This closes
   the session and retains its files. It releases the SKU for a fresh attempt.

### Network boundary

Use loopback or a trusted private LAN only. The default host listens on all
interfaces, so always specify `--host`. For future phone testing, bind to
the Mac's specific LAN address and open `http://<mac-lan-address>:8787/control`
on the Mac. **Set INTAKE_TOKEN before binding to a LAN address** using a
private environment variable. Never expose intake publicly or configure
router port-forwarding. HTTP does not encrypt photos or tokens.

The static `GET /control` shell contains no session data and is available
so the browser can ask for a token. When `INTAKE_TOKEN` is set, every API
request including health, heartbeat and JPEG reads requires `X-Intake-Token`.
The mock client reads the same environment variable. Existing iOS fallback
screens still need token configuration.

## Station API

Send POST bodies as JSON objects. Use the returned `id` for the session.
One server process owns the intake directory. The station's manifest holds
the SKU, note, item type, slot order, selection, capture and upload counters,
pending work and status. At startup the server rebuilds its active session
and request index from `intake/station-*/manifest.json` on first use.
Only one station manifest may be `capturing`. Legacy uploads remain independent.

| Request | Behavior |
|---|---|
| `GET /station` | Poll about once per second. Idle returns a null `id`. Active responses include `status`, `item_type`, `sku`, `note`, `slots`, `current_slot`, `uploaded_slots`, per-slot `versions`, `capture_seq`, `pending_capture`, `upload_seq`, `unconfirmed` and `camera_connected`. |
| `POST /station/sessions` | Send `item_type`, `sku`, optional `note` and a unique nonempty `client_request_id`. First create returns 201. Replaying identical details returns the original session with 200, even after finish. A changed payload for that ID, a conflicting active session or reused completed SKU returns 409. |
| `POST /station/camera/heartbeat` | Send `{}` every couple seconds. Connection status expires after five seconds or restart. No device identity is stored. |
| `GET /sessions/<id>/photos/<slot>` | Read the original JPEG for a manifest-backed slot. The browser scales it for thumbnails and refreshes on version changes. |

Use these POST actions under `/station/sessions/<id>/`.

| Action | JSON and semantics |
|---|---|
| `select-slot` | `{"slot":"front"}` selects a shot or retake while no capture is pending. |
| `capture` | `{"slot":"front"}` guards against stale selection. Returns `pending_capture` with `seq` and `slot`. Repeated clicks share the pending request. |
| `cancel-capture` | `{"capture_seq":1}` cancels that pending command before upload. |
| `photo-complete` | After PUT, send `{"slot":"front","upload_seq":1,"capture_seq":1}`. Omit `capture_seq` for a shutter shot. Confirmation requires a fresh upload for this slot. Supplied counters must match. |
| `finish` | Send `{}` after confirmation or `{"allow_missing":true}` after explicit approval to omit slots. Pending work blocks completion. Replays preserve the timestamp and downstream status. |
| `abandon` | `{"confirm":true}` retains the folder and marks the session `abandoned`. |

**Camera contract for DESKTOP-02.** Deduplicate desktop commands by session ID
and capture sequence. Use the current slot for a shutter shot with no pending
command. PUT raw JPEG bytes to `/sessions/<id>/photos/<slot>`. Include
`X-Capture-Seq` for a desktop command so a late upload after cancellation is
rejected. Use the response's `upload_seq` in `photo-complete`. If `unconfirmed`
is set, resume confirmation for that upload instead of firing the shutter
again. Retrying the identical PUT before confirmation returns the same version.
After confirmation, read `/station` to reconcile a lost response. A null
`current_slot` means all slots are filled.

- `baseball_card` uses front, back, corners, serial.
- `memorabilia` uses front, back, detail, damage.

## Original intake API

```
GET  /health
POST /sessions                      {source: "iphone"|"pi"|"mock", note?: str} -> {id}
PUT  /sessions/<id>/photos/<slot>   raw JPEG bytes; slot = front|back|detail|damage|extra1...
POST /sessions/<id>/complete        -> manifest written, status=awaiting_muse
GET  /sessions                      list sessions + status
```

### Intake behavior and recovery

- POST accepts JSON objects up to 64 KiB. The optional source, item type and
  note must be strings. PUT accepts JPEGs up to 25 MiB. The server checks
  start, scan and end markers. It does not decode pixels or guarantee the
  entire file is valid. Card slots include `corners` and `serial`.
- Use one server process per intake directory. Retakes replace the same slot
  only while `capturing`. A closed session rejects PUT with 409. Repeating
  completion returns the existing status and leaves its timestamp unchanged.
  Legacy POST /sessions creates a separate ID for each request.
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

1. [x] Mac intake API and desktop controller
2. [ ] DESKTOP-02 camera-only iPhone mode, shutter support and physical tests
3. [ ] Muse watcher: new session -> identify + sold comps + draft.json -> approval card in chat
4. [ ] Publish step: Shelvio (manual publish tap) vs eBay Sell API (OAuth, business policies) vs browser
5. [ ] Pi hardware: Zero 2 W + Camera Module 3 + mount (~$150), swap `pi/capture.py` in
6. [ ] SKU/bin labels so sold items are findable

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

## Fallback capture modes

**Solo** uses the original single-phone capture or photo-picker flow.
**Dual-iPhone** keeps a handheld Remote and a mounted Camera. Both use
the original intake API and do not consume desktop commands. These Swift
sources still need an Xcode project, signing and physical verification.
Configure camera, photo library and local network usage descriptions,
Bonjour services and local HTTP access for the fallback app.

In dual mode, use the same app on both phones. Spare iPhone = Camera (tripod, fixed overhead,
AVCapture, shoots on command, uploads to intake). Main iPhone = Remote
(big capture button, auto-advancing slots, thumbnails, Send to Muse).
Link: MultipeerConnectivity (local WiFi/Bluetooth, no internet/account).
Info.plist needs: NSCameraUsageDescription, NSLocalNetworkUsageDescription,
NSBonjourServices = [_arthouse-cap._tcp, _arthouse-cap._udp].
Note: code is scaffold-grade, not yet compiled on a device — expect a
first-build fix pass in Xcode.
