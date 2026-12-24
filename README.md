<p align="center"><img src="linux/package/computa.svg" width="88" alt=""></p>
<h1 align="center">Computa</h1>
<p align="center"><b>Tell your Ubuntu desktop what to do. It does it.</b><br>Your own model, your own server.</p>

<p align="center"><img src="docs/demo/form.gif" width="800" alt="Computa fills in a booking form with seven fields"></p>
<p align="center"><sub>Seven fields, one model reply. 6.4 s from Enter to answer.</sub></p>

| <img src="docs/demo/dark.gif" alt="Computa switches the desktop to dark mode"> | <img src="docs/demo/calculator.gif" alt="Computa works out a percentage in the calculator"> |
|:--:|:--:|
| "switch to dark mode in the settings" · 6.6 s | "what is 17.5 percent of 2480?" · 6.9 s |

<p align="center"><sub>Real time, not sped up. Muse Glimmer 1.5 30B on one RTX 3090.</sub></p>

- **Reads the screen as text**, through accessibility. Screenshots only when needed.
- **Many steps per reply.**
- **Type or talk.** Correct it while it works.
- **Works in the background**, on a workspace of its own.
- **Asks first** before it sends, buys or deletes.
- **Remembers** what you tell it to.

> [!WARNING]
> Alpha. It really clicks, types and runs commands, and it makes mistakes. Read its questions before you say yes.

## Install

Ubuntu 26.04, GNOME on Wayland, x86-64.

```sh
curl -fsSL https://github.com/aheschl1/computa/releases/latest/download/computa.tar.gz | tar xz
./computa/install.sh
```

Log out and in again. The installer asks for your model server: any OpenAI-compatible one that sees images and returns `top_logprobs`, such as

```sh
llama-server -m Muse-Glimmer-1.5-30B-UD-IQ4_XS.gguf --mmproj mmproj-Muse-Glimmer-1.5-30B-Q4_K_M.gguf -ngl all -c 131072 --jinja
```

Update: `computa update`. [All releases](https://github.com/aheschl1/computa/releases). Every merge to `main` that changes code makes one.

<details><summary>Build it yourself</summary>

Swift 6.4, Rust and git:

```sh
linux/package/build.sh
cd build/computa && ./install.sh
```

</details>

## Use

| | |
|---|---|
| Open the bar | `Ctrl+Alt+Space` |
| Talk | `Alt+Shift+S` |
| Yes / no | `Ctrl+Alt+Y` / `Ctrl+Alt+N` |
| Its workspace, there and back | `Ctrl+Alt+W` |
| Stop | `Ctrl+Alt+Q` |
| In a terminal | `computa "open the calculator"` |

Settings: `~/.config/skyfall/settings` · Logs: `~/.config/skyfall/logs` · [More](linux/package/README.txt) · [Security](SECURITY.md)

## Credits

- **[Skyfall](https://github.com/PycKamil/skyfall)** by Kamil Pyć (MIT): Computa is built on it. Its core, safety rules and history are in this repo.
- **[computer-use-linux](https://github.com/agent-sh/computer-use-linux)** by Avi Fenesh (MIT): windows, pointer and keyboard on Linux, with [four small patches](linux/computer-use-linux).
- **[Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3)** by NVIDIA (CC BY 4.0), **[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)** (Apache-2.0) and **[Silero VAD](https://github.com/snakers4/silero-vad)** (MIT): speech.
- **[llama.cpp](https://github.com/ggml-org/llama.cpp)** (MIT) and **Muse Glimmer 1.5** by Meta: the server and model it is tested with.

[MIT](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
