#!/usr/bin/env bash
# Runs the test suite (Swift Testing). Extra arguments are passed to `swift test`.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# With only the Command Line Tools selected, SwiftPM does not find the
# Testing macro plugin on its own; Xcode toolchains need no extra flags.
PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ "$(xcode-select -p)" == "/Library/Developer/CommandLineTools" && -d "${PLUGINS}" ]]; then
  exec swift test -Xswiftc -plugin-path -Xswiftc "${PLUGINS}" "$@"
fi
exec swift test "$@"
