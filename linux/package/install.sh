#!/bin/bash
# Installs Cubby for this user. Safe to run again. uninstall.sh takes it all out.
set -eu
cd "$(dirname "$0")"
no() { echo "Not installed: $*" >&2; exit 1; }
[ "$(id -u)" != 0 ] || no "run it as yourself, without sudo. It asks for your password when needed."
[ "$(uname -m)" = x86_64 ] || no "this is built for x86_64, not $(uname -m)."
. /etc/os-release; dpkg --compare-versions "${VERSION_ID:-0}" ge 26.04 || no "it needs Ubuntu 26.04 or later; this is ${VERSION_ID:-unknown}."
[ "${XDG_SESSION_TYPE:-}" = wayland ] || no "run it in a terminal on the laptop's own desktop, in a Wayland session (this one is ${XDG_SESSION_TYPE:-unknown})."
sha256sum --quiet -c SHA256SUMS || no "the files were damaged on the way. Copy them again."

L=$HOME/.local/lib/skyfall C=$HOME/.config/cubby
echo "1/5 Packages"
need=(); for p in python3-gi at-spi2-core xdg-desktop-portal-gnome libcurl4t64 curl zenity gir1.2-gtk-4.0 gir1.2-gstreamer-1.0 gstreamer1.0-pipewire gstreamer1.0-plugins-base; do
  dpkg-query -W -f='${Status}' $p 2>/dev/null | grep -q 'ok installed' || need+=($p); done
[ ${#need[@]} = 0 ] || { sudo apt-get update -q; sudo apt-get install -y -q "${need[@]}"; }

echo "2/5 Programs in $L"
# It was called Computa before, and kept its settings, logs and memory in Skyfall's folder.
O=$HOME/.config/skyfall
if [ -d "$O" ] && [ ! -e "$C" ]; then
  mv -T "$O" "$C"; echo "    Your settings, logs and memory are now in $C"
  for f in settings memory; do [ ! -f "$C/$f" ] || sed -i '/^#/{s#\.config/skyfall/#.config/cubby/#g;s/Computa/Cubby/g}' "$C/$f"; done
fi
mkdir -p "$L" "$C" "$HOME/.local/bin"
install -m755 files/readable-apps files/skyfall-linux files/computer-use-linux files/computer-use-linux-indicator files/get-voice files/own-desktop "$L/"
install -m644 files/VERSION files/LICENSE* files/THIRD_PARTY_NOTICES.md files/press-shift.py files/listen.py files/watch.py "$L/"; rm -rf "$L/skyfall-desktop@skyfall"; cp -r files/skyfall-desktop@skyfall "$L/"; install -m755 files/cubby "$HOME/.local/bin/"; rm -f "$HOME/.local/bin/skyfall" "$HOME/.local/bin/computa" "$L/LICENSE-computa"
if [ ! -f "$C/settings" ]; then
  url=${CUBBY_SERVER:-}
  [ "$url" ] || [ ! -t 0 ] || read -r -p "Address of your model server [http://127.0.0.1:8080/v1]: " url
  url=${url:-http://127.0.0.1:8080/v1}; host=${url#*://}; host=${host%%[:/]*}
  case "$host" in 127.0.0.1|localhost) host=;; *) [[ "$url" = https://* ]] || no "a model server on another computer needs https.";; esac
  cat > "$C/settings" <<S
# The model server, and its name when it is another computer.
SKYFALL_MODEL_ENDPOINT=$url
SKYFALL_ALLOWED_HOSTS=$host
# The only computer it may click and type on.
SKYFALL_LIVE_HOST=$(hostname)
# off: never use a terminal.
SKYFALL_TERMINAL=on
# on: plans and checks more, takes much longer.
SKYFALL_CAREFUL=off
# on: works on a workspace of its own, so that you can go on with yours. Or say "in the background" for one request.
SKYFALL_OWN_DESKTOP=off
# There and back. Its size is that of your screen, up to 1920x1200, unless SKYFALL_DESKTOP_SIZE=1440x900 is set.
SKYFALL_SHOW_KEYS=ctrl+alt+w
# Opens the bar.
SKYFALL_BAR_KEYS=ctrl+alt+space
# Starts listening; again: that was all.
SKYFALL_LISTEN_KEYS=alt+shift+s
# After a spoken request it listens for your answer to a question by itself. off: only after the keys above.
SKYFALL_HEAR_ANSWERS=on
# What it did, in ~/.config/cubby/logs. off: nothing; full: also all the model was shown.
SKYFALL_LOG=on
# Remembers what you ask it to, and quirks of your apps, in ~/.config/cubby/memory. off: neither.
SKYFALL_MEMORY=on
# The pause around each typed key, in microseconds. Letters missing? Try 5000.
COMPUTER_USE_LINUX_KEY_DELAY_US=2000
S
fi

echo "3/5 Pointer: lets programs of whoever is logged in at this computer act as a mouse or keyboard (needs sudo)"
# Only the virtual input device: nothing can listen to the real keyboard and mouse.
echo 'KERNEL=="uinput", SUBSYSTEM=="misc", TAG+="uaccess", OPTIONS+="static_node=uinput"' | sudo tee /etc/udev/rules.d/60-skyfall-uinput.rules >/dev/null
echo uinput | sudo tee /etc/modules-load.d/skyfall-uinput.conf >/dev/null
sudo modprobe uinput; sudo udevadm control --reload; sudo udevadm trigger --settle /dev/uinput

echo "4/5 Accessibility and the GNOME extension"
A="org.gnome.desktop.interface toolkit-accessibility"
[ -f "$C/before" ] || gsettings get $A > "$C/before"
gsettings set $A true
"$L/computer-use-linux" setup-window-targeting >/dev/null || no "the GNOME extension could not be set up."

# Disabled once, an extension stays on GNOME's list of disabled ones.
U=computer-use-linux@avifenesh.dev; off=$(gsettings get org.gnome.shell disabled-extensions)
case "$off" in *"'$U'"*) new=$(sed "s#, '$U'##; s#'$U', ##; s#'$U'##" <<<"$off"); [ "$new" != "[]" ] || new="@as []"; gsettings set org.gnome.shell disabled-extensions "$new";; esac
# GNOME switches all of them off after a crash or an upgrade.
if [ "$(gsettings get org.gnome.shell disable-user-extensions)" = true ]; then
  echo "    GNOME had all your extensions switched off. Switching them on, as Cubby needs one."
  gsettings set org.gnome.shell disable-user-extensions false
  touch "$C/extensions-were-off"
fi

# The bar, its icon in the panel, and its questions. GNOME loads them at the next login.
Q=skyfall-popup@skyfall E=${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions
again=; diff -rq "files/$Q" "$E/$Q" >/dev/null 2>&1 || again=1
mkdir -p "$E"; rm -rf "$E/$Q"; cp -r "files/$Q" "$E/$Q"
on=$(gsettings get org.gnome.shell enabled-extensions)
case "$on" in *"'$Q'"*) ;; "@as []"|"[]") gsettings set org.gnome.shell enabled-extensions "['$Q']";; *) gsettings set org.gnome.shell enabled-extensions "${on%]}, '$Q']";; esac

