# Station camera acceptance · Slice B

Run these checks with Sean on a disposable station when physical testing is assigned.
Use the README’s disposable setup with the updated server and controller, a fresh
private token, blank props and synthetic labels. Keep the watcher and live intake
out of the test. Install the updated app over the existing app with the same
bundle ID. Never uninstall to troubleshoot.

## Calibrate each box

1. Mount the camera phone, choose the final orientation, and keep the stage and
   tripod fixed. Pair the Bluetooth shutter only to this phone. Confirm the
   camera is using the rear wide lens and the torch stays off.
2. While idle, open the viewfinder button. Pick **Card**, then **Memorabilia**
   in a separate pass. During a session the Mac selects the mode. Each mode
   stores a single calibration. Recalibrate after rotation or moving the rig.
3. Try 1× and a higher enabled preset. Check that magnification changes, read
   the actual zoom, and record any unavailable presets. Tap the item to set
   the autofocus and exposure point. Let the camera settle.
4. Align the dashed edges to the tape. Adjust **Inset** so the mint crop stays
   inside the tape with visible background around the entire item. Choose the
   edge nearest the rig or wall and widen the red exclusion band. Deliberately
   overlap the crop and verify the red warning. Move clear, then save. If the
   rig covers the prop, move the rig and recalibrate. Do not clip the item.
5. Relaunch, select each mode and verify the guide, inset, exclusion and zoom.
   In session, tap the lock after focus settles and check focus and brightness
   remain steady. Unlock and refocus. The lock resets on camera restart or a new
   session. Controls depend on the hardware.

## Capture and recover

- Shoot a card front and back using only the paired shutter. Check one advance
  per press and finish on the Mac without a missing-photo dialog. On another
  card shoot corners and serial, then add Detail. Try skipping and reselecting
  an optional slot from the phone.
- Shoot all four memorabilia views, add Detail on the Mac and Page on the phone.
  Use desktop Capture for one photo. Select an extra on the phone and retake.
  Check that only its version changes. Verify the ordered six-photo manifest
  reaches `awaiting_muse` with the correct SKU and type.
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
position, the outer tape if present, and blank props. No inner tape is needed.

1. Leave Station in the foreground. On the Mac open `/control`, enter the token
   and select **Show live camera**. Verify **Live on Mac** on the phone. Only
   one tab controls preview. If the camera is idle, select Card. An active
   session chooses its own mode. Reopen preview after changing sessions.
2. From the laptop try 1×, 2× and 3× if enabled. For this mount start around
   3×. Compare the phone image and reported zoom with the laptop. **Max safe**
   uses the device’s video upscale threshold. Check actual still sharpness
   separately. Try the slider and ±0.1× buttons. Check unavailable presets
   against the reported device limits.
3. Click a detailed corner on the live image to refocus and meter. Clicks
   release the lock. Let the lens settle and lock focus and exposure. Compare
   the point in portrait and landscape. Adjust all four dashed edges, inset and
   red exclusion strip. Verify red overlap warns and disables Save. Leave space
   for the whole prop inside mint. Save Card Profile. Switch to Memorabilia
   while idle, repeat and save separately. Reset loads defaults for inspection.
   Save to persist them. Check both profiles after relaunch and verify rotation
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
   missed shots. Repeat under Low Power Mode. Target about 3 fps normally,
   with reduced cadence under thermal or power pressure. Treat simulator and
   loopback numbers separately from physical results.
