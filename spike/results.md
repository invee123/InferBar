# M0 Spike Results — MacBook Pro 16" M1 Pro (`MacBookPro18,2`), macOS 27.2.1

Date: 2026-11-17. All probes run **without sudo** as user `grant`.

## 1. macmon (brew, v0.12.0) — `macmon pipe -s 5` ✅ WORKS ROOTLESS ON macOS 27

Command: `macmon pipe -s 5` → one JSON object per line every 5 s. No stderr output.
Raw sample: [`macmon-pipe-sample.jsonl`](macmon-pipe-sample.jsonl) (5 samples).

Fields confirmed present and sane in the first sample (machine plugged in, idle-ish,
LM Studio with `qwen3.8-27b` Q8_0 loaded):

| Group | Fields | Sample values |
|---|---|---|
| Power (W) | `all_power`, `chip_power`, `cpu_power`, `gpu_power`, `ram_power`, `dcs_power`, `display_power`, `dc_in_power`, `sys_power` | chip 3.59, cpu 0.385, gpu 0.121, ram 1.09, dcs 1.26, display 1.00, dc_in 34.6, sys 78.2 |
| CPU | `cpu_usage_pct`, `cpu_active_ratio`, per-core `active_ratio` + `freq_mhz` in `cpu_tiers[]` (P/E split), `ecpu_*`/`pcpu_*` aggregates | usage 6.6%, E tier ~1477 MHz, P tier ~1268 MHz |
| GPU | `gpu_active_ratio`, `gpu_scaled_ratio`, `gpu_freq_mhz`, `gpu_mem_alloc`, `gpu_mem_in_use` | active 9.5%, 439 MHz, mem in use 35.2 GB (≈ loaded model) |
| Temps (°C) | `temp.cpu_temp_avg`, `temp.gpu_temp_avg` | **74.8 / 70.9** — readable rootless! |
| Fans | `fans[]` `{name, rpm, max_rpm}` | fan0 3446/5348, fan1 3707/5776 |
| Disk (B/s) | `disk_read`, `disk_write` | 8.1 KB/s / 53 KB/s |
| Net (B/s) | `net_in`, `net_out` | 3.1 / 12.5 KB/s |
| Memory | `memory.ram_total/usage`, `memory.pressure_level/percent`, `memory.swap_total/usage` | 64 GB total, 59% pressure, swap 0 |
| Battery | `battery_percent`, `battery_plugged`, `battery_charging` | 60%, plugged, not charging |
| Misc | `uptime` (s), `timestamp` | 31729 s |

### Caveats / open questions

- **`ane_power = 0.0`** in every sample — the plan warned macOS 27 broke unprivileged
  CPU/ANE power counters. Here `cpu_power`/`gpu_power` are non-zero, so either macmon
  0.12.0 fixed it or ANE is genuinely idle (no ANE workload running). **TODO:** re-check
  under a known ANE/CPU load before trusting these for v1.
- `sys_power` (78 W) ≫ `dc_in_power` (34.6 W): `sys_power` appears to be the SMC
  whole-system figure (includes display etc.); treat as cross-check, not a wattmeter.
- No per-process data from `pipe` — fine, we have native proc APIs for that (§5).

### Verdict vs M0 gate

The plan's fallback ("if SMC temps unreadable → shell out to macmon") is **stronger than
expected**: macmon already serves die temps + power rootless via a clean JSONL stream.
Still doing the native Swift SMC probe (step 2) because v1 must not depend on an external
process; macmon stays as the documented fallback and as ground truth to validate against.

## 2. Swift SMC probe — ✅ WORKS ROOTLESS ON macOS 27

Code: [`smc-probe.swift`](smc-probe.swift) (single file, `swift spike/smc-probe.swift`, no deps).
Protocol transcribed from matti/power's `thermal.rs` (itself from macmon's `sources.rs`).

**How it works:** `IOServiceMatching("AppleSMC")` → iterate instances, keep the one whose
registry name is `AppleSMCKeysEndpoint` → `IOServiceOpen`. Every read is one
`IOConnectCallStructMethod(conn, 2, in, 80, out, &outLen)` round-trip with an 80-byte
`SMCKeyData` struct. Selectors via `data8`: **8** = key-by-index (input `data32`=index →
output `key` FourCC), **9** = key-info (`dataSize`/`dataType`/`dataAttributes`), **5** =
read-value (echo back the keyInfo). `result != 0` fails (132 = not found). Key count from
the `#KEY` key: bytes[0..4] **big-endian**. Floats are f32 LE in `bytes.w0`.

**Results (two runs, LM Studio loaded) vs fresh macmon sample:**

| Metric | SMC probe | macmon | Δ |
|---|---|---|---|
| CPU temp | max 88.4 / mean 72.98 °C (41 Tp/Te/Ts sensors in 0…130) | `cpu_temp_avg` 74.75 | ~1.8 °C, load drift |
| GPU temp | max 84.2 / mean 79.36 °C (8 Tg sensors) | `gpu_temp_avg` 77.60 | ~1.8 °C, load drift |
| System power | PSTR 72.5 W | `sys_power` 70.3 W | ~2.2 W |

Key count **2253**, float (`flt `) keys **857** — stable across runs. Tg sensors come in
two clusters (~74–75 °C and ~83–84 °C), presumably two GPU planes/dies.

**Thermal pressure:** notify(3) on `com.apple.system.thermalpressurelevel` works rootless;
read **2 = "serious"** while LM Studio was serving (die temps 84–88 °C — plausible).
Levels are non-contiguous: 0 nominal, 1|10 fair, 2|20 serious, 3|30 critical.

