#!/usr/bin/env bash
# Runs the test suite (Swift Testing). Extra arguments are passed to `swift test`.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# With only the Command Line Tools selected, SwiftPM intermittently fails to
# find the Testing macro plugin, so name its directory explicitly.
PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ "$(xcode-select -p)" == "/Library/Developer/CommandLineTools" && -d "${PLUGINS}" ]]; then
  exec swift test -Xswiftc -plugin-path -Xswiftc "${PLUGINS}" "$@"
fi
exec swift test "$@"
