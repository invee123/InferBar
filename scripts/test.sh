#!/usr/bin/env bash
# Runs the test suite (Swift Testing). Extra arguments are passed to `swift test`.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# One test at a time: several block their thread while they wait for background
# work, and on a 3-core CI runner enough of them at once leave no thread to do it.

# With only the Command Line Tools selected, SwiftPM intermittently fails to
# find the Testing macro plugin, so name its directory explicitly.
PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ "$(xcode-select -p)" == "/Library/Developer/CommandLineTools" && -d "${PLUGINS}" ]]; then
  exec swift test --no-parallel -Xswiftc -plugin-path -Xswiftc "${PLUGINS}" "$@"
fi
exec swift test --no-parallel "$@"
