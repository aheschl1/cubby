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
# The licences of the libraries that are built into it.
home=${CARGO_HOME:-$HOME/.cargo}
(cd "$src"; cargo tree --locked -e normal --target x86_64-unknown-linux-gnu --prefix none -f '{p}|{l}') | sed 's/ (\*)$//' | sort -u | while IFS='|' read -r package licence; do
  read -r name version _ <<<"$package"; [ "$name" != computer-use-linux ] || continue
  printf '\n======== %s %s: %s\n\n' "$name" "$version" "$licence"
  find "$home"/registry/src/*/"$name-${version#v}" -maxdepth 1 -type f \( -iname 'licen[sc]e*' -o -iname 'copying*' -o -iname 'notice*' -o -iname 'unlicense*' \) | sort | while read -r file; do cat "$file"; echo; done
done > "$work/helper/LICENSES-libraries"
[ "$(grep -c '^======== ' "$work/helper/LICENSES-libraries")" -gt 100 ] || { echo "The licences could not be collected" >&2; exit 1; }
cp "$src"/target/release/computer-use-linux "$src"/target/release/computer-use-linux-indicator "$work/helper/"
