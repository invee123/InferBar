# Contributing to InferBar

Thanks for your interest in contributing! InferBar is a small, focused macOS menu-bar utility built for Apple Silicon and local LLM workflows.

## Requirements

- **macOS 14+** (Sonoma or newer)
- **Apple Silicon** (M1 / M2 / M3 / M4)
- **Swift 5.10+** (via Xcode or Xcode Command Line Tools)

## Building & Running

```sh
swift build
swift build -c release
```

Run the tests (Swift Testing; needs Swift 6 from Xcode 16+ or the Command Line Tools):

```sh
./scripts/test.sh   # `swift test`, plus the macro plugin path on a Command Line Tools setup (plain `swift test` can fail there)
```

Run the menu-bar app or CLI snapshot:

```sh
.build/debug/InferBar
.build/debug/InferBar snapshot --json
```

Useful debug/preview environment variables:

```sh
SYSMON_PREVIEW=1 .build/debug/InferBar   # auto-opens the popover once for visual inspection
SYSMON_DEBUG=1 .build/debug/InferBar     # enables NSLog diagnostics for stream monitors
```

## Design Principles

- **Zero external dependencies**: Only Apple system frameworks (AppKit, IOKit, Foundation, etc.) — no third-party Swift packages.
- **No `sudo` for monitoring**: All telemetry uses unprivileged macOS APIs and localhost endpoints. Only a setting the user changes may ask for an administrator, through the macOS prompt (`runAsAdministrator`).
- **100% local**: No analytics, no crash reporting, no outbound requests beyond localhost LLM servers configured by the user.

## Reporting Sensor / SMC Issues

SMC key layouts vary slightly across Apple Silicon generations. If a temperature, power, or thermal reading is missing or looks wrong, please open an issue and include:

- Your **chip generation** (e.g., M1 Pro, M2 Max, M3, M4)
- Your **macOS version**
- The relevant snippet from `.build/debug/InferBar snapshot --json`

## Pull Requests

1. Keep changes minimal and scoped to the issue or feature.
2. Verify `swift build -c release` and `./scripts/test.sh` succeed on macOS.
3. If you touch `xbar-plugins/system-status.1m.sh`, verify it with `bash -n xbar-plugins/system-status.1m.sh`.
