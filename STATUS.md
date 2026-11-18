# Status + next steps

M0/M1 done. M2 not started. No tests. `.build/` is gitignored (local builds only).

## Bugs fixed for M2

- [x] `Battery.swift` — string `blobNum` path: now collects digits/dots instead of stripping them; trailing non-numeric chars also stripped.
- [x] `Network.swift` — 32-bit counter wrap detection: if new raw value < previous, skip sample to avoid ~2^64 spike.
- [x] `SMC.swift` — `_notifyCancel` added via `defer` after `notify_register_check`; no more leaked tokens or latched failures in long-lived process.

## Not bugs (unchanged)

- Idle GPU `Tg*` ~5 °C → filter (10,150]; leave it.
- `disk.used_pct` = container fullness, not `df /` %.
- `health_pct` = mAh ratio, not System Settings max capacity.
- Model weight in `gpu_mem_alloc_bytes`, not process `top_mem`.

## Remaining xbar bugs (deferred)

- [ ] `system-status.1m.sh` — set-but-missing `SYSTEMMONITOR_BIN` skips upward search.

## Next: M2 — Native AppKit status item + popover

Plan §8 item 4 target:
- Status bar icon showing `⚡60% · 58° · <model>` (or red warning on low battery/degraded health)
- Popover with full metrics: CPU, mem, battery health, top procs, LLM loaded model + GPU busy
- Login item, idle CPU < ~1%

**Do not start until Grant says go.**
