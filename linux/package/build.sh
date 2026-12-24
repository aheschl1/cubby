#!/bin/bash
# build.sh: build everything and pack computa.tar.gz, on Ubuntu 26.04 with Swift 6.4, Rust and git.
# AGENT=... and HELPER_DIR=... take programs that are already built.
set -eu
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../.." && pwd); work=${WORK:-$repo/build}; out=$work/computa
rm -rf "$out"; mkdir -p "$out/files"
if [ -z "${AGENT:-}" ]; then
  b=(swift build --package-path "$repo/swift" -c release --product skyfall-linux --static-swift-stdlib); "${b[@]}"; AGENT=$("${b[@]}" --show-bin-path)/skyfall-linux
fi
if [ -z "${HELPER_DIR:-}" ]; then
  HELPER_DIR=$work/helper; [ -x "$HELPER_DIR/computer-use-linux" ] || "$here/build-helper.sh"
fi
cd "$here"
cp README.txt install.sh uninstall.sh "$out/"
cp "$AGENT" "$out/files/skyfall-linux"; cp "$HELPER_DIR"/computer-use-linux "$HELPER_DIR"/computer-use-linux-indicator "$out/files/"
cp get-voice press-shift.py readable-apps skyfall.desktop computa computa.svg LICENSE-computer-use-linux "$out/files/"; cp "$repo/LICENSE" "$out/files/LICENSE-computa"
cp -r ../listen.py ../own-desktop ../watch.py ../org.skyfall.Watch.desktop ../skyfall-popup@skyfall ../skyfall-desktop@skyfall "$out/files/"
echo "${COMPUTA_VERSION:-dev}" > "$out/files/VERSION"
cd "$out"; find files -type f -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
tar czf "$work/computa.tar.gz" -C "$work" computa; ls -lh "$work/computa.tar.gz"
