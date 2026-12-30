# Art House Capture

The primary setup pairs a **desktop web controller on the Mac** with an
overhead camera-only iPhone and a detachable Bluetooth volume-up shutter.
The Mac serves the controller and owns session state. The camera phone keeps
original JPEGs, shows a preview and uploads over the trusted LAN.

Open [the iPhone project](ios/ArtHouseCapture.xcodeproj) in Xcode. Station is
the default mode. Use the Station menu for Solo, Dual Camera or Dual Remote.
A successful build or a shutter that works in Apple Camera does not establish
that the custom app passes the [physical test](#physical-station-test).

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
interfaces, so always specify `--host`. For phone testing, bind to
the Mac's specific LAN address and open `http://<mac-lan-address>:8787/control`
on the Mac. **Set INTAKE_TOKEN before binding to a LAN address** using a
private environment variable. Never expose intake publicly or configure
router port-forwarding. HTTP does not encrypt photos or tokens.

The static `GET /control` shell contains no session data and is available
so the browser can ask for a token. When `INTAKE_TOKEN` is set, every API
request including health, heartbeat and JPEG reads requires `X-Intake-Token`.
The mock client reads the same environment variable. Solo and Dual Camera use the
same saved Mac address and Keychain token as Station.

## Set up the iPhone

1. Open `ios/ArtHouseCapture.xcodeproj` in Xcode. Choose the shared
   **ArtHouseCapture** scheme and the camera iPhone. The app targets iOS 17.2
   or later for [system capture events](https://developer.apple.com/documentation/avkit/avcaptureeventinteraction).
   The project includes both app and hosted XCTest targets. No generator or
   additional Swift packages are required.
2. Sean connects and unlocks the phone, handles Trust prompts, signs in under
   Xcode Settings → Accounts, and selects a Team with automatic signing under
   **Targets → ArtHouseCapture → Signing & Capabilities**. Use a unique bundle
   identifier if the placeholder is unavailable. Keep the same identifier
   across installs to preserve access to originals and Keychain.
3. Keep local signing values in the ignored
   `ios/ArtHouseCapture/Signing.local.xcconfig`. The shared config includes
   it when present. Use one assignment per line for `DEVELOPMENT_TEAM` and,
   if needed, `PRODUCT_BUNDLE_IDENTIFIER`. The Signing editor can also write
   these settings into the project. Check the diff and keep private values,
   signing identities, profiles and Xcode user data out of version control.
4. On the phone enable **Settings → Privacy & Security → Developer Mode**,
   restart and confirm. Run the app in Xcode. Handle any developer trust
   prompts on the phone. Allow Camera and Local Network access. If denied,
   change the permission under **Privacy & Security** and reopen Station.
5. Pair the liphisy shutter only to the camera phone. Forget it on the
   main phone if present. Allow the camera to settle on the lit stage.
   Rotate to the desired orientation before mounting the phone overhead.
   Flash and torch stay off.
6. In **Connect to Mac** or the gear, enter the Mac base URL, for example
   `http://mac.local:8787` with the actual Mac hostname and port, or use the
   Mac's private IPv4 address. Omit `/control`. Enter the same token on both
   devices. Tap **Test Connection** (checks `/health` and `/station`), then
   **Save**. The URL is local app preferences data. The token goes in the
   device-only Keychain for that address. Changing the URL clears the entry
   field. Use a nonempty token with no spaces on the LAN.
7. Leave Station in the foreground. It polls about every 750 ms and sends
   a heartbeat every two seconds. It keeps the display awake during a session.
   Settings, switching modes and backgrounding pause the station. Return
   to Station to resume. A pending desktop request for the selected slot
   takes priority over a simultaneous shutter or screen press. While a shot
   is being processed, extra presses are ignored.

### Disposable LAN setup

For physical testing, use only a trusted private network and a fresh temporary
directory. The following runs a copy of the unchanged server and controller
in a private test directory. Run in zsh at the repository root. Use the Mac's
specific Wi-Fi IPv4 address, which can be found in System Settings → Wi-Fi →
Details → TCP/IP. Keep the same directory and port for a restart test.

```zsh
test_root=$(mktemp -d)
mkdir "$test_root/server"
cp server/intake.py server/control.html "$test_root/server/"
read "mac_ip?Mac private Wi-Fi IPv4 address: "
read -s "INTAKE_TOKEN?Private test token: "
echo
export INTAKE_TOKEN
[[ -n "$INTAKE_TOKEN" && -n "$mac_ip" && "$mac_ip" != 0.0.0.0 ]] &&
  python3 -B "$test_root/server/intake.py" --host "$mac_ip" --port 8787
```

Open `http://<mac-lan-address>:8787/control` on the Mac. Enter the test token
via **Token**. Use the same address without the path on the phone. If the Mac
firewall asks about incoming connections, Sean handles that prompt. Stop the
test server with Ctrl-C and run `unset INTAKE_TOKEN` when finished. Keep
disposable data separate from the repository and live inventory.

### Framing and live preview

Choose the item type for the slot list, then select **Card**, **Memorabilia
Portrait** or **Memorabilia Landscape** for framing. Card items default to Card.
Memorabilia recalls the last media orientation in this tab and uses station
history in a fresh tab. An explicit override changes only framing. The Mac
stores optional `framing_profile` metadata and keeps `item_type` unchanged.
Older sessions without the field still work.

Use **Show live camera** with a configured token on both devices. One tab at
a time can control the camera. The phone also offers profile selection when
idle. During a session the Mac chooses the profile. From the Mac use **1/2/3**
in the order above, **+/−** to zoom and arrows to move the dashed guide.
Shortcuts leave text fields alone. Wait for the reported zoom to settle.
The maximum uses the camera format’s upscale threshold and device limits.
Check sharpness on the saved shot. Click the image to focus and meter, then
lock after settling. A different focus point releases the lock.

Keep all edges inside mint with a little background and clear of the red
exclusion band. **Save** stores the current profile on the phone. **Reset**
loads just that profile’s defaults for inspection. Save before switching if
you want to keep edits. The phone copies legacy card and memorabilia settings
to Card and Portrait on first load, preserving both old keys. Landscape starts
with a wide guide for a portrait-mounted phone. Profiles change crop geometry,
not phone rotation. Check the [physical checklist](ios/PHYSICAL-CHECKS.md)
before relying on a new setup.

The camera sends one preview JPEG at a time, targeting 10 fps at 640 pixels
wide, dropping to 480 and about 3 fps under heat, low power or slow uploads.
The Mac holds only the latest frame in memory. Browser reads long-poll for
a newer frame. The panel shows phone upload fps and approximate frame age
from phone sampling through browser decode. Sync both clocks first. A stalled
frame clears after two seconds. Capture and upload take priority. The flash
indicates a new upload and the thumbnail shows the actual listing crop.

### Physical station test

Use a blank card or non-inventory prop and disposable SKUs only.

1. Before starting an item, check that the phone shows **IDLE** and the Mac
   shows recent camera contact. Check preview framing and rotation.
2. Start Baseball card with a disposable SKU. Press the paired shutter once
   for each of front, back, corners and serial. Verify one new thumbnail and
   one advance per press. Check **COMPLETE**, then **Send to Muse**. Verify
   one manifest with all four slots and `awaiting_muse` in the test directory.
3. Start Memorabilia under a second SKU. Open phone settings, queue a desktop
   capture, cancel it, then close settings. Confirm no shot or slot advance.
   Use **Capture** or Space for one shot and the phone button for another.
   Select an uploaded slot, change the prop and retake it. Check only that
   thumbnail and version change.
4. Interrupt Wi-Fi or restart the disposable server mid-session. If a PUT
   already succeeded, verify confirmation resumes for the same version. Check
   for no duplicate session, repeated exposure or lost confirmed photo.
   Finish the remaining slots. Confirm the originals are present in the app
   container, including the earlier version of the retake.
5. If the paired shutter changes volume but fails to take a photo, verify
   the live preview and active slot first. The **Test volume-up fallback**
   switch is for a supervised physical test only. It replaces system capture
   handling until switched off or the app relaunches. Check one shot per
   press, baseline restoration, rapid presses and normal buttons after leaving
   Station. Volume HUD suppression and access to the system volume slider
   depend on iOS. Use the screen or desktop button if either method fails.

### Recovery and original retention

The phone reserves each desktop sequence in a per-session journal before
exposure and saves the original JPEG atomically under
`Library/Application Support/Station/<session-id>/` in its app sandbox.
There is **no automatic deletion**, even after confirmation, retakes,
cancellation, abandonment or finish. Keep enough free storage. Do not uninstall
the app to troubleshoot. The files are protected while locked and excluded
from backup. Review or export originals separately before any manual cleanup.

A failed PUT reuses the saved bytes. A server-side `unconfirmed` upload needs
only confirmation. The Mac commits the replacement JPEG and version at
successful PUT, rolls back a failed write, then advances on photo-complete.
The prior phone original remains available. If a capture was interrupted
before a JPEG was saved, cancel the pending desktop command and issue a new
one. A cancelled command cannot become a shutter retry. Review any interrupted
retake backups on the Mac using the recovery instructions below.

### Build and test

From the repository root, use an installed simulator destination. For example:

```sh
swiftc -frontend -parse ios/ArtHouseCapture/*.swift ios/ArtHouseCaptureTests/*.swift
xcodebuild -project ios/ArtHouseCapture.xcodeproj -scheme ArtHouseCapture -configuration Debug -destination 'platform=iOS Simulator,name=iPhone 16,OS=18.2' build
xcodebuild -project ios/ArtHouseCapture.xcodeproj -scheme ArtHouseCapture -configuration Debug -destination 'platform=iOS Simulator,name=iPhone 16,OS=18.2' -parallel-testing-enabled NO test
```

The tests use a fake camera, temporary originals and a simulated Mac.
Use the physical checklist above to verify hardware and Wi-Fi.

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
| `POST /station/sessions` | Send `item_type`, `sku`, optional `framing_profile` (`card`, `memorabilia_portrait` or `memorabilia_landscape`), optional `note` and a unique nonempty `client_request_id`. First create returns 201. Replaying identical details returns the original session with 200, even after finish. A changed payload for that ID, a conflicting active session or reused completed SKU returns 409. |
| `POST /station/camera/heartbeat` | Send `{}` every couple seconds. Connection status expires after five seconds or restart. No device identity is stored. |
| `GET /sessions/<id>/photos/<slot>` | Read the uploaded listing JPEG for a Station slot. The browser scales it for thumbnails and refreshes on version changes. |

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

**Solo** uses the original single-phone camera or photo picker. Configure
the Mac in Solo or Station before sending. **Dual · Camera** uses the saved
Mac connection and takes photos on command. Select **Dual · Remote** on the
handheld phone for the shutter, slot picker, thumbnails and Send to Muse.
The two phones communicate via MultipeerConnectivity. Use a trusted space
with just these peers. The camera accepts nearby invitations automatically.
Both fallback flows use the original intake API independently of the desktop
session. Finish any unsent work before switching modes.
