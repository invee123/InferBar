# Plan: Live tok/s + model performance (LM Studio)

Audience: local agent (Qwen 35B MoE). Do this only. Do not redesign UI. Do not add a reverse proxy. No sudo.

## Goal

Populate live inference metrics under `lmstudio` in `snapshot --json` and the menu-bar app.

`ContentView.swift` already shows `tok/s` when `lmstudio.tokens_per_sec` exists and hides it when missing — **leave ContentView unchanged**.

## Current state (do not break)

- `LMStudioCollector` → `GET {LMSTUDIO_URL}/api/v1/models` (default `http://localhost:1234`) → `server_up`, `model_count`, `loaded_model_ids`.
- GUI samples ~1 Hz; CLI: `SystemMonitor snapshot --json`.
- Env override: `LMSTUDIO_URL`.

## Architecture

```
lms log stream --source model --filter input,output --stats --json
        │  (long-lived subprocess; block on stdout lines)
        ▼
 LMStudioStreamMonitor  ──atomic cache──▶ ~/Library/Caches/…/lmstudio_stats.json
        │
        ▼
 LMStudioCollector.sample()
   1) poll /api/v1/models  (loaded models — keep)
   2) read monitor/cache + apply TTL
   3) emit merged `lmstudio` object
```

**Rules**

- Primary source: one long-lived, event-driven `lms` subprocess. Resolve `lms` via `PATH`, else `~/.lmstudio/bin/lms`.
- Keep models poll. No proxy. No sudo.
- **Zero idle overhead:** do **not** spawn `lms` inside the 1 Hz poll. Reader thread blocks on stdout.
- On subprocess exit: clear stale stats; reconnect with backoff **2s → 5s → 15s → 30s** (cap 30s).
- Fail-soft: if `lms` missing, LM offline, or stats expired → **omit** `tokens_per_sec` (and other perf fields) so UI hides cleanly.

## Metric / TTL rules

| Event | Action |
|---|---|
| `input` | `in_flight_requests += 1`; `inference_active = true` |
| `output` | `in_flight_requests = max(0, n-1)`; record `tokens_per_sec`, `ttft_ms`, `prompt_tokens`, `completion_tokens`, `active_model_id`, `last_request_at` |
| in-flight > 180s with no `output` | reset `in_flight_requests = 0`, `inference_active = false` |
| after `last_request_at` | keep `tokens_per_sec` (etc.) for **120s** (`LMSTUDIO_STATS_TTL_SEC`); if expired **and** idle → omit perf fields |

`tokens_per_sec` = decode/generation rate from `output` `--stats` (confirm key name in spike).

## Target JSON (`lmstudio`)

Always when server up (models poll succeeds):

| Field | Type | Notes |
|---|---|---|
| `online` | bool | prefer this name; map from / keep compatibility with existing `server_up` if still emitted — pick one, document in code comment |
| `loaded_models` | [string] | from `/api/v1/models` `loaded_instances` (rename from `loaded_model_ids` **or** emit both during transition; prefer `loaded_models` per this plan) |

When fresh (within TTL or in-flight):

| Field | Type |
|---|---|
| `active_model_id` | string |
| `inference_active` | bool |
| `in_flight_requests` | number |
| `tokens_per_sec` | number |
| `ttft_ms` | number |
| `prompt_tokens` | number |
| `completion_tokens` | number |
| `last_request_at` | string (ISO8601) |
| `source` | string — always `"lms-log-stream"` when perf present |

Omit any perf field that is unknown/expired. Never invent zeros to “fill” the UI.

---

## Current progress (as of 19 Nov 2026)

- [x] **Step 0** — Spike completed, NDJSON keys documented in `spike/lms-log-stream.md`
- [x] **Step 1** — `LMStudioStreamMonitor.swift` created: subprocess management, PipeLineReader, cache I/O, snapshot API
- [x] **Step 2** — `LMStudioCollector.sample()` updated to merge perf fields + online/loaded_models
- [x] **Step 3** — `startIfNeeded()` wired into `AppDelegate.applicationDidFinishLaunching()` via `DispatchQueue.main.async`
- [x] **Step 4** — Validated end-to-end (small + multi-chunk prompts); tok/s in cache + CLI snapshot

### Implementation notes / lessons learned

- After every `swift build`, must copy binary to app bundle:
  ```sh
  cp .build/debug/SystemMonitor /Users/grant/Desktop/SystemMonitor.app/Contents/MacOS/SystemMonitor
  ```
