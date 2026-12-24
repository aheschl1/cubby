<p align="center"><img src="linux/package/cubby.svg" width="24" align="absmiddle" alt=""> Cubby - Ubuntu desktop computer use buddy</p>

Cubby, with local LLMs, can perform simple to moderatly difficult tasks on your Ubuntu computer through your desktop and CLI.

<p align="center"><sub>Example videos run using Muse Glimmer 1.5 30B on an RTX 3090.</sub></p>

<p align="center"><img src="docs/demo/amazon.gif" width="800" alt="Cubby reads a parts list in LibreOffice and puts all five parts in an Amazon cart"></p>
<p align="center">"add every part in this sheet to my amazon.ca cart, then show me the cart. do not check out"<br><sub>3x speed, 1 min 50 s</sub></p>

<p align="center"><img src="docs/demo/office.gif" width="800" alt="Cubby turns a table on Wikipedia into a LibreOffice spreadsheet with formulas and a chart"></p>
<p align="center">"make a libreoffice spreadsheet of the 10 largest cities in canada from this page, with 2016 and 2021 population, growth in percent as a formula, and a bar chart. save it in Documents and show it to me"<br><sub>Real time, 45 s</sub></p>

<p align="center"><img src="docs/demo/booking.gif" width="800" alt="Cubby searches Booking.com for a hotel in Calgary, compares ten, and opens the best match"></p>
<p align="center">"find the best rated hotel in downtown calgary with breakfast included, under 250 dollars a night, for 2 adults from 12 to 14 february 2027, and open its page. do not book"<br><sub>4x speed, 2 min 35 s</sub></p>

<p align="center"><img src="docs/demo/tidy.gif" width="800" alt="Cubby reads eleven files, sorts them into five folders, renames the PDFs and opens the folder of invoices"></p>
<p align="center">"sort my Downloads into folders by what the files are, name the pdfs by date and sender, and show me the invoices"<br><sub>Real time, 34 s</sub></p>

- Through accessibility, **Reads the screen as text**, but screenshots when needed.
- You can **type or talk**, and redirections are instantaneous.
- Uses either **your desktop, or a private one**.
- Includes **safety and approval loops for important actions** BUT with unlimited desktop access, there will be ways a small LLM can screw up.
- Has a simple **memory** system (txt file).

**Muse glimmer (low reasoning) makes some mistakes, but is pretty solid. Verify complex tasks, or use another harness for knowledge work.
**
## Install

Ubuntu 26.04, GNOME on Wayland, x86-64.

```sh
curl -fsSL https://github.com/aheschl1/cubby/releases/latest/download/cubby.tar.gz | tar xz
./cubby/install.sh
```

Log out and in again to finish. You need an openai compatible server, which you should self-host for privacy reasons (or not)

Update: `cubby update`. [All releases](https://github.com/aheschl1/cubby/releases).

<details><summary>Build it yourself</summary>

Swift 6.4, Rust and git:

```sh
linux/package/build.sh
cd build/cubby && ./install.sh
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
| In a terminal | `cubby "open the calculator"` |

Settings: `~/.config/cubby/settings` · Logs: `~/.config/cubby/logs` · [More](linux/package/README.txt) · [Security](SECURITY.md)

## Credits

- **[Skyfall](https://github.com/PycKamil/skyfall)** by Kamil Pyć (MIT): Cubby is built on it. Its core, safety rules and history are in this repo.

[MIT](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
