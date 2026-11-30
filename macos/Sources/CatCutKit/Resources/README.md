# CatCut bundled content (S10)

Real, usable content shipped inside the app — no stock assets, no
copied presets, no filler. Everything here was generated from CatCut's
own engines or from ffmpeg test sources.

## LUTs/ — 26 .cube files, ~14.3 MB

Baked from the 12 filter presets in `FilterPresets.swift` with the
app's own grade math (`buildColorLUT` in `ColorGrade.swift`), in two
grids each:

- `17^3` (`<preset-id>.cube`, ~133 KB each) — fast preview.
- `33^3` (`<preset-id>-33.cube`, ~970 KB each) — export quality.
- `identity.cube` / `identity-33.cube` — neutral, no change.

The manifest is `BundledLUTs.files` in `ColorGrade.swift`; the S10
tests parse every file and check nodes against the Swift grade math.

## DemoMedia/ — 2 generated clips, ~4.0 MB

Clearly labelled built-in demo media so a new user can try the
timeline immediately, without importing anything:

- `demo-color-bars.mp4` (96 KB) — 5 s, 1920x1080, 30 fps, SMPTE
  colour bars + 440 Hz tone.
- `demo-test-pattern.mp4` (3.8 MB) — 5 s, 1920x1080, 30 fps,
  moving test pattern + 880 Hz tone.

Both were generated with ffmpeg test sources (`smptebars`,
`testsrc2`, `sine`). They contain no third-party footage or music.
The media-library seeding that surfaces them in the app on first
launch is a follow-up (needs a MediaLibrary change, out of S10 scope);
until then they live at `CatCut.app/Contents/Resources/…` inside the
installed app and can be imported like any file.
