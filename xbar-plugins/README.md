# xbar plugin

`system-status.1m.sh` — refresh every 1m. Runs `.build/release/InferBar snapshot --json` (or `.build/debug/InferBar`).

Title: `📊` or red `⚠️` if low battery (≤20% on battery), health <80%, LM Studio missing, or binary/snapshot fail.

```sh
swift build   # repo root
mkdir -p "$HOME/Library/Application Support/xbar/plugins"
ln -sf "$PWD/system-status.1m.sh" "$HOME/Library/Application Support/xbar/plugins/system-status.1m.sh"
```

Binary search: `$INFERBAR_BIN` (must exist) → walk up from script → `/Applications/InferBar.app` / `~/Projects/Apps/SystemMonitor/...` / `~/Projects/InferBar/...`.

Env: `LMSTUDIO_URL` (default `http://localhost:1234`). Optional xbar vars file: `system-status.1m.vars.json`.
