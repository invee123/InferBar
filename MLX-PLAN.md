# InferBar → oMLX 0.8.9 Implementation Record

> Implemented in this repo and verified against the live `llama-swap` (`:8080`) + `omlx serve` (`:10001`) setup (read-only; app not installed yet).

## 1. Deployed Topology & Goal

Grant's local inference stack keeps **`llama-swap`** as the front door on `http://127.0.0.1:8080` (`~/llama-swap/config.yaml`, LaunchAgent `com.grant.llama-swap`), loading one model at a time:

- **oMLX 0.8.9 models** (`muse-glimmer-1.5-30b` / alias `glimmer`, `muse-glimmer-1.5-30b-uncensored`, `swift-qwen4-35b-a3b`): launched by `llama-swap` via `/opt/homebrew/bin/omlx serve --host 127.0.0.1 --port ${PORT} --model-dir /Users/grant/.omlx/models --no-hf-cache --memory-guard off --headless` on a dynamic port (starting at `10001`).
- **`llama.cpp` fallback model** (`qwen4-35b-a3b-uncensored`): launched by `llama-swap` via `llama-server` (`llama-cpp-b12986`) on a dynamic port.
- **LM Studio**: uninstalled and completely removed from InferBar.

InferBar now:
1. Detects the loaded model via `llama-swap`'s `GET http://127.0.0.1:8080/running`.
2. Finds the dynamic oMLX upstream port from `/running`'s `proxy` field (`http://localhost:10001`), falling back to `--host`/`--port` parsed from `cmd`, and finally to `omlx-server` process inspection (`ps` + `lsof`) if `proxy`/`cmd` don't carry a port. Confirms the upstream is oMLX via `GET <upstream>/health`.
3. Reads live decode tok/s, prompt prefill speed, memory, pressure, and `idle` / `loading` / `prefilling` / `generating` status from oMLX's `/admin/api/activity`, with lazy alias enrichment from `/v1/models/status`, on-demand session-average fallback from `/admin/api/stats?model=<id>&scope=session`, and `401` graceful fallback to `/api/status` + `/v1/models/status` (and `/health`).
4. Keeps the existing `llama-swap` / `llama.cpp` collectors (`/running`, `/api/events`, `/api/metrics/activity`, `/slots`, and standalone `llama-server` `/v1/models` + `/metrics`) when the loaded model is on `llama.cpp`, and yields cleanly without calling `/slots` when `llama-swap`'s active upstream is oMLX.
5. Also supports direct oMLX via `OMLX_URL` (or direct oMLX on `:8080` if `llama-swap` is absent).

---

## 2. Verified oMLX 0.8.9 Endpoints & Auth Behavior

Verified against `/Applications/oMLX.app/Contents/Resources/omlx/`, `/opt/homebrew/bin/omlx` (symlink to `/Applications/oMLX.app/Contents/MacOS/omlx-cli`), and live read-only `GET` responses on `http://127.0.0.1:8080` and `http://127.0.0.1:10001`:

