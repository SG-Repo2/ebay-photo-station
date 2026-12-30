# Station camera acceptance · Slice B3.1

Run these checks with Sean on a disposable station when physical testing is assigned.
Use the README’s disposable setup with the updated server and controller, a fresh
private token, blank props and synthetic labels. Keep the watcher and live intake
out of the test. Install the updated app over the existing app with the same
bundle ID. Never uninstall to troubleshoot.

## B3.1 framing and preview

1. Fix the overhead mount and pair the shutter only to the camera phone.
   Ensure the rear wide camera is active and the torch is off. Open Settings
   on the Mac, connect, reopen and verify a blank token field. Clear and
   reconnect. Confirm no logo or second item selector.
2. Check saved B3 profiles first. Reset Landscape for inspection without
   saving over calibration. The new guide spans 23–67% vertically. The bottom
   30% is marked for tripod legs. Verify actual leg clearance, wall, all four
   item edges and breathing room on both the live preview and listing JPEG.
   Record the measured lower edge and adjust the rig if needed. Reject clipping.
3. Drag the mint box, sides and corners slowly, then rapidly. Release outside
   the canvas. Test aspect lock, nudge and Shift + arrows, the red edge,
   zoom ramps and advanced sliders. Verify no jumping or blank frames and
   that the phone converges to the final edit. Check overlap and rotation
   warnings. Verify typing in SKU or Note leaves framing unchanged.
4. Try Save As with the suggestion and a renamed profile. Switch away and
   back, reload, restart the app and check guide, aspect, zoom, focus,
   exclusion and inset. Verify custom rename/delete only on a disposable
   profile. Confirm the three built-ins still load independently.
5. Sync clocks. Compare phone fps, browser fps, kb/s, age and rate reason
   under normal conditions and Low Power Mode. Interrupt Wi-Fi for over four
   seconds. Expect a retained stale frame and automatic recovery with the
   latest frame. Check that Stop and hiding the tab clear it. Record any
   thermal or upload slowdown separately from browser-only drops.

## Capture and recover

- Confirm Picture 1 alone can be sent. Start a second item, press the
  shutter through Picture 5 and add another on the Mac and phone. Fill out
  of order. Retake and rename a saved picture. Check stable IDs, ordered
  labels, one version change per retake and no omissions prompt.
- Open a thumbnail, trim a synthetic contact line and compare Before/After.
  Try rotation, presets, Copy previous, Apply to all and Reset. Verify
  unchanged source bytes, full phone originals and the latest listing at
  each manifest file path. Try a retake with an editor open and verify
  stale writes fail. Send and inspect ordered photos and `awaiting_muse`.
- Separately resume an old disposable named-slot session. Verify original
  required slots, optional skip, Detail/Page extras and recovery still work.
- Interrupt Wi-Fi during a disposable upload, then restart the disposable
  server on the same port and storage. Verify one capture, one confirmed
  version, and no second exposure. Check the app container for the untouched
  original, matching listing crop and both versions of a retake.
- Compare each Mac image to the phone’s mint frame. Check orientation, sharpness,
  item edges, margin, tape, contact lines, wall and every part of the tripod.
  Turn the phone and verify a calibration warning before saving a new profile.
  Record any mismatch and retake before sending. Check both preview orientations.
  The red band is manual. No image recognition checks the actual contents.

## Retention and review

The Mac receives the listing JPEG only. Under the app’s
`Library/Application Support/Station/<session-id>/`, each new shot has
`<slot>-<uuid>.jpg` and `<slot>-<uuid>-listing.jpg`. A retry uses the saved
listing bytes. Old pending journals retain their original upload behavior.
Files stay on the phone after completion, abandonment and retakes, with no
automatic deletion or device backup. Export and verify the originals separately
before any approved cleanup. Monitor free space.

On the updated Mac each cropped photo has a `framing_review` value. **check**
means inspect manually, **uncalibrated** means confirm the orientation and
calibration, and **retake** means the marked rig zone overlaps the crop.
These flags do not prevent capture or send. Review every photo before sending.

## Slice B2 · Laptop preview and calibration

Use an updated disposable server and matching phone build on a trusted private
network. Set a fresh nonempty intake token on both. Preview and camera controls
require the token even on loopback. HTTP is unencrypted. Keep the watcher off.
Check pending recovery before switching servers. Use the tripod in its final
position, blank props and no tape.

