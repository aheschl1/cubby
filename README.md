<p align="center"><img src="linux/package/computa.svg" width="88" alt=""></p>
<h1 align="center">Computa</h1>
<p align="center"><b>Ubuntu desktop computer use.</b></p>
<p align="center"><img src="docs/demo/hotel.gif" width="800" alt="Computa compares four hotels in Firefox, fills in the booking form, asks before it confirms, and books"></p>

| <img src="docs/demo/background.gif" width="800" alt="Computa writes the minutes on its own workspace while the person types a letter, then they switch over to see the document"> |
|:--:|
| "in the background, turn Documents/meeting-notes.txt into tidy minutes with a table of who does what by when, and open them in Writer" · 32.6 s |
| <img src="docs/demo/tidy.gif" width="800" alt="Computa reads eleven files, sorts them into five folders, renames the PDFs and opens the folder of invoices"> |
| "sort my Downloads into folders by what the files are, name the pdfs by date and sender, and show me the invoices" · 34.2 s |

<p align="center"><sub>Real time, using Muse Glimmer 1.5 30B on an RTX 3090.</sub></p>

- **Reads the screen as text**, through accessibility. Screenshots only when needed.
- **Many steps per reply.**
- **Type or talk.** Correct it while it works.
- **Works in the background**, on a workspace of its own.
- **Asks first** before it sends, buys or deletes.
- **Remembers** what you tell it to.

> [!WARNING]
> It makes some mistakes. Double check before blind approvals when asked.

## Install

Ubuntu 26.04, GNOME on Wayland, x86-64.

```sh
curl -fsSL https://github.com/aheschl1/computa/releases/latest/download/computa.tar.gz | tar xz
./computa/install.sh
```

Log out and in again to finish. You need an openai compatible server, which you should self-host for privacy reasons (or not)

Update: `computa update`. [All releases](https://github.com/aheschl1/computa/releases).

<details><summary>Build it yourself</summary>

Swift 6.4, Rust and git:

```sh
linux/package/build.sh
cd build/computa && ./install.sh
```

</details>

## Usage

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

[MIT](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
