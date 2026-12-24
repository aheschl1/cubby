#!/bin/bash
# build-helper.sh: build computer-use-linux with our patches, into build/helper. Needs Rust and git.
set -eu
repo=$(cd "$(dirname "$0")/../.." && pwd); work=${WORK:-$repo/build}; src=$work/computer-use-linux; mkdir -p "$work/helper"
if [ ! -d "$src" ]; then
  rm -rf "$src.new"; git clone -q --depth 1 -b v0.7.73 https://github.com/agent-sh/computer-use-linux.git "$src.new"
  # The version that the patches are for, whatever becomes of the tag.
  [ "$(git -C "$src.new" rev-parse HEAD)" = 7767c18efc4b11b3124ed9b0531b65e8b43633e6 ] || { echo "computer-use-linux v0.7.73 is not what it was" >&2; exit 1; }
  git -C "$src.new" -c user.name=build -c user.email=build@localhost am -q "$repo"/linux/computer-use-linux/*.patch; mv "$src.new" "$src"
fi
cargo build --locked --release --manifest-path "$src/Cargo.toml"
cp "$src"/target/release/computer-use-linux "$src"/target/release/computer-use-linux-indicator "$work/helper/"
