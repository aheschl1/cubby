#!/bin/bash
# Takes out what install.sh put in. Packages stay.
[ "$(id -u)" != 0 ] || { echo "Run it as yourself, without sudo." >&2; exit 1; }
L=$HOME/.local/lib/skyfall C=$HOME/.config/cubby U=computer-use-linux@avifenesh.dev
"$L/skyfall-linux" stop 2>/dev/null
[ ! -x "$L/own-desktop" ] || "$L/own-desktop" close || { echo "Save or close that first (Ctrl+Alt+W shows its workspace)." >&2; exit 1; }
K=org.gnome.settings-daemon.plugins.media-keys P=/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/skyfall-stop/
new=$(gsettings get $K custom-keybindings | sed "s#, '$P'##; s#'$P', ##; s#'$P'##"); [ "$new" != "[]" ] || new="@as []"
gsettings set $K custom-keybindings "$new"
for k in name command binding; do gsettings reset $K.custom-keybinding:$P $k; done
gnome-extensions disable $U 2>/dev/null
for U in $U skyfall-popup@skyfall; do for k in enabled-extensions disabled-extensions; do
  new=$(gsettings get org.gnome.shell $k | sed "s#, '$U'##; s#'$U', ##; s#'$U'##"); [ "$new" != "[]" ] || new="@as []"
  gsettings set org.gnome.shell $k "$new"
done; rm -rf "${XDG_DATA_HOME:-$HOME/.local/share}/gnome-shell/extensions/$U"; done
[ -e "$C/extensions-were-off" ] && gsettings set org.gnome.shell disable-user-extensions true
[ -f "$C/before" ] && gsettings set org.gnome.desktop.interface toolkit-accessibility "$(cat "$C/before")"
sudo rm -f /etc/udev/rules.d/60-skyfall-uinput.rules /etc/modules-load.d/skyfall-uinput.conf; sudo udevadm control --reload
D=${XDG_DATA_HOME:-$HOME/.local/share}; rm -f "$D/applications/skyfall.desktop" "$D/applications/org.skyfall.Watch.desktop" "$D/icons/hicolor/scalable/apps/cubby.svg" "$XDG_RUNTIME_DIR/skyfall-conversation.json"
[ -x "$L/readable-apps" ] && "$L/readable-apps" --undo
# Only what the browsers on that desktop kept for themselves.
rm -rf "$HOME/.local/share/skyfall/desktop" "$HOME"/snap/*/common/skyfall-desktop "$HOME/.config/dconf/skyfall_desktop"
rm -rf "$L" "$C" "$HOME/.local/bin/cubby" "$HOME/.local/bin/computa" "$HOME/.local/bin/skyfall" "${XDG_STATE_HOME:-$HOME/.local/state}/computer-use-linux"
[ ! -d "$HOME/.local/share/skyfall/before" ] || echo "Copies of your files from before Cubby changed them are still in ~/.local/share/skyfall/before."
echo "Removed. Log out and in again to finish."