1. Leave Station in the foreground. On the Mac open `/control`, enter the token
   and select **Show live camera**. Verify **Live on Mac** on the phone. Only
   one tab controls preview. If the camera is idle, select Card. Start a session and verify
   preview reconnects with the setup selection.
2. From the laptop try 1×, 2× and 3× if enabled. For this mount start around
   3×. Compare the phone image and reported zoom with the laptop. **Max safe**
   uses the device’s video upscale threshold. Check actual still sharpness
   separately. Try the slider and ±0.1× buttons. Check unavailable presets
   against the reported device limits.
3. Click a detailed corner on the live image to refocus and meter. Clicks
   release the lock. Let the lens settle and lock focus and exposure. Compare
   the point in portrait and landscape. Adjust all four dashed edges, inset and
   red exclusion strip. Verify red overlap warns and disables Save. Leave space
   for the whole prop inside mint. Save Card. Switch to Portrait and
   Landscape, repeat and save separately. Reset loads defaults for inspection.
   Save to persist them. Check all three profiles after relaunch and verify rotation
   prompts recalibration. The Mac mirrors the active phone profile in memory.
4. Start a card. Enable preview and shoot front and back using only the shutter.
   Check exactly one thumbnail and advance per press. Compare the saved crop
   with mint and check all edges for tripod, wall, glare and tape. Select a
   retake and try desktop Capture. Attempt zoom while a capture is pending and
   while confirming a photo. Verify no mid-shot change or duplicate. Repeat
   the six-photo and recovery checks above with preview enabled.
5. Check **Stop preview**, hiding the tab, closing it, backgrounding the phone
   and abandoning a disposable session. Confirm uploads of preview JPEGs stop.
   Frames expire after two seconds and an unrenewed viewer expires after four.
   Check temporary storage and the manifest for only intentional still photos.
   Verify the app still captures with preview off.
6. Record device, orientation, reported fps and JPEG kb/s, and compare equal
   ten-minute runs with preview off and on at fixed brightness and charge
   conditions. Use Xcode Instruments for app CPU and energy and record battery
   percentage change off charger. Note thermal state, latency, focus and any
   missed shots. Repeat under Low Power Mode. Sync the two clocks. Record typical and worst frame age.
   Aim for 8–12 fps and typical age under 250 ms, ideally under 150 ms.
   Check reduced cadence under heat, low power and slow Wi-Fi. Interrupt
   the frame stream for over two seconds and check the stale warning. Resume
   and verify the newest image appears with no backlog. Treat simulator and
   loopback numbers separately from physical results.

### Synthetic timing reference

On Mac loopback, headless Chrome generated 640 × 480 synthetic JPEGs at
quality 0.5 for 8.1 seconds per run. A frame number encoded in the pixels
linked the pre-encode timestamp to the first canvas draw of each distinct
frame. Both runs used disposable intake and token authentication.

| Controller and sender cadence | Distinct frames | Median age | 95th percentile |
| --- | ---: | ---: | ---: |
| B2 at 320 ms | 26 | 204 ms | 343 ms |
| B3 at 100 ms | 80 | 13 ms | 18 ms |

This single comparison includes browser JPEG encoding, HTTP relay, decode
and drawing. It excludes camera acquisition, phone encoding, Wi-Fi and display
scanout. Repeat the physical measurement above before accepting LAN latency.

## B3 orientation pass

1. Keep the mount fixed. On the laptop switch with buttons and 1/2/3, zoom
   with +/− and nudge with arrows. Check that typing in SKU and Note is safe.
   Watch both previews during a zoom ramp and at the cap. Verify guides,
   actual zoom, lock, focus reticle and calibration status agree. Check that
   reset and save affect only the selected profile.
2. Shoot a portrait pressbook or still, a landscape press kit or open folder,
   then a card front and back at saved zoom. Use blank stand-ins. Compare the
   listing JPEG and retained original for each. Check upright text, correct
   aspect, centered edges and even margin. Reject clipping, tripod, wall,
   tape or contact lines. Record the framing review flag and any mismatch.
3. Switch profiles within one session. Verify identical SKU, item type, slot
   order, current slot and versions. Check one flash and one thumbnail update
   per shutter or desktop upload. Retake, add a slot and repeat the recovery
   test. Reopen the controller and verify the last selected profile.
