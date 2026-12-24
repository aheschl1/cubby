#!/usr/bin/env bash
# Starts and ends Skyfall's own desktop in a running GNOME session, and checks
# that this session is as it was. Not part of the CI, which has no session.
#
# Each check is there because it went wrong once: a shared runtime folder,
# where the new desktop's sockets replaced the person's, and scopes ended by
# their name, which the person's own Firefox has as well.
set -euo pipefail
own="$(cd "$(dirname "$0")/../linux" && pwd)/own-desktop"
run="/run/user/$UID" bad=0 id=$$
! systemctl --user --quiet is-active skyfall-desktop.service || { echo "It runs already: own-desktop close"; exit 1; }

check() { # what, expected, found
	if [ "$2" = "$3" ]; then echo "ok   $1"; else
		echo "FAIL $1"
		diff <(echo "$2") <(echo "$3") || true
		bad=1
	fi
}
sockets() { find "$run" -xdev \( -path "$run/doc" -o -path "$run/gvfs" -o -path "$run/skyfall-desktop" \) -prune -o \
	\( -type s -o -name 'gnome-shell-disable*' \) -printf '%p %i\n' 2>/dev/null | grep -vE '/(wayland|bus_)-?77 ' | sort; }
pointers() { grep -c ^N: /proc/bus/input/devices; }
settings() { gsettings list-recursively org.gnome.desktop.interface; gsettings get org.gnome.shell enabled-extensions; }
alive() { systemctl --user is-active "$1" || true; }

# Two of the person's programs: one with the name that a snap's scope has, and
# one that says it is of another such desktop.
theirs="snap.firefox.firefox-test$id.scope"
systemd-run --user --quiet --scope --unit="$theirs" sleep 300 &
SKYFALL_DESKTOP_ID=another sleep 300 &
other=$!
trap 'systemctl --user stop "$theirs" 2>/dev/null; kill $other 2>/dev/null' EXIT
sleep 0.5
before=$(sockets) devices=$(pointers) set=$(settings)

environment=$("$own" start)
mark=$(sed -n 's/^SKYFALL_DESKTOP_ID=//p' <<<"$environment")
mapfile -t variables <<<"$environment"
inside() { env "${variables[@]}" "$@"; }
check "the runtime folder is another" "$run/skyfall-desktop" "$(sed -n 's/^XDG_RUNTIME_DIR=//p' <<<"$environment")"
check "started twice, it is the same one" "$environment" "$("$own" start)"
check "the person's sockets, while it runs" "$before" "$(sockets)"
check "input devices, while it runs" "$devices" "$(pointers)"

# One that leaves the unit, as the shells of a terminal do, and one inside.
inside systemd-run --user --quiet --scope sleep 300 >/dev/null 2>&1 &
inside sleep 301 &
inside gsettings set org.gnome.desktop.interface text-scaling-factor 1.25
sleep 0.5
check "a setting made there stays there" "$set" "$(settings)"

"$own" close
sleep 1
check "it has ended" inactive "$(alive skyfall-desktop.service)"
check "nothing of it is left" "" "$(grep -lsazxF "SKYFALL_DESKTOP_ID=$mark" /proc/[0-9]*/environ || true)"
check "no folder of it is left" "" "$(ls -d "$run/skyfall-desktop" "$run/wayland-77" "$run/at-spi/bus_77" 2>/dev/null || true)"
check "the person's sockets, afterwards" "$before" "$(sockets)"
check "the person's app with a snap's name runs on" active "$(alive "$theirs")"
check "another's process runs on" "yes" "$(kill -0 $other && echo yes)"
exit $bad
