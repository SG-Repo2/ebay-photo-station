# "The Projector" — Art House Capture station design

Concept: a 16mm film projector / darkroom enlarger, inverted. Instead of
projecting light down at a screen, the head *photographs* down at a lit stage.
Camera is fixed facing straight down — framing is identical every shot, which
is the whole point: no crooked listings, ever.

## Anatomy

- **Stage/base** — 16x16" plinth, matte white/grey interchangeable backdrops
  (white for cards, grey/black for pressbooks), printed registration guides:
  card outline (2.5x3.5"), 8x10 photo, 9x12 pressbook. Item goes in the box,
  shot is framed. Arcade capture button front-right, status LED strip front edge.
- **Column** — rear vertical extrusion (2020/2040 aluminum) or turned wood post
  for the vintage look, ~26" tall, with a rack gear or T8 lead screw inside.
- **Raise/lower axle** — horizontal axle through the column base with a hand
  crank (projector-style) driving the lead screw via bevel gears; head rides
  the column on a carriage. Detents / marked stops at preset heights:
  CARD ~7", PHOTO ~10", PRESSBOOK ~16" above stage. Optional v2: NEMA17
  stepper on the same axle, Pi drives head to the preset per item type.
- **Head** — projector-head housing (3D printed / bent sheet / wood) cantilevered
  over the stage. Front: lens barrel pointing straight down with the Camera
  Module 3 inside, LED ring light around the barrel (diffused, 5000K).
  Back of head: the Pi Zero 2 W lives there, vent slots like a projector lamp
  house, small status OLED optional. A decorative film-reel disc on the side
  of the head can hide the crank gear / cable spool — cable chain runs down
  the column so nothing snags as the head travels.
- **Lighting** — LED ring for fill + two dimmable LED bars under the head
  angled 45° to kill glare on glossy cards/slabs. Cross-polarization film
  over lights + lens = optional pro move for slab glare.

## Why fixed-down + height presets works (Camera Module 3, ~75° FOV)

Coverage width ≈ 1.53 x height. Card 3.5" tall fits at ~5" (use 7" w/ margin),
8x10 photo at ~10", 9x12 pressbook at ~14-16". Autofocus handles the rest;
height presets make framing + exposure repeatable, so Muse's identifier
agent sees consistent images and condition flaws (corners/edges) compare
across items.

## Build order
1. Ugly functional: extrusion column + printed carriage/head + crank lead screw
2. Lighting + stage guides, tune exposure presets per item type in pi/capture.py
3. Pretty shell: projector styling, reel disc, crank handle, paint/brass details

## Sourcing (cheap DIY)
- Shell/head donor: thrift/Marketplace 8mm or slide projector ($1-20 local Chicago
  listings seen Dec 29, 2026: Kodak Brownie 500, Keystone 8mm). Gut it, keep shell+reel.
- Chassis alternative: used darkroom enlarger = column+carriage+base already solved;
  scarcer locally, watch Marketplace/eBay local pickup.
- Home Depot/Lowe's: plywood/MDF offcuts (cull bin), PVC pipe column alt, threaded
  rod + nuts (poor-man's lead screw), drawer slides, hinges, spray paint, LED shop light.
- Harbor Freight: clamps, casters, LED work lights, heat shrink, fasteners.
- Micro Center (Chicago): Pi, camera, SD, cables, LED strips, arcade button alt.
- Online small parts: T8 lead screw kit, 2020 extrusion, bevel gears, polarizing film.
- Dollar/thrift: backdrop foam board, desk lamps, lazy Susan (rotate item), storage bins.
