# CatCut macOS — native rewrite (S6 AI automation)

Swift + SwiftUI/AppKit + AVFoundation + VideoToolbox + Metal + Core Audio.
Zero third-party dependencies. macOS 14+, arm64. No decompiling, no copied
CapCut/FCP UI, music or fonts — everything here is our own implementation.

## Open in Xcode

Open `Package.swift` in Xcode (SPM opens natively; there is deliberately no
hand-written `.xcodeproj`). Or from the terminal:

```sh
swift build -c release --package-path macos
swift test --package-path macos
```

## Layout

```
macos/
  Package.swift                  Swift Package: CatCut (app) + CatCutKit + CatCutTests
  Sources/
    CatCut/main.swift            @main SwiftUI App; --smoke-test / --version
    CatCutKit/
      ProjectModel.swift         .catcut JSON v1 project model + atomic save + autosave
      MediaHash.swift            SHA-256 media hashing (CryptoKit)
      Docking.swift              AppKit docking manager + workspace presets
      Panels.swift               Four-zone shell: Media Library / Preview / Inspector / Timeline
      NativeBuffer.swift         Stride-derived native buffers (MemoryLayout<T>.stride)
      Recording.swift            ScreenCaptureKit recording (display/window/region, camera PiP overlay, mic + system audio, pause/resume, markers, per-recording diagnostics)
      RecordingPanels.swift      Recording panel + view model (source picker, start/pause/stop, live marker button, elapsed time, insert into timeline)
      AIAutomation.swift         AI automation engine (scene split, voice/music classification, subject tracking, 9:16 reframe, frame interpolation, Lanczos upscale + honest model-missing error, script-to-video, object tracking, clone effect, silence removal, Morph Cut)
      AIPanels.swift             AI automation panel + view model, wired into the docking shell
  Tests/CatCutTests/             ProjectModelTests / DockingTests / NativeBufferTests / RecordingTests / AIAutomationTests
```

## Project format (.catcut v1, shared with v2)

Single-file JSON, `format: "catcut-editor"`, `version: 1`. Too-old versions
refuse to read; future versions refuse to read *and* write; unknown fields
are ignored with a warning. Saves are atomic (temp file + move) with a
previous-version `<file>.bak` backup. Autosave writes a sidecar
`<name>.autosave.catcut` and never touches the main file. Media are external
references + SHA-256 hashes; `missingMedia` reports broken links by name.
macOS-only fields live under the `macos` namespace.

## Docking

SwiftUI has no `QDockWidget` equivalent, so panels are managed by an
AppKit-backed `DockingManager`: a panel is either docked in the main window
or floating in its own `NSWindow`, draggable to any screen. Closing a
floating window with the red button docks it back instead of losing it.
Workspace (frames + dock state + preset) is saved to UserDefaults and
restored on launch. Presets: Edit / Color / Audio / Dual-screen.

Dual-screen preset (user's spec): preview on the big screen, timeline on the
long bottom screen, media library + inspector docked in the main window on
that second screen above the timeline. With only one screen it degrades to
the Edit layout and records `dualScreenDegraded: true` instead of stacking
floating windows on top of each other. (The Mixer, Audio Effects and Subtitles panels arrived in S4;
the Color, Mask & Keying and Camera panels arrived in S3.)

## What is done / what is next

S0 scaffold, S1 media pipeline, S2 timeline, and S3 color & picture are
done: Metal colour pipeline (wheels/curves/HSL/LUT/scopes/HDR/colour
management/node grading), beauty + chroma/portrait keying, masks &
canvas, DogSC camera semantics (auto-zoom/screen 3D/cursor track),
stabilisation/denoise/360° basics, and three one-click presets.
S4 audio/subtitles/export is done: Roles mixing + mixer panel,
−16 LUFS normalization, denoise in the export chain, ducking, EQ /
compressor / audio-type presets / repair / voice change, vocal
separation v1 (centre-channel cancellation — NOT AI), beat detection
+ beat-cutting + Remix + alignment, in-timeline voiceover recording,
TTS voiceover (AVSpeechSynthesizer), 5.1/7.1 bus + stem export,
SRT/VTT/ASS sidecar + burn-in + dual subtitles, text-based cutting,
export presets (Douyin / Channels / Bilibili / 1080p / 4K / 8K,
H.264/H.265/ProRes, four bitrate tiers), export dialog, batch queue,
custom presets (JSON), pseudo-HDR preset, MP4 chapter muxing and
Spherical V2 injection that survives muxing. Auto-subtitle is a hook
only (honest error — no transcriber model is bundled); de-reverb v1
is not done (throws, by design).
S5 recording is done: ScreenCaptureKit screen/window/region capture,
camera picture-in-picture overlay (rounded corners), microphone +
system audio, pause/resume with gapless output timestamps, tap-to-mark
markers onto the timeline, a per-recording diagnostics JSON next to
each file, and a recording panel wired into the docking shell;
recordings import through the S1 media pipeline (probe + proxy +
thumbnail + waveform). S6 AI automation is done: scene split (frame
difference, threshold default 0.4), voice/music/silence classification
(local heuristics — low confidence is labelled unknown, never guessed),
subject tracking from the S3 Vision person mask (lost frames marked
lost), 9:16 reframe + follow camera (zoom 1.0–1.35, no push-in during
silence), block-motion-compensated frame interpolation 24→60 fps
(honestly labelled below Adobe quality), Lanczos video upscale to
1080p/4K (no AI super-resolution model is bundled — requesting one
errors honestly instead of faking it), script-to-video assembly
(templates + beat snap), colour-centroid / NCC object tracking (lost
frames marked lost), clone effect (fixed-mask split-screen), one-click
silence removal / 0.3x compress (subtitles, markers and clips shift;
beat points do NOT shift — the panel warns to re-detect beats), and
Morph Cut (interpolated jump-cut transition, preview stays a hard cut,
effect on export only). Still to come: S7 final regression.

## CI

`.github/workflows/macos-build.yml` (manual trigger): `swift build -c release`
+ `swift test`, assemble `CatCut.app` (ad-hoc signed), smoke-test it with
`--smoke-test`, build a UDZO `.dmg` with `hdiutil`, mount the DMG and launch
the app from it, then upload the DMG as a **private workflow artifact**
(no Release, ever).

## Known limits (honest)

- The GitHub runner has no GPU: hardware decode/encode paths can only be
  compile-checked + soft-fallback tested in CI. Real 8K/GPU behavior must be
  verified on Simon's Mac.
- Panel drag-to-dock (dragging a floating window onto the main window) is
  not implemented in S0; dock/float is via the panel header buttons, the
  Panels menu, and the Workspace menu. Floating windows drag across screens
  natively, as ordinary macOS windows.
