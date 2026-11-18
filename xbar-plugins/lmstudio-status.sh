#!/bin/bash
# LM Studio server status for xbar / SwiftBar (SystemMonitor, plan §8 item 4)
# m:1
#
# Polls the local LM Studio REST API — same endpoint and JSON shape as
# Sources/SystemMonitor/Collectors/LMStudio.swift ({models:[{key, loaded_instances}]}).
# Override the server with LMSTUDIO_URL (default http://localhost:1234).

set -u
BASE="${LMSTUDIO_URL:-http://localhost:1234}"

python3 - "$BASE" <<'PYEOF'
import json, sys, urllib.request

base = sys.argv[1]
try:
    with urllib.request.urlopen(base + "/api/v1/models", timeout=5) as r:
        data = json.load(r)
except Exception:
    print("LM ✗ | color=#ff453a")
    print("--")
    print(f"{base} — unreachable or bad response")
    sys.exit(0)

models = data.get("models") or []
loaded = [(m, i) for m in models for i in (m.get("loaded_instances") or [])]
loaded_keys = {m.get("key") for m, _ in loaded}

if not loaded:
    title = "LM ✓ | color=#30d158"
else:
    key = loaded[0][0].get("key", "?")
    if len(key) > 16:
        key = key[:15] + "…"
    more = f" +{len(loaded)-1}" if len(loaded) > 1 else ""
    title = f"LM ✓ {key}{more} | color=#30d158"

lines = [title, f'{base} | href="{base}"', "--"]
for m, inst in loaded:
    cfg = (inst or {}).get("config") or {}
    q = ((m.get("quantization") or {}).get("name")) or "?"
    bits = []
    if cfg.get("context_length"):
        bits.append(f"ctx {cfg['context_length']}")
    if (cfg.get("parallel") or 1) > 1:
        bits.append(f"{cfg['parallel']} parallel")
    lines.append(f"{m.get('key', '?')} ({q})" + (f" · {' '.join(bits)}" if bits else ""))

if models:
    lines.append("--")
    for m in models:
        q = ((m.get("quantization") or {}).get("name")) or ""
        mark = "●" if m.get("key") in loaded_keys else "·"
        suffix = f" ({q})" if q else ""
        lines.append(f"{mark} {m.get('key', '?')}{suffix}")

print("\n".join(lines))
PYEOF