# Its icon among the apps.
D=${XDG_DATA_HOME:-$HOME/.local/share}; mkdir -p "$D/applications" "$D/icons/hicolor/scalable/apps"
install -m644 files/cubby.svg "$D/icons/hicolor/scalable/apps/"; rm -f "$D/icons/hicolor/512x512/apps/skyfall.png" "$D/icons/hicolor/scalable/apps/computa.svg"
sed "s#@HOME@#$HOME#" files/skyfall.desktop > "$D/applications/skyfall.desktop"
sed "s#Exec=cubby#Exec=$HOME/.local/bin/cubby#" files/org.skyfall.Watch.desktop > "$D/applications/org.skyfall.Watch.desktop"
touch "$D/icons/hicolor"; update-desktop-database -q "$D/applications" 2>/dev/null || true

apps=$("$L/readable-apps")
[ -z "$apps" ] || echo "    New launchers let Cubby read these: $apps. Quit them completely once and start them again from their icons."

echo "5/5 Ctrl+Alt+Q stops it"
K=org.gnome.settings-daemon.plugins.media-keys P=/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/skyfall-stop/
old=$(gsettings get $K custom-keybindings)
case "$old" in *"$P"*) ;; "@as []"|"[]") gsettings set $K custom-keybindings "['$P']";; *) gsettings set $K custom-keybindings "${old%]}, '$P']";; esac
gsettings set $K.custom-keybinding:$P name "Stop Cubby"
gsettings set $K.custom-keybinding:$P command "$L/skyfall-linux stop"
gsettings set $K.custom-keybinding:$P binding "<Control><Alt>q"

if [ ! -f "$L/voice/python/done" ]; then
  echo "To speak to Cubby it needs a speech model: a 0.7 GB download that runs on this computer; no sound leaves it."
  answer=n; [ ! -t 0 ] || read -r -p "Get it now? [Y/n] " answer
  case "$answer" in [nN]*) echo "    Later: cubby voice";; *) "$L/get-voice" || true;; esac
fi
case "$(gsettings get org.gnome.desktop.input-sources xkb-options)" in *alt_shift_toggle*)
  echo "    Alt+Shift switches your keyboard layout, so choose other keys to speak: SKYFALL_LISTEN_KEYS in $C/settings";; esac

echo; echo "Installed."; [ -z "$again" ] || echo "Now log out and in again."
echo "Then open Cubby from your apps, from its icon at the top right, or with Ctrl+Alt+Space."
echo "The first time, right-click that icon and choose \"Check the setup\"."
