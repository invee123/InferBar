# SystemMonitor — macOS system monitor widget with LLM awareness

A native menu-bar widget (with an optional floating "island" mode) that shows the health of
the machine **and** the local inference stack: top processes, temps, battery health, and
tok/s / loaded-model state from LM Studio.

Target machine (verified 2026-11-17): MacBook Pro 16" M1 Pro (`MacBookPro18,2`), arm64,
macOS 27.2.1, LM Studio server live on `localhost:1234`.

---

## 1. Prior art & inspiration

| Project | What we borrow |
|---|---|
| [Stats](https://github.com/exelban/stats) (exelban, MIT) | The reference macOS menu-bar monitor. Modular "sensor" architecture (each metric = independent module with its own interval + UI), compact status-item text + rich popover, per-module enable/disable. Read the code for layout patterns; it's closed to contributions but fine to study/fork. |
| iStat Menus / MenuMeters | Feature checklist: per-core CPU bars, memory breakdown (wired/compressed/swap), disk+net throughput graphs, fan control. |
| [xbar](https://github.com/xbar-org/xbar) / SwiftBar | Plugin model — shell scripts that print menu-bar text. Used here as a **quick-win channel**: ship 2–3 plugins before the native app exists (battery health, LM Studio status). Also a fallback if the native app stalls. |
| [Boring Notch](https://github.com/abkfn/boring-notch), DynamicNotch, Vorssaint, [AirIsland](https://github.com/mavericks1428/macos-dynamic-island) | The floating-notch/island pattern: black shape over the camera cutout (or a floating pill on notch-less displays), hover-to-expand panel. Inspiration for optional "island mode" in M4. AirIsland is pure SwiftUI+AppKit, no deps — good code to read. |
| [macmon](https://github.com/vladkens/macmon) (Rust) | Sudoless Apple Silicon power/thermal via private IOReport API + `pipe` CLI / HTTP `/json`. Our spike-phase data source and the template for what a native Swift collector must replicate. **Caveat:** on macOS 27 the unprivileged CPU/ANE *power* counters broke (now need a restricted entitlement); temperatures still work. |
| [matti/power](https://github.com/matti/power) | Sudoless profiler that reads die temps directly from the **AppleSMC user client** (`Tp`/`Te`/`Ts`/`Tg` float keys, enumerated at runtime) + `PSTR` total system power. This is the exact technique for our native Swift temperature collector — no third-party lib needed. |

## 2. Verified facts (probed on this machine, 2026-11-17)

- **LM Studio server** (`localhost:1234`) responds to both APIs:
  - `GET /api/v1/models` → per model: `display_name`, quantization + bits, size, and
    **`loaded_instances[]` with full runtime config** (context_length, parallel, flash_attention…).
    This is the source of truth for "current loaded model".
  - `GET /api/v0/models` → same list with a simple `state: "loaded" | "not-loaded"` field.
  - v0 chat/completions responses include **`stats.tokens_per_second`, `time_to_first_token`,
    `generation_time`** — but only *in the response to the client that made the request*.
  - **No live metrics endpoint exists.** Probed `/api/v0/stats`, `/api/v1/stats`, `/metrics`,
    `/api/v0/inference`, `/health` → all "Unexpected endpoint". Re-check each LM Studio update.
- `lms ps` (CLI at `~/.lmstudio/bin/lms`) lists loaded models — CLI fallback for the same data.
- **Battery** via `ioreg -rn AppleSmartBattery`: `DesignCapacity=8694`, `FullChargeCapacity=8275`
  → health ≈ **95%**, `CycleCount=101`. All fields needed are present without sudo.
- **Thermals:** `pmset -g therm` works (pressure levels only, no degrees).
  `powermetrics --samplers smc` is unavailable on Apple Silicon; `sudo powermetrics` gives
  thermal pressure but not a stable die temp. → SMC keys or macmon are the way (see §5).
- Toolchain present: `swift`, `brew`, `python3`. Not installed: `macmon` (brew-installable for spike).

## 3. Feature spec

### Core system modules
| Module | Data | Source |
|---|---|---|
| CPU | total %, per-core bars, P/E cluster split, load avg | `host_processor_info` / `host_statistics`; `sysctl vm.loadavg` |
| GPU | utilization % (Apple Silicon) | IOReport (macmon-style); fallback: none → hide module gracefully |
| Memory | used / wired / compressed / swap in+out | `host_statistics64`, `vm_stat` |
| Disk | read/write MB/s, free space on `/` | IOKit `IOBlockStorageDriver` stats; `statfs` |
| Network | up/down KB/s per interface, active Wi-Fi SSID + signal | `getifaddrs` deltas; CoreWLAN (or `system_profiler` fallback) |
| Top processes | top 5 by CPU and by MEM, with app icons, pid | `proc_listpids` + `proc_pid_rusage`/`task_info`; icon via NSWorkspace |
| Uptime / misc | uptime, last wake, thermal pressure level | `sysctl kern.boottime`, `pmset -g therm` |

### Thermal & power modules
- **Die temperature** (°C): AppleSMC user client, float keys enumerated at runtime
  (`Tp*` CPU, `Tg*` GPU — key names differ per model, so discover + label heuristically).
- **System/chip power draw** (W): SMC `PSTR` if readable on macOS 27; else IOReport chip_power.
- **Thermal pressure**: `pmset -g therm` levels (nominal/fair/serious/critical) → drives alert color.

### Battery module
Level %, charging state, **health %** (`FullChargeCapacity / DesignCapacity`, currently ~95%),
cycle count, time-to-full/empty estimate, instantaneous charge/discharge watts (V×I from IOKit).

### LLM module (the differentiator)
- Server up/down + latency of the poll.
- **Loaded model**: name, quantization, params, context length configured vs max, parallel slots —
  from `GET /api/v1/models` (`loaded_instances`). Poll every 2–5 s; also watch for load/unload events
  (state transitions) → notification + history marker.
- **tok/s across models**: per-model rolling sparkline of observed throughput (see §4 strategy).
- TTFT and generation time when observable.
- Unified-memory footprint of the loaded model (size_bytes × residency heuristic / IOReport).

### Extras ("more that you can think of")
- Threshold alerts → native notifications: temp > 90 °C, thermal pressure ≥ serious, battery < 20%
  on discharge, disk < 10 % free, LM Studio server down.
- History: 24 h at 10 s resolution + current session at 1 s (SQLite), sparklines everywhere.
- Launch at login; follows system light/dark; per-module show/hide + reorder in popover.
- Optional **island mode** (M4): floating notch pill showing `model · tok/s`, hover expands to full panel.

## 4. The tok/s problem — strategy

LM Studio only reports throughput *to the client that made a request*. An external widget is not
that client, so:

1. **v1 (ship):** GPU-busy indicator from IOReport as an "inference active" signal (works for any
   client, zero setup), plus tok/s/TTFT history **for requests we can see** — i.e., anything routed
   through our own stack (Hermes/LM Studio API calls made by this app). Per-model sparklines build
   up from those observations.
2. **v1.5 (optional sidecar):** a tiny local proxy `lms-proxy` on `:1235 → :1234` that times every
   completion, records per-request tok/s/TTFT to the shared SQLite store, and exposes `/metrics`.
   Clients opt in by pointing their base URL at 1235. Honest tradeoff: full visibility across all
   clients only if they go through it; zero impact on clients that don't.
3. **Watch for upstream:** re-probe for a live-stats endpoint after each LM Studio release
   (they've been adding API surface fast — v0→v1 in one year). If it appears, delete the proxy plan.

## 5. Architecture

```
SystemMonitor/
├── Package.swift              # SPM executable target, macOS 14+
├── Sources/SystemMonitor/
│   ├── App/                   # NSApplicationDelegate, LSUIElement .app bundle, status item
│   ├── Collectors/            # one file per module; protocol Collector { interval; stream() }
│   │   ├── SMC.swift          # AppleSMC user client: temp + PSTR (matti/power technique)
│   │   ├── IOReportPower.swift# GPU util / chip power (macmon-style, with macOS-27 fallbacks)
│   │   ├── Battery.swift      # IOKit AppleSmartBattery
│   │   ├── CPU.swift  Memory.swift  Disk.swift  Network.swift  Processes.swift
│   │   └── LMStudio.swift     # URLSession poller: /api/v1/models (+ v0 stats when in-path)
│   ├── Store/                 # ring buffers (session) + SQLite (24 h history), per-model series
│   ├── UI/                    # SwiftUI popover views, Swift Charts sparklines, settings
│   └── CLI/                   # `systemmonitor snapshot --json` — headless mode of the same collectors
├── spike/                     # M0 throwaway probes + results.md
└── xbar-plugins/              # quick wins: battery-health.sh, lmstudio-status.sh
```

- **Data flow:** each Collector emits typed `Sample`s on its own interval (system 1 s, LLM 2–5 s)
  → Store appends to ring buffer + SQLite → SwiftUI views observe via `@Observable` view models.
  Collectors never touch UI; the CLI reuses them verbatim (`systemmonitor snapshot --json`).
- **Build:** plain SPM executable first (fast iteration, no Xcode project); wrap in a minimal
  `.app` bundle with `LSUIElement=1` for proper menu-bar behavior. No third-party dependencies —
  everything is IOKit/AppKit/SwiftUI/SQLite3.
- **Graceful degradation:** every collector reports availability; if SMC keys or IOReport channels
  are missing (new chip, OS update), the module hides itself instead of showing garbage.

## 6. Milestones

| # | Deliverable | Exit criteria |
|---|---|---|
| **M0 — Spike** (½–1 day) | Prove every data source on *this* machine: `brew install macmon` + native Swift SMC probe for die temp; confirm IOReport GPU util works rootless on macOS 27; battery health math; top-process APIs; LM Studio poller. | `spike/results.md`: each metric → working command/API or documented fallback. **Gate:** if SMC temps are unreadable, fall back to macmon CLI (shelling out) for v1. |
| **M1 — Data layer + quick wins** (1–2 days) | `systemmonitor snapshot --json` prints all M0-verified metrics; xbar plugins for battery health + LM Studio status so there's visible value immediately. | JSON output stable & unit-tested against live machine; plugins installed and showing in menu bar. |
| **M2 — Menu-bar MVP** (2–3 days) | Status item (`⚡60% · 58° · Qwen3.8-27B`) + popover: CPU, memory, battery health, top processes, LLM module with loaded model + GPU-busy indicator. | Runs at login; idle CPU cost < ~1%; survives sleep/wake and LM Studio restarts. |
| **M3 — History & charts** (2 days) | SQLite history, per-model tok/s sparklines, load/unload event markers, threshold alerts → notifications. | 24 h of data retained; alert fires on each configured threshold (tested). |
| **M4 — Polish / island mode** (open-ended) | Settings UI (module toggles, thresholds), theming, optional floating notch pill with hover-expand (`model · tok/s`), lms-proxy sidecar if wanted. | User's call per item; proxy only if full cross-client visibility is desired. |

## 7. Risks & open questions

- **Private-API fragility (biggest):** macOS 27 already broke macmon's rootless power counters
  (restricted entitlement). Mitigations: SMC keys are older/stabler than IOReport energy channels;
  keep CLI fallbacks (macmon, `pmset`, `lms`); degrade gracefully per module. Re-verify on each OS update.
- **SMC key names vary by model** — enumerate at runtime and label heuristically; don't hardcode
  M1-Pro keys as universal.
- **tok/s visibility is inherently partial** without the proxy (§4). Set expectations in UI:
  "observed" vs "live".
- **Distribution:** local use first (SPM build, no signing needed); notarization/App Store only if
  we ever share it.
- Open: island mode — notch pill or plain floating panel? (This MBP has a notch; default to notch.)

## 8. Immediate next actions (M0 spike) — progress log, 2026-11-17

- [x] **macmon probe** — `brew install macmon` → 0.12.0; `macmon pipe -s 5` runs **rootless on macOS 27**,
      full JSONL sample in [`spike/macmon-pipe-sample.jsonl`](spike/macmon-pipe-sample.jsonl). Findings recorded in [`spike/results.md`](spike/results.md).
- [x] **Swift SMC probe** — [`spike/smc-probe.swift`](spike/smc-probe.swift) works rootless on macOS 27: 2253 keys, 857 float keys; CPU max 88.4 / mean 73.0 °C (41 sensors), GPU max 84.2 / mean 79.4 °C (8 Tg), PSTR 72.5 W — all within ~2°/2W of a fresh macmon sample; thermal pressure via notify(3) = level 2 ("serious") under LM Studio load. **M0 gate passed:** native SMC temps readable, no fallback needed for v1. Findings + Swift FFI gotchas (flat struct layout!) in [`spike/results.md`](spike/results.md) §2.
- [x] **Scaffold SPM package** — done, and beyond scaffold: plain SPM executable (zero deps), all M0-verified collectors behind one `Collector` protocol, custom-scalar `Value` JSON type; `snapshot --json` emits `{timestamp, battery, cpu, disk, gpu, memory, network, processes, smc, lmstudio}`. Cross-checked against fresh macmon 0.12.0: ram/swap/battery exact, CPU temp within ~1 °C, sys_power (PSTR) matches at steady state; GPU-temp parity required matching macmon's `is_valid_temp` window (>10…≤150 °C — idle Tg sensors read ~5 °C and must be omitted). Details + gotchas in [`spike/results.md`](spike/results.md) §3.
- [x] **xbar plugins** — [`xbar-plugins/battery-health.sh`](xbar-plugins/battery-health.sh) (`m:5`) + [`xbar-plugins/lmstudio-status.sh`](xbar-plugins/lmstudio-status.sh) (`m:1`), self-contained bash+python3 stdlib (no SPM-build dependency). Battery headline uses macOS's own numbers via `system_profiler SPPowerDataType` (condition + max-capacity %, matches System Settings exactly); raw mAh ratio from ioreg in the dropdown since it moves per cycle. LM Studio plugin polls `/api/v1/models` (same shape as the Swift collector), shows loaded model(s) with quant/ctx/parallel + full model list; `LMSTUDIO_URL` env override. Verified: live run, dead-port run (red ✗, exit 0), no-battery → prints nothing → item hidden. **Not yet seen in a real menu bar — no xbar/SwiftBar installed on this machine.**
