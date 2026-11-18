# Status + next steps

M0/M1 done. M2 not started. No tests. `.build/` is gitignored (local builds only).

## Bugs (fix before M2)

1. `Battery.swift` — string `blobNum` path strips digits; dict path works (~95% health).
2. `system-status.1m.sh` — set-but-missing `SYSTEMMONITOR_BIN` skips upward search.
3. `Network.swift` — 32-bit counters widened before subtract; wrap-in-window → ~2^64 spike.
4. `SMC.swift` — `notify_register_check` never cancelled; failed open latches forever. OK for CLI, bad for long-lived M2.

## Not bugs

- Idle GPU `Tg*` ~5 °C → filter (10,150]; leave it.
- `disk.used_pct` = container fullness, not `df /` %.
- `health_pct` = mAh ratio, not System Settings max capacity.
- Model weight in `gpu_mem_alloc_bytes`, not process `top_mem`.

## Next (do in order)

1. Commit `.gitignore` + untrack `.build/` (already staged when you commit).
2. Fix bugs 2 and 4 (xbar path + SMC notify/open latch).
3. Fix bug 1 and 3 if touching those collectors.
4. Eyeball xbar menu icon in the menu bar.
5. **Stop.** Do not start M2 (AppKit status item) unless Grant says go.
