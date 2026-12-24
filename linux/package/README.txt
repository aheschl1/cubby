COMPUTA ON YOUR LAPTOP          needs Ubuntu 26.04, the normal Ubuntu (Wayland) session

Install
  1. ./install.sh               in a terminal on the laptop itself, without sudo
     It offers to get speech recognition, a 0.7 GB download. Later: computa voice
  2. Log out and in again.
  3. Start your model server. Right-click Computa's icon at the top right of the screen and
     choose "Check the setup". GNOME asks once for permission: leave "Remember"
     ticked, turn on "Allow Remote Interaction", click Share.

Use                             no terminal needed
  Open it     Ctrl+Alt+Space, its icon at the top right, or Computa among your apps.
              Type what it should do and press Enter.
  Speak       Alt+Shift+S, then say it. A short pause sends it, or the same keys at
              once. The bar shows what it understood. Not right? Say "stop", or say
              what you meant.
  Watch       While it works the bar is one line. Move the mouse over it for more.
  Correct it  Type or speak while it works: "no, the other one", "also attach the
              file". It holds still while you type and then goes on from there.
  Go on       What you ask next builds on what went before, for an hour. "New" in the
              bar starts a new conversation. Nothing is kept after you log out.
  Remember    "Remember that I use Chrome", "forget that". It also notes quirks of your
              apps that cost it time. Up to 20 lines: "What it remembers" in the menu
              shows them, to change or delete.
  Meanwhile   "In the background" in a request, or the switch in the menu, lets it work
              on a workspace of its own while you go on with yours. "Show" in the bar or
              Ctrl+Alt+W takes you there and back. There you watch; "Take over" gives you
              the mouse and keys until "Give back". Windows left at the end stay: close
              the workspace with its cross. Your files are there; your open windows,
              sign-ins and clipboard are not. Its browser keeps its own sign-ins.
  Stop it     Ctrl+Alt+Q, "Stop" in the bar, or say "stop" after Alt+Shift+S.
  Questions   It asks before it sends, buys, deletes and the like. Click, or press
              Ctrl+Alt+Y or Ctrl+Alt+N. Or say "yes", "no" or what to do instead:
              after a spoken request it listens for 20 seconds by itself (to switch that
              off: SKYFALL_HEAR_ANSWERS=off in the settings), otherwise Alt+Shift+S first.
  Settings    Right-click the icon: terminals, careful mode (much slower; not for
              sending, booking or buying yet), and all settings, such as the keys.

  In a terminal: computa "open the calculator and work out 12 times 34". Also --dry,
  --no-terminal, --careful, and --continue to go on from the last request.

Good to know
  * It really clicks, types and changes files. Back up what matters, and check its
    work: in the tests it sometimes said "done" when a detail was wrong.
  * Text on your screen, and screenshots when it needs them, go to your own model
    server. Close what it should not read.
  * Use 100% scaling (Settings > Displays). At any other scaling it refuses to
    double-click or to click by sight.
  * Chrome, Discord and their like hide what is in them unless started with an
    option, so they get launchers of your own that carry it. Quit them completely
    once after installing and start them from their icons. They may use a bit more
    power that way. New app? Run "computa apps". VS Code is left alone, since it
    changes its editor when it is read this way.
  * It types only into terminal windows it opened itself, and opens one when it needs
    commands. Yours it can read, but never type into.
  * What it did is in ~/.config/skyfall/logs, one file for each request, the newest
    200 ("Open the logs" in the menu). They hold what was asked and typed, stay on
    this computer, and only you can read them. SKYFALL_LOG=off switches them off,
    SKYFALL_LOG=full also keeps everything the model was shown.
  * Leave the mouse and keyboard alone while it clicks and types, unless it works on its
    own workspace.
  * Before a command of its runs, the files that the command names are copied. When one
    changed, the copy stays in ~/.local/share/skyfall/before (the last 30 commands). Files
    that a command finds by a pattern such as *.pdf, and what it does in apps, are not covered.
  * Letters missing in what it types? Raise the key pause in the settings file.
  * Tested with Firefox, LibreOffice, Files, Settings, Text Editor and Terminal.
  * Speech becomes text on this computer; no sound leaves it or is kept.
  * Settings are in ~/.config/skyfall/settings.

Update it: computa update
Remove it: ./uninstall.sh

Computa is built on Skyfall by Kamil Pyc (MIT). computer-use-linux 0.7.73 is by Avi Fenesh (MIT),
here with two changes: the pause between keys can be set, and it looks up which
files a program has open only for what runs in a terminal, which is faster.
Licences are in files/. Speech recognition: Parakeet TDT 0.6B v3 by NVIDIA (CC BY 4.0),
sherpa-onnx (Apache 2.0), Silero VAD (MIT).
