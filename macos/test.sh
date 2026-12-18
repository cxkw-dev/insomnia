#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$root"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
touch "$work/.test-root"
swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx13.0" \
  shared/*.swift cards/Normalize.swift macos/Tests/Checks.swift \
  macos/Sources/Account*.swift macos/Sources/Appearance.swift macos/Sources/CreditAlerts.swift \
  macos/Sources/DashboardModel.swift macos/Sources/Snapshot.swift macos/Sources/UsageHistory.swift -o "$work/tests"
TZ=America/Chicago INSOMNIA_TEST_ROOT="$work" XDG_CONFIG_HOME="$work" "$work/tests"
