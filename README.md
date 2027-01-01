# InferBar

A lightweight, zero-dependency native AppKit macOS menu-bar monitor built for **Apple Silicon** and **local LLM inference** (`oMLX` and `llama.cpp` / `llama-swap`).

Designed to stay out of your way: icon-only in the menu bar, monitoring without `sudo` or background daemons, and no telemetry.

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

### Power Controls
InferBar detects which Mac it is running on and only shows the controls that Mac supports; desktops show none.

- **Charge limit**: 80–100% uses the limit built into macOS 26.4 and later, with no password or helper. Lower limits (50–75%), and any limit on older macOS versions, need [`batt`](https://github.com/charlie0129/batt), a background service that runs as root. InferBar offers to install it with Homebrew and start it the first time you pick such a limit, and never does so unasked.
- **Stay awake with lid closed**: switches system sleep off (`pmset disablesleep`), so macOS asks for an administrator password each time you flip it. While it is on, the Mac doesn't sleep at all — not when idle, not from the Apple menu — and it stays on after you quit InferBar. Turn it off before putting the Mac in a bag: it can overheat or drain its battery.

### Local LLM Awareness
- Shows the **loaded / loading / prefilling / generating / idle model** header with live **Read / Write tok/s** and **oMLX memory usage** (with pressure tinting when oMLX's memory guard reports `soft` or `hard` pressure).
- **`oMLX` (`0.8.9+`)**: detects oMLX models launched behind `llama-swap` via `GET /running` (`proxy` / `cmd` with `omlx-server` process fallback, confirmed via `/health`) as well as direct `OMLX_URL` servers; reads live decode/prefill speeds and memory from `/admin/api/activity`, aliases from `/v1/models/status`, and session-average speeds from `/admin/api/stats` on demand.
- **`llama.cpp` / `llama-swap` fallback**: connects to `llama-swap` SSE `/api/events` + `/api/metrics/activity` + upstream `/slots` when serving llama.cpp models, with automatic fallback to standalone `llama-server` `/v1/models` + `/metrics`.

### Controls & Modes
- **Right-click context menu**: `Refresh Now`, `Open Activity Monitor`, `Quit InferBar`.
- **Popover footer**: `Activity Monitor` and `Quit` buttons.
- **CLI snapshot mode**: `InferBar snapshot --json` outputs a flat JSON object with keys: `battery`, `cpu`, `disk`, `gpu`, `memory`, `network`, `processes`, `smc`, `omlx`, `llamacpp` (keys are omitted if unavailable).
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

To package as a `.app` bundle (and optionally install into `~/Applications` or `/Applications`):

```sh
./scripts/package-app.sh
./scripts/package-app.sh --install --install-dir ~/Applications
```

> **Note on Gatekeeper & distribution:** Unsigned or ad-hoc signed local builds may trigger a macOS Gatekeeper warning on first launch (right-click → Open, or allow in *System Settings → Privacy & Security*). InferBar is distributed outside the Mac App Store because App Store sandboxing blocks `AppleSMC` access and cross-process inspection.

## Configuration

All configuration is optional via environment variables:

| Variable | Default | Description |
| --- | --- | --- |
| `OMLX_URL` | *(auto-discovered via `llama-swap` `/running`)* | Optional direct base URL for standalone oMLX |
| `OMLX_API_KEY` | *(auto-read from `~/.omlx/settings.json` on loopback)* | Main oMLX API key for `/admin/api/*` and `/api/status` |
| `OMLX_BASE_PATH` | *(oMLX bootstrap file, else `~/.omlx`)* | Base directory containing oMLX `settings.json` |
| `OMLX_RATE_DISPLAY_TTL_SEC` | `1800` | How long to keep showing recent oMLX tok/s while idle |
| `LLAMACPP_URL` | `http://127.0.0.1:8080` | Base URL for `llama-swap` front door or standalone `llama-server` |
| `LLAMACPP_RATE_DISPLAY_TTL_SEC` | `1800` | How long to keep showing recent `llama.cpp` tok/s |
| `LLAMACPP_INFLIGHT_TIMEOUT_SEC` | `180` | Timeout for in-flight `llama.cpp` generation state |
| `SYSMON_PREVIEW` | `0` | Set to `1` to auto-open the popover once on launch for visual checks |
| `SYSMON_DEBUG` | `0` | Set to `1` to enable `NSLog` diagnostics for stream monitors |

## Privacy

InferBar is **100% local**:
- Zero telemetry, zero analytics, zero crash reporting.
- No `sudo` required for monitoring. Only the lid control and setting up `batt` need an administrator, through macOS's own prompt; InferBar never sees your password.
- Only connects to the localhost LLM servers you configure (Homebrew downloads `batt` if you choose to install it).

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
