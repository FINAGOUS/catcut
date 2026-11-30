# CatCut bundled content (S10)

Real, usable content shipped inside the app — no stock assets, no
copied presets, no filler. Everything here was generated from CatCut's
own engines, synthesised here, or rendered at build time.

## LUTs/ — 26 .cube files, ~14.3 MB

Baked from the 12 filter presets in `FilterPresets.swift` with the
app's own grade math (`buildColorLUT` in `ColorGrade.swift`), in two
grids each:

- `17^3` (`<preset-id>.cube`, ~133 KB each) — fast preview.
- `33^3` (`<preset-id>-33.cube`, ~970 KB each) — export quality.
- `identity.cube` / `identity-33.cube` — neutral, no change.

The manifest is `BundledLUTs.files` in `ColorGrade.swift`; the S10
tests parse every file and check nodes against the Swift grade math.

## Presets/ — 3 JSON catalogues, ~31 KB

Human/tool-readable catalogues of the preset libraries, transcribed
from the Swift sources: `filter-presets.json` (12),
`transition-presets.json` (8), `title-templates.json` (14). The S10
tests cross-check every id/name/category/blurb and key numeric field
against the Swift lists.

## Audio/ — 14 synthesised WAVs, ~34.4 MB

Original synthesised audio, made for CatCut — no samples, no
recordings, no third-party material. **CC0, free to use.** 48 kHz,
16-bit stereo. See `Audio/ABOUT-AUDIO.md` for the list. The manifest is
`BundledAudio.files` in `ColorGrade.swift`; the S10 tests check every
file parses as a valid WAV with real (non-silent) content.

## SampleMedia/ — demo clips

Clearly labelled built-in demo media so a new user can try the
timeline immediately, without importing anything.

Committed (small, H.264):

- `demo-color-bars.mp4` (96 KB) — 5 s, 1920x1080, 30 fps, SMPTE
  colour bars + 440 Hz tone.
- `demo-test-pattern.mp4` (3.8 MB) — 5 s, 1920x1080, 30 fps,
  moving test pattern + 880 Hz tone.

Both were generated with ffmpeg test sources (`smptebars`,
`testsrc2`, `sine`). They contain no third-party footage or music.

Rendered at BUILD TIME (4K ProRes 422 LT, video-only, ~90 s total —
the bulk of the installed size; never committed to git, too big for
the Contents API and for a sane clone):

- `demo-4k-color-bars.mov` (30 s) — colour bars + sweeping line.
- `demo-4k-gradient-motion.mov` (30 s) — animated gradient + moving circle.
- `demo-4k-countdown.mov` (15 s) — 6..1 countdown leader.
- `demo-4k-noise.mov` (15 s) — animated grain, for testing denoise.

They are drawn frame-by-frame with CoreGraphics and encoded with
AVFoundation by the `Generate 4K ProRes demo media` step in
`.github/workflows/macos-build.yml`, dropped into the resource bundle
before the .app is assembled. The manifest is
`BundledLUTs.generatedSampleMediaFiles` in `ColorGrade.swift`; the
workflow's install self-test verifies all four inside the installed
app (XCTest must not require them — they do not exist at test time).

## Models/ — NOT this agent's area

`Resources/Models/` (Whisper / Demucs / super-resolution models) is
owned by a separate agent. Do not add, move or delete anything there.

## Surfacing in the app

The media-library seeding that surfaces the demo clips and audio in
the app on first launch is a follow-up (needs a MediaLibrary change,
out of S10 scope); until then they live at
`CatCut.app/Contents/Resources/…` inside the installed app and can be
imported like any file. The LUTs are reachable through
`BundledLUTs.bundledLibrary()` (LUT library), the presets through
their Swift lists.
