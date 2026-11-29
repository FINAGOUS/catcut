# macOS 编码支持矩阵（CatCut 原生版 S1）

> 口径：只写 CI 里实测过、或 Apple 官方文档明确写明的；其余一律标「未验证」。
> 底座：AVFoundation + VideoToolbox（Apple Silicon），零第三方依赖，**没有 FFmpeg**。
> CI runner 是 macOS-26 虚拟机、无 GPU：硬件解码/编码路径只做到代码就位 + 软解回退实测，
> 「硬件加速」在 runner 上**未验证**，待真机（Simon 的 Mac）验证。

## 1. 容器 × 编码（CI 实测，S1 测试套件）

| 容器 | 编码 | 位深 / 色度 | 状态（S1 CI） |
|---|---|---|---|
| MP4 / MOV | H.264 (avc1) 8-bit 4:2:0 | 8-bit / 4:2:0 | ✅ 探测、首帧解码、缩略图、720p/540p 代理、转码全过 |
| MP4 / MOV | HEVC (hvc1) 10-bit 4:2:0 | 10-bit / 4:2:0 | ✅ 探测、首帧解码全过（测试素材由 AVAssetWriter 在 runner 上生成；若编码器不可用则测试 XCTSkip 并如实上报） |
| MP4 / MOV | ProRes 422 (apcn) | 10-bit / 4:2:2 | ✅ 探测、首帧解码全过（测试素材由 AVAssetWriter 在 runner 上生成） |
| MP4 / MOV | H.264 10-bit 4:2:0 | 10-bit / 4:2:0 | 未验证（AVFoundation 可读，S1 无测试素材） |
| MP4 / MOV | HEVC 12-bit | 12-bit | ❌ 导入拒绝（`unsupportedBitDepth`），走一键转码；未在 CI 验证 |
| MP4 / MOV | VP9 / AV1 | — | ❌ 导入拒绝（`unsupportedCodec`），走一键转码；AV1 硬解在 M3+ 上存在，但容器支持是缺口，未验证 |
| MKV / WebM / AVI / FLV / WMV | 任意 | — | ❌ 容器不被 AVFoundation demux，导入拒绝（`unsupportedCodec`）；**一键转码也修不了这类文件**（转码本身也要 AVFoundation 能读源文件），这是明确的 FFmpeg-free 边界 |
| MP4 / MOV | ProRes Proxy / LT / HQ / 4444 | 10/12-bit | 未验证（4444 的 12-bit 不触发 bit-depth 拒绝；S1 无测试素材） |

## 2. 音频

| 容器内音频 | 状态 |
|---|---|
| AAC / ALAC / PCM / MP3（MP4/MOV 内） | ✅ 原生支持；波形生成实测（2s 440Hz 音调，100 桶峰值） |
| Opus / Vorbis / FLAC / DTS（MKV 内） | ❌ 随容器一起拒绝，走一键转码（同样受限于容器可读性，见上） |

## 3. 代理与转码

| 能力 | 实现 | 状态 |
|---|---|---|
| 代理 720p / 540p（H.264/AAC MP4） | AVAssetExportSession（`AVAssetExportPreset1280x720` / `960x540`） | ✅ CI 实测：1920×1080 源 → 长边 1280±2 / 960±2，时长 ±0.1s；小于档位的源不放大 |
| 代理默认开 | `ProxySettings.enabled = true` | ✅ 模型层已有；S1 接入素材库自动生成 |
| 缺失代理 | 硬错（`ProxyError.missingProxy`），绝不静默回原片 | ✅ 单元测试断言 |
| 导出前切回原始素材 | `originalURL(for:)` | ✅ 代码就位；导出功能本身是 S4 |
| 一键转码（H.264/AAC MP4 最高质量） | AVAssetExportSession（`AVAssetExportPresetHighestQuality`） | ✅ CI 实测：转码 → 重导入成功，`transcodedFrom` 记录原路径 |
| 优化媒体 ProRes 422 | AVAssetExportSession（`AVAssetExportPresetAppleProRes422`） | 代码就位，未在 CI 验证 |

## 4. 解码路径

| 路径 | 实现 | 状态 |
|---|---|---|
| 硬件解码 | VTDecompressionSession（VideoToolbox） | 代码就位；runner 无 GPU，**硬件路径未验证**——测试只断言「上报的路径与实际一致」，软解回退时 `pathUsed == .softwareAVFoundation` 且 `fallbackReason` 非空 |
| 软件解码 | AVAssetReader（BGRA 输出） | ✅ CI 实测（首帧解码测试走此路径时） |
| 缩略图 | AVAssetImageGenerator | ✅ CI 实测 |

## 5. 最高分辨率

| 编码 | 解码器上限（Apple 文档口径） | S1 CI 验证 |
|---|---|---|
| H.264 / HEVC / ProRes | 8K（解码器能力上限，不是性能承诺） | 只验证 1080p 测试素材；**8K 未在 CI 验证**（runner 无 8K 素材、无 GPU） |

## 6. FFmpeg 边界（明确写死）

- S1 **不引入 FFmpeg**。AVFoundation 明确覆盖不了的格式（MKV/WebM/AVI/FLV/WMV 容器、
  VP9/AV1 等编码）走「可读原因 + 一键转码」；转码修不了容器不可读的文件时，
  UI 必须如实说明，而不是假装修好了。
- 若后续某格式被证明 AVFoundation 确实覆盖不了、且用户明确要支持，
  再考虑 LGPL 配置的 FFmpeg 兜底（libx264/libx265 等 GPL 编码器不进发行版）——
  这是 S1 之后的事，S1 不做。

## 来源

- Apple Developer Documentation: AVFoundation, VideoToolbox
  （`AVAssetExportSession`、`VTDecompressionSession`、`AVAssetImageGenerator`）。
- S1 CI 实测：`macos/Tests/CatCutTests/MediaPipelineTests.swift`，
  详见 `~/workspace/goals/windows/hidden_files/macos-s1-verify.txt`。
