#!/bin/bash
# build-helper.sh: build computer-use-linux with our patches, into build/helper. Needs Rust and git.
set -eu
repo=$(cd "$(dirname "$0")/../.." && pwd); work=${WORK:-$repo/build}; src=$work/computer-use-linux; mkdir -p "$work/helper"
if [ ! -d "$src" ]; then
  rm -rf "$src.new"; git clone -q --depth 1 -b v0.7.73 https://github.com/agent-sh/computer-use-linux.git "$src.new"
  # The version that the patches are for, whatever becomes of the tag.
  [ "$(git -C "$src.new" rev-parse HEAD)" = e70ac35f8e40d0aa32376ffcfe1174c9cac384a3 ] || { echo "computer-use-linux v0.7.73 is not what it was" >&2; exit 1; }
  git -C "$src.new" -c user.name=build -c user.email=build@localhost am -q "$repo"/linux/computer-use-linux/*.patch; mv "$src.new" "$src"
fi
cargo build --locked --release --manifest-path "$src/Cargo.toml"
cp "$src"/target/release/computer-use-linux "$src"/target/release/computer-use-linux-indicator "$work/helper/"
