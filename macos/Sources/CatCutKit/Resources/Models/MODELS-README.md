# Bundled AI models (S10)

Offline, on-device models shipped with CatCut macOS. Both are
pre-converted Core ML packages from their publishers' official
sources; no model is downloaded at runtime.

## Real-ESRGAN x4 — AI video upscale

- Package: `RealESRGAN_x4.mlpackage`
- Files: `Data/com.apple.CoreML/model.mlmodel` (66,857,221 bytes),
  `Manifest.json`
- SHA-256 (`model.mlmodel`):
  `6107dc417de87bf974e5b225a2632e2c78f2849265dc897981f482e922050ec9`
- Upstream: https://github.com/xinntao/Real-ESRGAN (BSD-3-Clause,
  Copyright 2021 Xintao Wang)
- Core ML conversion:
  https://huggingface.co/mlboydaisuke/Real-ESRGAN-x4-CoreML
  (conversion of the upstream weights by john-rocky / Daisuke Majima)
- Input: 512x512 RGB image; output: 2048x2048 RGB image (native 4x).
  CatCut tiles larger frames and box-averages down for 2x/3x targets.
- Used by: `SuperResolution.swift` (`CoreMLSuperResolution`),
  wired into `ExportUpscale.swift` (`SuperResolution.upscaleWithModel`).

## HTDemucs — AI source separation (vocals / drums / bass / other)

- Package: `HTDemucs_SourceSeparation_F32.mlpackage`
- Files: `Data/com.apple.CoreML/model.mlmodel` (609,766 bytes),
  `Manifest.json`, `Data/com.apple.CoreML/weights/weight.bin.part0`
  and `weight.bin.part1` (52,299,520 bytes each; the 104,599,040-byte
  `weight.bin` is split in two only because the GitHub Contents API
  refuses single files over 100 MB — the app reassembles the halves
  on first use and refuses any result whose SHA-256 does not match)
- SHA-256 (`model.mlmodel`):
  `790ed91e443ff3e446f1bac328a389b377f3656f0b09ac526817caa467aceeac`
- SHA-256 (`weight.bin`, reassembled):
  `508b3a0e3f9fd69db1e252ee120d5fc5cff742cad4a3bea9ccab42248f80efb3`
- SHA-256 (`weight.bin.part0`):
  `0f93d7301c57dcbf526a3ead08e000063ab42ab32da927a3de4b523a4b04af6d`
- SHA-256 (`weight.bin.part1`):
  `f9e8756278a27255dc6c44d10fd672c16691017ea301db6955b2ded639a03b95`
- Upstream: https://github.com/adefossez/demucs (MIT)
- Core ML conversion:
  https://huggingface.co/mlboydaisuke/HTDemucs-CoreML
  (conversion of the upstream `htdemucs` weights)
- Inputs: `spectral_magnitude` FP16 [1,4,2048,336] +
  `audio_waveform` FP16 [1,2,343980]; outputs: `freq_output`
  [1,16,2048,336] + `time_output` [1,8,343980]. 44.1 kHz stereo,
  7.8 s segments, 25% overlap, CPU-only (the model card warns that
  moving it to another compute unit can silently change the numerics
  or crash). Stem order: drums, bass, other, vocals.
- Used by: `SourceSeparator.swift` (`DemucsSeparator`, `DemucsDSP`).

## Licence note

Real-ESRGAN is BSD-3-Clause; Demucs is MIT. Full licence texts are
in the upstream repositories linked above; the attribution lines for
the repo-root `THIRD_PARTY_NOTICES.md` are part of the S10 report.
