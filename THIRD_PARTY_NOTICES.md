# Third-party notices

Computa is MIT (see `LICENSE`). It is built on
[Skyfall](https://github.com/PycKamil/skyfall) by Kamil Pyć, also MIT. What
follows is by others, under licenses of their own.

## In the package

| Component | License | Use |
|---|---|---|
| [computer-use-linux](https://github.com/agent-sh/computer-use-linux) 0.7.73 (Avi Fenesh), with the patches in `linux/computer-use-linux` | MIT, see `linux/package/LICENSE-computer-use-linux` | Windows, pointer and keyboard |
| The Rust libraries built into it | MIT, Apache-2.0, BSD, Zlib and similar | |
| [swift-crypto](https://github.com/apple/swift-crypto) 4.5.2 (Apple), with BoringSSL | Apache-2.0 | Checksums |
| [Swift](https://github.com/swiftlang/swift) standard library and Foundation (Apple and the Swift project), with ICU | Apache-2.0 with Runtime Library Exception; ICU: Unicode License | Built into the agent |

The full texts for the Rust libraries and swift-crypto are collected at build
time and installed as `~/.local/lib/skyfall/LICENSES-libraries`.

## Downloaded by `computa voice`

Not in the package. Fetched from the projects' own pages when you ask for it.

| Component | License | Use |
|---|---|---|
| [Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) (NVIDIA), [converted to int8](https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8) for sherpa-onnx | [CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/) | Speech to text |
| [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) 2.0.4, with [onnxruntime](https://github.com/microsoft/onnxruntime) | Apache-2.0; onnxruntime: MIT | Runs the speech models |
| [Silero VAD](https://github.com/snakers4/silero-vad) v5 | MIT | Hears when you start and stop talking |

The model server and the language model are yours to choose. Neither is
included nor downloaded.

## Skyfall's Mac app

Its source is in this repository. Computa's package has none of it.

### Swift package dependencies

| Package | License | Use |
|---|---|---|
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) (Apple, 1.5.0) | Apache-2.0 | The `skyfall` CLI and the app's command surface |
| [AppUpdater](https://github.com/mxcl/AppUpdater) (Max Howell, 4.2.2) | Unlicense | Updates from GitHub releases |
| [Version](https://github.com/mxcl/Version) (Max Howell, 2.2.4) | Apache-2.0 | Used by AppUpdater |

### Runtime libraries (bundled, pinned in `config/runtime.lock`)

| Library | Source | License |
|---|---|---|
| `liblitert-lm.dylib` | `litert-lm-nightly 0.21.0.dev20261217` (PyPI) | [Google AI Edge LiteRT](https://github.com/google-ai-edge/LiteRT) — Apache-2.0 |
| `libLiteRtDispatch_AppleCoreAI.dylib` | `ai-edge-litert-sdk-apple-coreai-nightly 2.6.0.dev20261218` (PyPI) | Apache-2.0 (Apple Core AI dispatch for LiteRT) |
| `libsherpa-onnx-c-api.dylib`, `libonnxruntime.dylib` | sherpa-onnx 2.0.4 macOS arm64 shared tarball (GitHub release) | [Apache-2.0](https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.4/LICENSE) (bundles [onnxruntime](https://github.com/microsoft/onnxruntime), MIT) |

### Models (downloaded by the Mac app, pinned in `config/models.lock`)

| Model | License |
|---|---|
| [Gemma 4 E2B Skyfall](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai) (Core AI, 4k context), a fine-tune of `google/gemma-4-E2B-it-qat-mobile-transformers` | [Apache-2.0](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai#licence) |
| Parakeet TDT 0.6B v3 int8 (sherpa-onnx export) | CC-BY-4.0 (weights), Apache-2.0 (packaging) |
| Silero VAD v5 | [MIT](https://github.com/snakers4/silero-vad/blob/master/LICENSE) |

SHA-256 of every artifact above: `config/models.lock`, `config/runtime.lock`
and `bench/voice/ASSETS.md`.

### System components (not distributed)

- macOS frameworks: ScreenCaptureKit, ApplicationServices (AX), Speech /
  SpeechAnalyzer, AVFoundation, AppKit, Combine.
- The `say`(1) system voices (Samantha, Daniel, Sandy) used to synthesize the
  540 voice fixtures in `bench/voice/` — regenerated locally by
  `scripts/make_voice_wavs.sh`, not distributed.
