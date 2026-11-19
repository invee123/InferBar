# Spike: lms log stream NDJSON keys

## Version
`lms --version` → `CLI commit: 43d4b26` (not semver)

## Command
```sh
lms log stream --source model --filter input,output --stats --json
```

## Input event
```json
{
  "timestamp": 1795044225458,
  "data": {
    "type": "llm.prediction.input",
    "input": "<prompt text>",
    "modelPath": ".../Qwen3.6-35B-A3B-Q6_K.gguf",
    "modelIdentifier": "qwen3.6-35b-a3b"
  }
}
```

## Output event
```json
{
  "timestamp": 1795044225458,
  "data": {
    "type": "llm.prediction.output",
    "output": "<generated text>",
    "stats": {
      "stopReason": "maxPredictedTokensReached",
      "tokensPerSecond": 62.20129099414166,
      "timeToFirstTokenSec": 0.11494700000000001,
      "totalTimeSec": 0.902712,
      "promptTokensCount": 16,
      "predictedTokensCount": 50,
      "totalTokensCount": 66
    },
    "modelIdentifier": "qwen3.6-35b-a3b"
  }
}
```

## Key findings
| Finding | Value |
|---------|-------|
| Model ID field | `data.modelIdentifier` (string, e.g. `"qwen3.6-35b-a3b"`) |
| Tok/s key | `data.stats.tokensPerSecond` — **only on output events** |
| TTFT key | `data.stats.timeToFirstTokenSec` — seconds; convert to ms (`*1000`) |
| Prompt tokens | `data.stats.promptTokensCount` (int) |
| Completion tokens | `data.stats.predictedTokensCount` (int) |
| Total tokens | `data.stats.totalTokensCount` (int) |
| Stop reason | `data.stats.stopReason` — e.g. `"maxPredictedTokensReached"` |
| Input has no stats | confirmed: input event has no `stats` object |
| Output always has modelIdentifier | yes, alongside or nested in data |

## tok/s comparison to LM Studio UI
First streaming request (50 tokens): **62.2 tok/s** — consistent with typical generation on this hardware.
Validation (19 Nov, Qwen3.8-27B, 8 tokens): **10.3 tok/s** via SystemMonitor cache — matches live stream.

---

## Bugs found & fixed (PipeLineReader)

### Bug 1 — Naive newline split (fixed earlier)
LM Studio embeds real `0x0a` bytes inside some JSON string values. Splitting on `\n` corrupted events so output lines looked like duplicate inputs.

**Fix**: Quote/escape-aware delimiter — only treat unquoted `0x0a` as the NDJSON line boundary.

### Bug 2 — Partial pipe reads treated as EOF (root cause of “backlog stuck”)
`FileHandle.availableData` returns ≤16 KiB chunks. Large prompts produce a single NDJSON line bigger than one chunk. The old reader:

1. Read one 16 KiB chunk with **no** trailing unquoted newline
2. Returned `nil` (“no line yet”)
3. The `while let line = readNextLine()` loop treated that as EOF and exited

Debug signature:
```
Got 16384 bytes from pipe, buffer now = 16384 chars
No unquoted \n found …
Reader loop exited (EOF)
```

**Fix**: Accumulate a raw `Data` buffer; keep calling `availableData` until an unquoted newline appears or the pipe truly returns empty (EOF). Scan at the byte level so a UTF-8 codepoint split across chunks is never dropped (`String(data:encoding:)` returning nil used to discard whole chunks).

### Bug 3 — TTL age sign inverted
`age = -now.timeIntervalSince(lastRequestAt)` made TTL expiry never fire. Fixed to `now.timeIntervalSince(...)`.

### Bug 4 — No reconnect on process exit
`scheduleReconnect` existed but was never wired. `Process.terminationHandler` now clears perf state and reconnects with 2→5→15→30s backoff.

## Validation (19 Nov 2026)

| Case | Result |
|------|--------|
| Small non-stream completion | ✅ input + output; cache `tokens_per_sec=10.3`, `ttft_ms=1391.7` |
| ~20 KiB prompt (multi-chunk) | ✅ input + output; `prompt_tokens=4063`, `tps≈9.9` |
| CLI `snapshot --json` with GUI up | ✅ merges cache perf into `lmstudio` |
| App spawn of `lms log stream` | ✅ long-lived child under SystemMonitor |

## Deployment notes

```sh
swift build
cp .build/debug/SystemMonitor /Users/grant/Desktop/SystemMonitor.app/Contents/MacOS/SystemMonitor
killall SystemMonitor 2>/dev/null; open /Users/grant/Desktop/SystemMonitor.app
```

Debug log (trimmed): `/tmp/lmstudio-stream-debug.log`
Cache: `~/Library/Caches/SystemMonitor/lmstudio_stats.json`

## Previous Issues (Resolved)

| Issue | Resolution |
|-------|------------|
| Double-lock deadlock in `spawnProcess()` | Removed nested lock acquisition |
| Nested lock calls (`handleOutput` → `writeCache`) | `NSRecursiveLock` |
| Blocking `readline()` on stderr | Don't assign stderr; inherit |
| Invalid `standardError = URL(...)` | Removed |
| `Date.iso8601Format()` missing | `ISO8601DateFormatter` |
| Int-as-bool JSON crash | Cast Int → Double before `.num()` |
| Naive `\n` split | Quote-aware scanner |
| Partial 16 KiB read → false EOF | Keep reading into `Data` buffer |
| TTL never expires | Fix age sign |
| No reconnect | Wire `terminationHandler` |