| Endpoint | Source location | Auth | Usage in InferBar |
|---|---|---|---|
| `GET /health` | `omlx/server.py:3589` | None | Confirms oMLX upstream (`200` or `503` JSON containing `"engine_pool"` and numeric `"pid"`). Distinguishes oMLX from `llama-swap` (plain text `"OK"`) and `llama-server` (`{"status":"ok"}`). |
| `GET /admin/api/activity` | `omlx/admin/routes.py:7762` | `require_admin` (`admin/auth.py:403`) | **Primary 1 Hz live poll** (pure in-memory; filtered out of uvicorn access logs by `AdminStatsAccessFilter` in `logging_config.py:40`). Supplies `active_models.models[]` (`id`, `is_loading`, `actual_size`, `estimated_size`, `active_requests`, `waiting_requests`, `idle_seconds`, `ttl_remaining_seconds`, `prefilling[].speed`, `generating[].tokens_per_second`, `activities[]`) plus `model_memory_used`, `model_memory_max`, `memory_pressure.pressure_level`. |
| `GET /v1/models/status` | `omlx/server.py:4209` | `verify_api_key` (`server.py:409`) | **Lazy cached metadata (60 s TTL / on unseen model ID)** for `model_alias`, `additional_aliases`, `model_type`, `actual_size`, `estimated_size`. |
| `GET /admin/api/stats?model=<id>&scope=session` | `omlx/admin/routes.py:7712` | `require_admin` | **On-demand only when a model is loaded** (never called when empty, avoiding the SSD KV cache directory walk in `routes.py:7663`). Supplies per-model `avg_prefill_tps`, `avg_generation_tps`, `total_requests`, token counts, and `cache_efficiency` when no live sample was observed (closed-popover turns, sub-second prefill, or CLI `snapshot --json`). |
| `GET /api/status` | `omlx/server.py:3640` | `verify_api_key` | **401 fallback** (pure in-memory) when `/admin/api/activity` returns `401` (with 30 s admin cooldown so `401`s aren't spammed). |

### Key Storage Verified (`OMLXAuth`)
- Verified in `omlx/settings.py:55–76, 708, 1252, 1447` and `omlx/cli.py:665`: oMLX stores its main server admin key in `<base_path>/settings.json` under `auth.api_key` (not in Keychain), where `<base_path>` resolves `OMLX_BASE_PATH` → `~/Library/Application Support/oMLX/base-path` → `~/.omlx`.
- `OMLXAuth` checks `OMLX_API_KEY` first, then reads `auth.api_key` from `<base_path>/settings.json` **only when the target URL is loopback** (`127.0.0.1` / `localhost` / `::1`), caches by file mtime, reloads once on `401`, and never logs or prints the key.

---

## 3. What Was Built

### New Files
- `Sources/InferBarCore/Collectors/LLMServerProbe.swift`:
  - Shared `SyncHTTPGet` transport (injectable for offline tests).
  - `LLMServerProbe` with short-TTL shared `/running` cache (0.45 s so `OMLXCollector` and `LlamaCppCollector` share one `:8080/running` GET per tick), `/health` oMLX fingerprinting keyed by `(baseURL, contextKey)` to handle dynamic port reuse (`startPort: 10001`) immediately across oMLX ↔ `llama.cpp` swaps, `cmd` `--host`/`--port` parser, and throttled `ps` + `lsof` fallback for `omlx-server` processes.
- `Sources/InferBarCore/Collectors/OMLX.swift`:
  - `OMLXAuth` (env var + loopback `settings.json` resolution; zero key logging).
  - `OMLXStateStore` (live `prefilling`/`generating` speed capture, `pendingLiveTurns` tracking so unobserved turns refresh from session stats while observed turns keep live speeds and only backfill missed prefill, 60 s `/v1/models/status` alias cache, 30 s admin-401 cooldown, atomic `~/Library/Caches/InferBar/omlx_stats.json` persistence + relaunch hydration + idle flush on `stop()`).
  - `OMLXCollector` (`name = "omlx"`, `interval = 1.0`) covering `llama-swap` front door, `state == "starting"` handoff, direct `OMLX_URL`, direct oMLX on `:8080`, and `omlx-server` process fallback.
- `Tests/InferBarTests/OMLXTests.swift`: offline Swift Testing suite for `LLMServerProbe`, `OMLXAuth`, `OMLXStateStore`, and `OMLXCollector`.

### Updated Files
- `Sources/InferBarCore/Collectors/LlamaCpp.swift`: uses shared `LLMServerProbe`, lazily starts/stops `LlamaCppStreamMonitor` (in GUI mode only) based on confirmed `llama-swap` presence, yields (`returns nil` without polling `/slots`) when `llama-swap`'s running upstream is oMLX, guards `snapshotPerf` on non-empty `loaded`, and rejects oMLX in standalone `llama-server` mode (`probe.detect != .omlx` and `owned_by != "omlx"`).
- `Sources/InferBarCore/App/AppDelegate.swift`: removes `LMStudioStreamMonitor` and unconditional `LlamaCppStreamMonitor` launch; calls `OMLXStateStore.shared.stop()` and `LlamaCppStreamMonitor.shared.stop()` on quit.
- `Sources/InferBarCore/App/StatusItemManager.swift` & `Sources/InferBar/main.swift`: swaps `LMStudioCollector()` → `OMLXCollector()`; passes `enableStreamMonitor: true` only in GUI `StatusItemManager`.
- `Sources/InferBarCore/Core/SnapshotScheduler.swift`: updates comment from LM Studio to oMLX.
- `Sources/InferBarCore/UI/ContentView.swift`:
  - Switches backend priority to `[omlx, llamacpp]` and drops LM Studio's `shortModelName` hyphen truncation.
  - Upgrades `ModelHeaderView` to a two-line band (Row 1: icon + model name + `Generating` / `Prefilling` / `Loading…` / `Idle`; Row 2: `Read <N> · Write <M> tok/s` + memory `21.4 GB` or `21.4 / 48 GB` with `soft`/`hard` pressure tinting; collapses to 1 line when idle with nothing loaded).
- `Tests/InferBarTests/LlamaCppTests.swift`, `PopoverContentTests.swift`, `SnapshotSchedulerTests.swift`: added oMLX fallback isolation and two-line header UI tests; replaced LM Studio collector check.
- `scripts/package-app.sh`: added `--install-dir <dir>` (and `INSTALL_DIR` env var fallback, default `/Applications`) so `./scripts/package-app.sh --install --install-dir ~/Applications` installs to `~/Applications/InferBar.app`.
- `xbar-plugins/system-status.1m.sh`, `xbar-plugins/README.md`, `README.md`, `STATUS.md`: updated for oMLX + `llama.cpp` fallback and removed LM Studio.

### Deleted Files (LM Studio Removal)
- `Sources/InferBarCore/Collectors/LMStudio.swift`
- `Sources/InferBarCore/Collectors/LMStudioStreamMonitor.swift`
- `Sources/InferBarCore/Core/PIDFileTracker.swift`
- `Tests/InferBarTests/LMStudioStreamMonitorTests.swift`
- `Tests/InferBarTests/PipeLineReaderTests.swift`
- `Tests/InferBarTests/PIDFileTrackerTests.swift`

---

## 4. Target `snapshot --json` Schema (`"omlx"`)

Key fields emitted under `"omlx"` when an oMLX model is active/loaded:
- Identity: `online`, `server_up`, `backend: "omlx"`, `loaded_models`, `loaded_model_ids`, `loading_models`, `active_model_id`, `display_name`
- Status: `inference_active`, `inference_phase` (`"generating"` | `"prefilling"` | `"loading"` | `"idle"`), `in_flight_requests`, `waiting_requests`, `idle_seconds`, `ttl_remaining_seconds`
- Speeds: `tokens_per_sec`, `prompt_tokens_per_sec`, `prompt_tokens`, `completion_tokens`, `cached_tokens`, `cache_efficiency`, `last_request_at`, `source` (`"omlx-activity"` | `"omlx-stats-avg"` | `"omlx-status"` | `"omlx-health"` | `"llama-swap-omlx-starting"`)
- Memory: `model_memory_bytes` (`actual_size` or loading `estimated_size`), `memory_used_bytes` (`model_memory_used`), `memory_max_bytes` (when `> 0`), `memory_pressure` (`"ok"` | `"soft"` | `"hard"`)

---

## 5. Choices Grant can change

1. **Memory display in the header:** Currently shows `memory_used_bytes` (`21.4 GB` whole `omlx-server` footprint, or `21.4 / 48 GB` when memory guard ceiling > 0), falling back to `model_memory_bytes` (`actual_size`). Can easily switch to prefer `model_memory_bytes` (`actual_size`) alone when no ceiling is set.
2. **Model display name behind `llama-swap`:** Currently prefers oMLX's `model_alias` from `/v1/models/status`, falling back to canonical ID (`muse-glimmer-1.5-30b`, `swift-qwen4-35b-a3b`, `muse-glimmer-1.5-30b-uncensored`) rather than `llama-swap`'s long descriptive `name` string so it doesn't truncate in the 400 pt popover. Can switch to `llama-swap`'s `name` if preferred.
3. **Idle speed fallback:** Currently falls back to per-model session `avg_prefill_tps` / `avg_generation_tps` from `/admin/api/stats` when a turn wasn't observed live (e.g. popover closed or CLI `snapshot --json`). Can be disabled if only live-observed turns should populate speeds.
4. **Status wording:** Currently distinguishes `Prefilling` vs `Generating` vs `Loading…` vs `Idle`. Can collapse `Prefilling` + `Generating` to a single label (`Generating` or `Running`) if preferred.
5. **Historical LM Studio docs:** Left `plan-toks.md` and `spike/lms-log-stream.md` in place as historical notes; can be deleted anytime if you want them pruned.
6. **Installing the updated app:** Ready whenever you want to deploy via `./scripts/package-app.sh --install --install-dir ~/Applications`.
