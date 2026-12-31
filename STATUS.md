# Status + next steps

M0–M3 done (18 Nov 2026). Icon-only status item + compact click popover. CLI `snapshot --json` intact. Zero external deps.

## M3 done

- [x] Status item: SF Symbol icon only (`gauge.with.dots.needle.67percent`)
- [x] Left-click toggles `NSPopover` (no `statusItem.menu` on left-click)
- [x] Compact rows: CPU %, GPU mem, RAM, temps, battery health (+ cycles), loaded model; tok/s when sourced
- [x] Battery percent omitted (system menu bar already shows it)
- [x] Missing rows hidden; Quit in popover + right-click Quit menu
- [x] CLI unchanged

## Live tok/s (lms log stream) — done (19 Nov 2026)

- [x] Spike NDJSON keys → `spike/lms-log-stream.md`
- [x] `LMStudioStreamMonitor` long-lived `lms log stream` + atomic cache
- [x] `LMStudioCollector` merges perf; CLI reads cache when GUI owns the stream
- [x] PipeLineReader: quote-aware NDJSON + multi-chunk accumulation (16 KiB pipe reads)
- [x] Validated: small + ~20 KiB prompts → `tokens_per_sec` / `ttft_ms` in cache + `snapshot --json`

## Power controls (31 Dec 2026)

- [x] Charge limit: native PowerUI client (80–100%, no root), `batt` for 50–75% and older macOS
- [x] Stay awake with lid closed: `pmset -a disablesleep` behind the macOS administrator prompt
- [x] Options follow the hardware (battery, lid, native limit, batt); hidden on desktops
- Not used: the unprivileged `kPMSetClamshellSleepState` call. powerd shares that bit and clears it on display changes, which sleeps a closed Mac

## Still open

- [ ] GPU utilization % via IOReport
- [ ] Login item (SMAppService or documented manual)

## Fixed (22 Dec 2026)

- [x] RAM card: Activity Monitor breakdown, stacked bar, compression + ratio, swap usage/I/O, VM pressure
- [x] Persistent collectors in `StatusItemManager` (no SMC key re-enumeration or 0.5 s sleep per tick)
- [x] `SMCCollector` failed-open latch
- [x] Right-click Quit menu + popover footer (`Activity Monitor`, `Quit`)
- [x] `DiskCollector` counter-drop guard & `NetworkCollector` partial wrap handling
- [x] xbar binary walk when env is set-but-missing + macOS `OSThermalPressureLevel` names

## Not bugs

- Idle GPU `Tg*` ~5 °C → filter (10,150]
- `disk.used_pct` = container fullness, not `df /` %
- `health_pct` = mAh ratio, not System Settings max capacity
- Model weight in `gpu_mem_alloc_bytes`, not process `top_mem`

---

### Next (M4+)

History/SQLite/alerts/sparklines; settings; notch/island; optional `:1235` proxy.