### Swift/SDK gotchas hit on this machine (Swift 6.4.2, MacOSX.sdk 27.2)

- **Nested struct FFI layout:** Swift places nested struct members by *content* size —
  the 9-byte `keyInfo` shifted `result`/`data8` off their C offsets (C pads it to 12).
  Fix: flatten `SMCKeyData` into pure scalars with explicit padding; runtime asserts on
  every offset catch drift before the first kernel call.
- `IOServiceMatching` returns a `CFMutableDictionary` directly in this SDK overlay — no
  `.takeRetainedValue()`.
- notify(3) is absent from the Darwin overlay → bound via `@_silgen_name`; note the real
  signature is `notify_register_check(name, int *token)` (two args).
- `String(format:)` with `%s` + Swift `String` **segfaults** (CVarArg bridges it as an
  ObjC pointer) — use string padding/interpolation instead.

### Verdict vs M0 gate

Native SMC temps are readable rootless on macOS 27 → the macmon fallback is no longer
required for v1, but stays documented (and is our ground truth). Gate passed.

## 3. M1 data layer + macmon cross-check — ✅ `snapshot --json` verified against fresh macmon

Code: `Package.swift` (swift-tools 5.10, macOS 14+, **zero deps**) + `Sources/SystemMonitor/`:
`Core/{Value,Collector,SMCClient}.swift`, `Collectors/{CPU,Memory,Disk,Network,Battery,Processes,GPU,SMC,LMStudio}.swift`, `main.swift`.

**Module split:** `SMCCollector` ("smc", 2 s) owns all die temps + `system_power_watts` (PSTR) +
thermal pressure — SMC enumeration (~2k round-trips) happens once on first sample and is cached;
per-sample reads touch only the ~50 temp keys. `GPUCollector` ("gpu") emits AGXAccelerator memory
only (`gpu_mem_alloc/in_use_bytes`); utilization/power deferred to IOReport/CLPC work — macmon
stays source of truth there (its rootless power counters are broken on macOS 27 anyway).

**Cross-check vs fresh macmon 0.12.0** (simultaneous capture, steady-state idle after ~75 s cool-down):

| Metric | macmon | Ours | Verdict |
|---|---|---|---|
| ram_total / swap_total / swap_used | 68.7 GB / 2 GB / 719 MB | identical bytes | exact (stale sample's `swap_total=0` was stale) |
| battery_percent | 60 | 60 | exact |
| cpu_temp_avg | 42.1 °C | 41.2 °C | ~0.9 °C, sensor-subset difference |
| sys_power | 2.4 W | 3.0 / 2.3 W (two snapshots) | same quantity — see below |
| gpu_temp_avg | **null** | key omitted | parity after filter fix — see below |

Under load both track within ~1–2 °C / 2 W (§2 table).

### Findings that changed the code

- **GPU Tg sensors report ~5 °C when idle.** When the GPU power domain drops, all eight Tg keys
  read 4.6–9.2 °C (below room temperature — an unpowered reference, not a die temp); they only
  report real temps while/just after inference. macmon handles this with `is_valid_temp` =
  `(10, 150]` and emits `gpu_temp_avg: null` when nothing survives the filter (verified in its
  source, `metrics.rs`). We now use the same window — plus skip `Ts*P` keys, which macmon excludes
  ("don't follow CPU load") — and omit the key. An earlier "GPU temp bug" (4.6 °C vs macmon's
  82.9 °C) was this idle transition, not a code defect. Don't chase it again.
- **`sys_power` is PSTR** on battery machines (macmon `fallback.rs`: PSTR, else PDTR/PD0R). The one
  cross-check showing 73 W vs 38 W was pure timing: macmon sampled while the GPU was still hot from
  an in-flight inference; ours read ~1–2 s later after the power domain dropped. Steady-state match
  above confirms same key. (macmon additionally floors sys at its CLPC chip-power sum — we don't;
  noise-level difference.)
- **`pti_total_user/system` are mach absolute time units, not ms.** Proven by
  [`pti-units-probe.swift`](pti-units-probe.swift) (1 s single-core spin → ratio 0.99997 vs mach
  ticks). This machine's `mach_timebase_info` is **125/3** (24 MHz, not the 10 MHz often assumed);
  convert with `dticks * numer/denom / 1e9`. Convention: % of one core (Activity Monitor style), no
  ncpu division — verified at 99.95% on a controlled spinner.
- **`proc_pid_rusage` fills the caller's buffer in place.** Arg 3 is `void *rusage_info_t` — the
  kernel writes a flavor-sized struct (V4 = 296 B, `ri_phys_footprint` @+72) at that address; no
  allocation, no free. Passing anything smaller overflows it (stack-canary abort). Read back via
  `buf.load(as: rusage_info_v4.self)` inside `withUnsafeMutableBytes(of:)` — reading the original
  variable there is an exclusivity violation.
- **LM Studio `/api/v1/models` shape** is `{"models":[{"key":…, "loaded_instances":[…]}]}` — not the
  OpenAI-compat `data`/`id`. Fixed + verified: snapshot now reports
  `lmstudio: {server_up, model_count: 4, loaded_model_ids: ["qwen3.8-27b"]}` (the model serving
  this very conversation).
- **`Value` custom Codable** (single-value container; decode order Bool→Double→String→[Value]→
  [String:Value]) so JSON emits plain scalars instead of `{"num":{"_0":1}}`.

### Verdict vs M1 exit criteria

`snapshot --json` prints all M0-verified metrics, stable across runs, cross-checked against live
macmon. Remaining M1 item: xbar plugins (plan §8). GUI (M2) not started — by design.
