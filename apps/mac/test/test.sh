#!/bin/sh
# Drives the Mac app's window on local pages: apps/mac/test/test.sh PROGRAM [SNAPSHOT_DIR]
# With a folder it also visits a few real sites and saves pictures of the window there.
set -eu
test $# -ge 1 || { sed -n '2,3p' "$0" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -target arm64-apple-macos15.0 \
    "$here"/../Engine.swift "$here"/../Page.swift "$here"/../PageView.swift "$here"/../BrowserWindow.swift \
    "$here"/../AppDelegate.swift "$here"/main.swift -o "$work/test"
"$work/test" "$@"
