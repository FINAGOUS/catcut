# CatCut bundled audio (S10)

Original synthesised audio, made for CatCut with numpy — no samples,
no recordings, no third-party material. **CC0: free to use for any
purpose, no attribution needed.** 48 kHz, 16-bit stereo WAV.

## Chord pads (8 s each)

- `pad-cmaj7.wav` — Cmaj7
- `pad-am7.wav` — Am7
- `pad-fmaj7.wav` — Fmaj7
- `pad-g7.wav` — G7

Detuned sine stacks with slow attack/release — bed music for titles
and voiceover.

## Drum loops (9.6 s each — 4 bars at 100 BPM)

- `loop-groove-a.wav` — four-on-the-floor kick, snare on 2 & 4.
- `loop-groove-b.wav` — syncopated kick pattern, open hat on the last 8th.

Kick (sine pitch-drop), snare (noise + 190 Hz body) and hats
(filtered noise) are all synthesised.

## Sound effects

- `sfx-whoosh.wav` (2 s) — filtered noise sweep, for transitions.
- `sfx-riser.wav` (2 s) — 200 → 1200 Hz sweep, for build-ups.
- `sfx-impact.wav` (1.5 s) — 60 Hz thump + noise burst.
- `sfx-click.wav` (0.1 s) — UI click.
- `sfx-pop.wav` (0.15 s) — pop blip.
- `sfx-chime.wav` (2 s) — 880 + 1320 Hz chime.

## Ambient beds (60 s each)

- `bed-dawn.wav` — slow C-major pad with drifting LFO.
- `bed-dusk.wav` — slow A-minor pad with drifting LFO.

The manifest is `BundledAudio.files` in `ColorGrade.swift`; the S10
tests check every file exists in the bundle and parses as a valid
48 kHz stereo WAV with real (non-silent) content.
