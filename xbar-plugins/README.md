# xbar plugin

`system-status.1m.sh` — refresh every 1m. Runs `.build/release/InferBar snapshot --json` (or `.build/debug/InferBar`).

Title: `📊` or red `⚠️` if low battery (≤20% on battery), health <80%, local LLM servers unreachable, or binary/snapshot fail.

```sh
swift build   # repo root
mkdir -p "$HOME/Library/Application Support/xbar/plugins"
ln -sf "$PWD/system-status.1m.sh" "$HOME/Library/Application Support/xbar/plugins/system-status.1m.sh"
```

Binary search: `$INFERBAR_BIN` (must exist) → walk up from script → `~/Applications/InferBar.app` / `/Applications/InferBar.app` / `~/Projects/Apps/SystemMonitor/...` / `~/Projects/InferBar/...`.

Env: `LLAMACPP_URL` (default `http://127.0.0.1:8080`, llama-swap front door or standalone `llama-server`), `OMLX_URL` (optional direct oMLX override), `OMLX_API_KEY` (optional admin key). Optional xbar vars file: `system-status.1m.vars.json`.
