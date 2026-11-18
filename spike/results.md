# Spike traps (M0/M1 done)

Keep for collector work. Session numbers (model/temps/W) are stale.

## What worked (rootless)

- macmon 0.12.0 `pipe` JSONL — ground truth.
- Native AppleSMC: temps + `PSTR`. Gate passed; no macmon shell-out needed for v1.
- Battery IOKit health ≈ 95% mAh. LM Studio `GET /api/v1/models` → `models[].loaded_instances`.

## FFI / API traps

1. **SMCKeyData** — flatten struct; Swift nested layout breaks C offsets. Assert offsets.
2. **GPU Tg idle ~5 °C** — use macmon window `(10, 150]`; omit key if empty. Don’t “fix” low idle temps.
3. **`pti_*` units** — mach absolute time, not ms. Convert with `mach_timebase_info` (here 125/3). CPU % = one-core style, no `/ncpu`.
4. **`proc_pid_rusage`** — fills caller buffer in place (V4 = 296 B). Don’t pass a small buffer.
5. **LM Studio JSON** — top key is `models`, not OpenAI `data`.
6. **Network** — `ifi_*bytes` are 32-bit; widen-then-subtract can spike on wrap.
7. **Disk `used_pct`** — container fullness on `/`; `df /` % is sealed system only.
8. **SSID** — needs Location permission; RSSI works without.

## Cross-check

Steady-state vs macmon: ram/swap/battery exact; CPU temp ~1 °C; `PSTR` ≈ `sys_power`.
