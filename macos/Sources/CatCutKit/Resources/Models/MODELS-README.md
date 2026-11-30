# Bundled AI models (S10)

Offline, on-device models shipped with CatCut macOS. Both are
pre-converted Core ML packages from their publishers' official
sources; no model is downloaded at runtime.

## Real-ESRGAN x4 — AI video upscale

- Package: `RealESRGAN_x4.mlpackage`
- Files: `Data/com.apple.CoreML/model.mlmodel.part0` … `part3`
  (16,714,306 / 16,714,306 / 16,714,306 / 16,714,303 bytes — the
  66,857,221-byte `model.mlmodel` split in four only because the
  GitHub Contents API refuses single files over ~50 MB; the app
  reassembles the parts on first use and refuses any result whose
  SHA-256 does not match), `Manifest.json`
- SHA-256 (`model.mlmodel`, reassembled):
  `6107dc417de87bf974e5b225a2632e2c78f2849265dc897981f482e922050ec9`
- SHA-256 (`model.mlmodel.part0`):
  `49461425595252844105cc63609c12fb184e2f012e44697e847399775c100546`
- SHA-256 (`model.mlmodel.part1`):
  `eb86fb8e88f25c5b6fa07ca955ec9a92d66e8c08c3d81379dadc728d3c8bfeb6`
- SHA-256 (`model.mlmodel.part2`):
  `332d46f5c9d03dd77ed0aa6b7641c4e4328eefa4b7fbce0ca6b0db0229036548`
- SHA-256 (`model.mlmodel.part3`):
  `190b2f56b857c0003ce2f2b17b8ce973fdfa05955f783609445c509c22573d91`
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
  … `part5` (17,433,174 / 17,433,174 / 17,433,174 / 17,433,174 /
  17,433,174 / 17,433,170 bytes; the 104,599,040-byte `weight.bin`
  is split in six only because the GitHub Contents API refuses
  single files over ~50 MB — the app reassembles the parts on
  first use and refuses any result whose SHA-256 does not match)
- SHA-256 (`model.mlmodel`):
  `790ed91e443ff3e446f1bac328a389b377f3656f0b09ac526817caa467aceeac`
- SHA-256 (`weight.bin`, reassembled):
  `508b3a0e3f9fd69db1e252ee120d5fc5cff742cad4a3bea9ccab42248f80efb3`
- SHA-256 (`weight.bin.part0`):
  `3b662c6817e3ecdb05068760b08fc8bcebdf7695ccef9c05fb0b7e9d4e755112`
- SHA-256 (`weight.bin.part1`):
  `ddf219aaa3a66e63523b6334fb3004738065d3cd1575355a7af5f0455685efd5`
- SHA-256 (`weight.bin.part2`):
  `0fc4ca3bae3a5a7a0dd7bc0edffa3f0d1369e33fabe039c0be4c1bd47c8c2988`
- SHA-256 (`weight.bin.part3`):
  `1ed0b1397848f30e0963df57308ba4bb76d48c7b55a66b0caecacd7ceddc1a95`
- SHA-256 (`weight.bin.part4`):
  `3517432caf108a15aeace5559967497d886c68e3bf637a417b9b05340d0fb135`
- SHA-256 (`weight.bin.part5`):
  `adff954b2c9777365071bfcc7735bf084f2f4efd91cf3fdb5d23889ec5332efb`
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
