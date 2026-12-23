#!/usr/bin/env bash
# Run the tests that build on Linux. Arguments go to `swift test`.
#
# Many of them open Mail, Safari and other apps by name. The app index also
# scans ~/Applications, so they get a temporary home with empty bundles of
# those names.
set -euo pipefail
cd "$(dirname "$0")/../swift"
home="$(mktemp -d)"
trap 'rm -rf "$home"' EXIT

app() { # name, bundle id
	local contents="$home/Applications/$1.app/Contents"
	mkdir -p "$contents"
	cat >"$contents/Info.plist" <<-PLIST
		<?xml version="1.0" encoding="UTF-8"?>
		<plist version="1.0"><dict>
		<key>CFBundleIdentifier</key><string>$2</string>
		<key>CFBundleName</key><string>$1</string>
		</dict></plist>
	PLIST
}
for name in Calculator Calendar Contacts Mail Maps Music Notes Photos Preview Reminders Safari TextEdit Finder Terminal; do
	app "$name" "com.apple.$name"
done
app Messages com.apple.MobileSMS
app "System Settings" com.apple.systempreferences

swift build --build-tests
CFFIXED_USER_HOME="$home" swift test --skip-build --no-parallel "$@"
