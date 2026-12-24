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
  h=$work/computer-use-linux
  if [ ! -d "$h" ]; then
    git clone -q --depth 1 -b v0.7.73 https://github.com/agent-sh/computer-use-linux.git "$h.new"
    git -C "$h.new" -c user.name=build -c user.email=build@localhost am -q "$repo"/linux/computer-use-linux/*.patch; mv "$h.new" "$h"
  fi
  cargo build --locked --release --manifest-path "$h/Cargo.toml"; HELPER_DIR=$h/target/release
fi
cd "$here"
cp README.txt install.sh uninstall.sh "$out/"
cp "$AGENT" "$out/files/skyfall-linux"; cp "$HELPER_DIR"/computer-use-linux "$HELPER_DIR"/computer-use-linux-indicator "$out/files/"
cp get-voice press-shift.py readable-apps skyfall.desktop computa computa.svg LICENSE-computer-use-linux "$out/files/"; cp "$repo/LICENSE" "$out/files/LICENSE-computa"
cp -r ../listen.py ../own-desktop ../watch.py ../org.skyfall.Watch.desktop ../skyfall-popup@skyfall ../skyfall-desktop@skyfall "$out/files/"
cd "$out"; find files -type f -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
tar czf "$work/computa.tar.gz" -C "$work" computa; ls -lh "$work/computa.tar.gz"
