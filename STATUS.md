# Status + next steps

M0–M3 done (18 Nov 2026). Icon-only status item + compact click popover. CLI `snapshot --json` intact. Zero external deps.

## M3 done

- [x] Status item: SF Symbol icon only (`gauge.with.dots.needle.67percent`)
- [x] Left-click toggles `NSPopover` (no `statusItem.menu` on left-click)
- [x] Compact rows: CPU %, GPU mem, RAM, temps, battery health (+ cycles), loaded model; tok/s when sourced
- [x] Battery percent omitted (system menu bar already shows it)
- [x] Missing rows hidden; Quit in popover + right-click Quit menu
- [x] CLI unchanged

## oMLX support + LM Studio removal (1 Jan 2027)

- [x] `LLMServerProbe`: shared `llama-swap` `/running` cache, dynamic oMLX upstream port discovery (`proxy` / `cmd` + `omlx-server` `ps`/`lsof` fallback), `/health` confirmation
- [x] `OMLXCollector` + `OMLXAuth` + `OMLXStateStore`: live `/admin/api/activity` tok/s, prompt speed, memory, pressure, and status; lazy `/v1/models/status` aliases; on-demand `/admin/api/stats` session fallback; `/api/status` 401 fallback; atomic `omlx_stats.json`
- [x] `LlamaCppCollector`: keeps `llama-swap`/`llama.cpp` fallback, yields when `llama-swap`'s active upstream is oMLX, and never misidentifies direct oMLX as `llama-server`
- [x] Two-line `ModelHeaderView` showing model, status (`Generating` / `Prefilling` / `Loading…` / `Idle`), Read/Write tok/s, and oMLX memory
- [x] Removed `LMStudioCollector`, `LMStudioStreamMonitor`, `PipeLineReader`, `PIDFileTracker`, tests, and `LMSTUDIO_*` env vars
- [x] Added `--install-dir` to `scripts/package-app.sh` for installing to `~/Applications/InferBar.app`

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
