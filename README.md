# InferBar

A lightweight, zero-dependency native AppKit macOS menu-bar monitor built for **Apple Silicon** and **local LLM inference** (`llama.cpp` / `llama-swap` and `LM Studio`).

Designed to stay out of your way: icon-only in the menu bar, no `sudo`, no background daemons, and no telemetry.

<p align="center">
  <img src="assets/demo.gif" alt="InferBar popover showing live LLM tok/s, RAM compression/swap, temps, and system metrics" width="426" />
</p>

## Features

### RAM Panel
- **Activity Monitor-aligned usage** (`App + Wired + Compressed`) with a stacked bar.
- **Compressor details**: uncompressed-in-compressor size and compression ratio.
- **Swap telemetry**: used/total swap, live swap I/O rates, and swap encryption status.
- **Memory pressure**: VM memory pressure badge.
- **Top 3 Memory processes** ranked by physical footprint.

### System Tiles
- **CPU**: total utilization % and load averages.
- **GPU**: memory in use / allocated and core count.
- **Thermals & Power**: AppleSMC CPU/GPU temperatures, system power (W), and macOS `OSThermalPressureLevel` (`Nominal` / `Moderate` / `Heavy` / `Trapping` / `Sleeping`).
- **Battery**: health %, cycle count, and power state (intentionally omits battery % since macOS already displays it in the menu bar).
- **Disk**: utilization % and read/write rates.
- **Network**: live download/upload rates (↓/↑) and Wi-Fi RSSI/SSID.

### Local LLM Awareness
- Shows the **active / loading / loaded model** header with live **Read / Write tok/s**.
- **`llama.cpp`**: connects to `llama-swap` SSE `/api/events` + `/api/metrics/activity`, with automatic fallback to standalone `llama-server` `/v1/models` + `/metrics`.
- **`LM Studio`**: monitors live generation stats via `lms log stream`.

### Controls & Modes
- **Right-click context menu**: `Refresh Now`, `Open Activity Monitor`, `Quit InferBar`.
- **Popover footer**: `Activity Monitor` and `Quit` buttons.
- **CLI snapshot mode**: `InferBar snapshot --json` outputs a flat JSON object with keys: `battery`, `cpu`, `disk`, `gpu`, `memory`, `network`, `processes`, `smc`, `lmstudio`, `llamacpp` (keys are omitted if unavailable).
- **xbar fallback**: shell plugin in [`xbar-plugins/system-status.1m.sh`](xbar-plugins/system-status.1m.sh).

## Requirements

- **macOS 14+** (Sonoma or newer)
- **Apple Silicon** (tested on M1 Pro; SMC keys are enumerated dynamically so other M-series chips should work — PRs and issues welcome)
- **Swift 5.10+** (to build from source)

## Install / Build from Source

```sh
git clone https://github.com/invee123/InferBar.git
cd InferBar
swift build -c release
```

Run directly:

```sh
.build/release/InferBar                  # menu-bar app
.build/release/InferBar snapshot --json  # one-shot JSON snapshot
```

To package as a `.app` bundle:

```sh
./scripts/package-app.sh
```

> **Note on Gatekeeper & distribution:** Unsigned or ad-hoc signed local builds may trigger a macOS Gatekeeper warning on first launch (right-click → Open, or allow in *System Settings → Privacy & Security*). InferBar is distributed outside the Mac App Store because App Store sandboxing blocks `AppleSMC` access and cross-process inspection.

## Configuration

All configuration is optional via environment variables:

| Variable | Default | Description |
| --- | --- | --- |
| `LMSTUDIO_URL` | `http://localhost:1234` | Base URL for LM Studio API |
| `LMSTUDIO_LMS_PATH` | *(auto-detected)* | Optional path to the `lms` CLI binary |
| `LMSTUDIO_STATS_TTL_SEC` | — | Cache TTL for LM Studio stats |
| `LMSTUDIO_RATE_DISPLAY_TTL_SEC` | — | How long to keep showing recent LM Studio tok/s |
| `LMSTUDIO_INFLIGHT_TIMEOUT_SEC` | — | Timeout for in-flight LM Studio generation state |
| `LLAMACPP_URL` | `http://127.0.0.1:8080` | Base URL for `llama-swap` or standalone `llama-server` |
| `LLAMACPP_RATE_DISPLAY_TTL_SEC` | — | How long to keep showing recent `llama.cpp` tok/s |
| `LLAMACPP_INFLIGHT_TIMEOUT_SEC` | — | Timeout for in-flight `llama.cpp` generation state |
| `SYSMON_PREVIEW` | `0` | Set to `1` to auto-open the popover once on launch for visual checks |
| `SYSMON_DEBUG` | `0` | Set to `1` to enable `NSLog` diagnostics for stream monitors |

## Privacy

InferBar is **100% local**:
- Zero telemetry, zero analytics, zero crash reporting.
- No `sudo` required.
- Only connects to the localhost LLM servers you configure.

## Project Notes

- Spec / milestones: [`plan.md`](plan.md)
- Status / known issues: [`STATUS.md`](STATUS.md)
- Spike notes: [`spike/results.md`](spike/results.md)
- xbar plugin: [`xbar-plugins/`](xbar-plugins/)

## Support

If InferBar is useful to you, consider supporting development via [GitHub Sponsors](https://github.com/sponsors/invee123) or [Ko-fi](https://ko-fi.com/grantmarsh).

## Contributing & License

Contributions are welcome — see [`CONTRIBUTING.md`](CONTRIBUTING.md).

Released under the [MIT License](LICENSE).
