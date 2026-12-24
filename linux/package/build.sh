#!/bin/bash
# build.sh: build everything and pack computa.tar.gz, on Ubuntu 26.04 with Swift 6.4, Rust and git.
# AGENT=... and HELPER_DIR=... take programs that are already built.
set -eu
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../.." && pwd); work=${WORK:-$repo/build}; out=$work/computa
rm -rf "$out"; mkdir -p "$out/files"
given=${AGENT:-}
if [ -z "$given" ]; then
  b=(swift build --package-path "$repo/swift" -c release --product skyfall-linux --static-swift-stdlib); "${b[@]}"; AGENT=$("${b[@]}" --show-bin-path)/skyfall-linux
fi
if [ -z "${HELPER_DIR:-}" ]; then
  HELPER_DIR=$work/helper; [ -x "$HELPER_DIR/computer-use-linux" ] || "$here/build-helper.sh"
fi
cd "$here"
cp README.txt install.sh uninstall.sh "$out/"
cp "$AGENT" "$out/files/skyfall-linux"; cp "$HELPER_DIR"/computer-use-linux "$HELPER_DIR"/computer-use-linux-indicator "$out/files/"
cp get-voice press-shift.py readable-apps skyfall.desktop computa computa.svg LICENSE-computer-use-linux "$out/files/"; cp "$repo/LICENSE" "$out/files/LICENSE-computa"
cp "$repo/THIRD_PARTY_NOTICES.md" "$out/files/"
crypto=$repo/swift/.build/checkouts/swift-crypto
for file in "$HELPER_DIR/LICENSES-libraries" "$crypto/LICENSE.txt" "$crypto/NOTICE.txt"; do
  # A program that was built elsewhere comes without them.
  [ -f "$file" ] || { [ -n "$given" ] && continue; echo "$file is missing" >&2; exit 1; }
  [ "$file" = "$HELPER_DIR/LICENSES-libraries" ] || printf '\n======== swift-crypto, %s\n\n' "${file##*/}"; cat "$file"
done > "$out/files/LICENSES-libraries"
cp -r ../listen.py ../own-desktop ../watch.py ../org.skyfall.Watch.desktop ../skyfall-popup@skyfall ../skyfall-desktop@skyfall "$out/files/"
echo "${COMPUTA_VERSION:-dev}" > "$out/files/VERSION"
cd "$out"; find files -type f -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
tar czf "$work/computa.tar.gz" -C "$work" computa; ls -lh "$work/computa.tar.gz"
