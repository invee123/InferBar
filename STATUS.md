# Status + next steps

M0–M3 done (18 Nov 2026). Icon-only status item + compact click popover. CLI `snapshot --json` intact. Zero external deps.

## M3 done

- [x] Status item: SF Symbol icon only (`gauge.with.dots.needle.67percent`)
- [x] Left-click toggles `NSPopover` (no `statusItem.menu` on left-click)
- [x] Compact rows: CPU %, GPU mem, RAM, temps, battery health (+ cycles), loaded model; tok/s hidden until sourced
- [x] Battery percent omitted (system menu bar already shows it)
- [x] Missing rows hidden; Quit in popover + right-click Quit menu
- [x] CLI unchanged

## Still open (non-blocking)

- [ ] SMC failed-open latch (`enumerated=true` then nil forever)
- [ ] xbar `SYSTEMMONITOR_BIN` walk when env is set-but-missing
- [ ] GPU utilization % via IOReport
- [ ] tok/s source (proxy / client metrics)
- [ ] Login item (SMAppService or documented manual)

## Not bugs

- Idle GPU `Tg*` ~5 °C → filter (10,150]
- `disk.used_pct` = container fullness, not `df /` %
- `health_pct` = mAh ratio, not System Settings max capacity
- Model weight in `gpu_mem_alloc_bytes`, not process `top_mem`

---

### Next (M4+)

History/SQLite/alerts/sparklines; settings; notch/island; optional `:1235` proxy.
