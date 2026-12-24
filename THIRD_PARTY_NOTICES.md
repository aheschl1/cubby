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

## In the source only

| Component | License | Use |
|---|---|---|
| `swift/Sources/CSherpaOnnx/include/c-api.h` from [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) (Xiaomi Corporation) | Apache-2.0 | Part of Skyfall's Mac app, which is not built here |
