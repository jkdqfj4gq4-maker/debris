# Debris Highlighter (stage 1)

Live 4K camera view that circles small specks on the floor in neon green.

Build: run the **build-ipa** workflow (Actions tab) -> download the `DebrisHighlighter-ipa` artifact
(or pull it from R2 as `debris/DebrisHighlighter.ipa`) -> sign/sideload it like your other IPAs.

Using it
- Mount the phone on the vacuum handle, pointing at the floor ahead.
- Sensitivity: slide right to catch fainter specks, left if carpet/wood grain lights up.
- Max size: biggest blob (in px) still counted as a speck.
- Dim floor darkens the camera feed so the neon pops. Torch adds light in dark rooms.
- A speck must show up in 3 frames in a row before it gets a ring (kills flicker).

Stage 2 (not built yet): anchor specks in 3D with ARKit raycasts, edge arrows for off-screen
specks, and a "missed spot" haptic alert.
