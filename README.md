# Debris Highlighter (stage 1)

Live 4K camera view that circles small specks on the floor in neon green.

Build: run the **build-ipa** workflow (Actions tab) -> download the `DebrisHighlighter-ipa` artifact
(or pull it from R2 as `debris/DebrisHighlighter.ipa`) -> sign/sideload it like your other IPAs.

Using it
- Mount the phone on the vacuum handle, pointing at the floor ahead.
- Sensitivity: slide right to catch fainter specks, left if carpet/wood grain lights up.
- Max size: biggest blob (in px) still counted as a speck.
- Dim floor darkens the camera feed so the neon pops. Torch adds light in dark rooms.
- Dark only / Light only: crumbs are usually the opposite brightness of the floor, so picking one halves the false hits.
- Min size raises the smallest blob counted. Floor area ignores the top of the screen (walls, furniture).
- The status line shows blobs found and how many were thrown out as 'too busy' (texture, not a lone speck).
- Mask vacuum: tap it, drag a box over the vacuum head (it ignores that area completely). Tap again to clear.
- Crowd filter: blobs with lots of neighbors (texture, objects) are dropped; the status line shows 'crowd' count.
- Settings are remembered between launches.
- A speck must show up in 4 frames in a row before it gets a ring (kills flicker).

Stage 2 (not built yet): anchor specks in 3D with ARKit raycasts, edge arrows for off-screen
specks, and a "missed spot" haptic alert.