- Use `NSRecursiveLock` instead of `NSLock` due to nested lock acquisitions (handleOutput → writeCache)
- Subprocess must spawn in `DispatchQueue.main.async` after AppKit init, not in init()
- Debug logging: use NSLog + `/tmp/lmstudio-stream-debug.log` fallback (app stdout goes to system log)
- **PipeLineReader must keep reading** when a chunk has no unquoted `\n` — 16 KiB pipe reads of large prompts are partial lines, not EOF
- Scan NDJSON delimiters on raw `Data` (ASCII `"`, `\`, `\n`) so split UTF-8 chunks are never dropped
- Wire `Process.terminationHandler` → backoff reconnect; fix TTL age to `now.timeIntervalSince(last)`

---

## Step 0 — Spike (before code)

Run on Grant’s machine. Record exact NDJSON keys in `spike/lms-log-stream.md`.

```sh
# version gate
lms --version   # need >= 0.3.26
# or: ~/.lmstudio/bin/lms --version

# stream (leave running in one terminal)
lms log stream --source model --filter input,output --stats --json
# fallback path if needed:
# ~/.lmstudio/bin/lms log stream --source model --filter input,output --stats --json
```

In another terminal, while stream is open:

1. **Streaming** `POST {LMSTUDIO_URL}/v1/chat/completions` with `"stream": true`
2. **Non-streaming** same with `"stream": false`

Capture ≥1 `input` and ≥1 `output` line each. Document:

- Exact JSON keys for model id, tok/s, ttft, prompt/completion token counts
- Whether tok/s appears only on `output`
- What happens on abort/cancel if easy to trigger

**Stop if `lms` < 0.3.26 or stream emits no stats** — report keys found; do not guess field names.

---

## Step 1 — `LMStudioStreamMonitor` (new file)

Path suggestion: `Sources/SystemMonitor/Collectors/LMStudioStreamMonitor.swift` (or `Core/`).

Responsibilities:

1. Resolve `lms` binary (`PATH` then `~/.lmstudio/bin/lms`).
2. Spawn: `lms log stream --source model --filter input,output --stats --json`
3. Background thread/queue: `readLine` loop on stdout (blocking).
4. Parse NDJSON → update thread-safe state (`NSLock` or serial queue).
5. Apply input/output + 180s stale in-flight guard.
6. On process exit/error: clear perf state; schedule reconnect with backoff 2→5→15→30s.
7. **Atomic cache write** after each meaningful update:
   - Dir: `~/Library/Caches/com.systemmonitor.SystemMonitor/` (or `dev.grant.SystemMonitor` — match bundle id if any; else fixed folder name `SystemMonitor`)
   - File: `lmstudio_stats.json`
   - Write temp + `replaceItem` / rename so CLI readers never see partial JSON.
8. API for collector:
   - `shared.startIfNeeded()` — idempotent; safe from app launch and from CLI
   - `shared.snapshotPerf(now: Date) -> Metrics?` — applies **120s TTL**; returns nil / empty if nothing to emit

CLI one-shot: if monitor not already running in this process, either:

- **Preferred:** read cache file if mtime/contents within TTL (another long-lived GUI instance may own the stream), else
- start monitor briefly is **wrong** for one-shot — do **not** block CLI for minutes. For CLI: read cache only; if missing/stale, omit perf fields (models poll still runs).

GUI (`main` no args): `AppDelegate` or first `LMStudioCollector` call → `startIfNeeded()`.

---

## Step 2 — Update `LMStudioCollector`

In `sample()`:

1. Keep models HTTP poll (2s timeout, semaphore OK for now).
2. Build base metrics: `online` / loaded list.
3. Merge `LMStudioStreamMonitor.shared.snapshotPerf(...)` fields when present.
4. Set `source = "lms-log-stream"` only when perf fields included.
5. Return nil only when models poll fails **and** you choose current “hide whole module” behavior — prefer: if models fail but cache has fresh perf, still emit `online: false` + omit loaded; if both fail, return nil (existing hide behavior). Keep it simple: **nil when models poll fails** (same as today); perf is additive.

Env (optional, document in comment):

- `LMSTUDIO_STATS_TTL_SEC` default `120`
- stale in-flight guard fixed `180` unless you also env it (`LMSTUDIO_INFLIGHT_TIMEOUT_SEC`)

---

## Step 3 — Wire start

- `AppDelegate.applicationDidFinishLaunching`: `LMStudioStreamMonitor.shared.startIfNeeded()`
- Do **not** start from every 1 Hz `StatusItemManager.update()` beyond idempotent `startIfNeeded()`.

---

## Step 4 — Validation matrix

| Case | Expect |
|---|---|
| Streaming chat completion | `tokens_per_sec` ≈ LM Studio UI tok/s; `inference_active` true during; false after output |
| Non-streaming completion | same fields on `output` |
| Model swap mid-session | `active_model_id` / loaded list track new model |
| Abort / hung request | after **180s** no output → `in_flight_requests=0`, `inference_active=false` |
| Idle / overnight | after **120s** TTL → `tokens_per_sec` omitted from JSON; UI hides tok/s |
| No `lms` binary | models still work; no perf fields; no crash/spin |
| `snapshot --json` with GUI running | CLI sees fresh cache stats |
| `snapshot --json` without GUI | models only (or stale cache within TTL) |

Compare tok/s to LM Studio UI during a known generation; note ±tolerance in spike notes.

---

## Out of scope

- Changing `ContentView.swift` / popover layout
- Reverse proxy `:1235`
- GPU util % / IOReport
- SQLite history, alerts, settings
- xbar plugin updates (optional later; JSON keys above are enough)

## Done when

- [x] Spike notes committed or pasted with real NDJSON samples
- [x] `LMStudioStreamMonitor` + collector merge land; build clean
- [x] GUI: tok/s appears during generation, hides after TTL
- [x] CLI `snapshot --json` includes new fields when cache fresh
- [x] No `lms` spawn on the 1 Hz path; backoff reconnect works
- [x] Fail-soft with missing `lms`

## File checklist

| File | Action |
|---|---|
| `spike/lms-log-stream.md` | create (spike output) |
| `Sources/SystemMonitor/Collectors/LMStudioStreamMonitor.swift` | create |
| `Sources/SystemMonitor/Collectors/LMStudio.swift` | edit |
| `Sources/SystemMonitor/App/AppDelegate.swift` | edit (startIfNeeded) |
| `Sources/SystemMonitor/UI/ContentView.swift` | **DO NOT TOUCH** |
| `STATUS.md` / `plan.md` | brief note when done (optional) |
