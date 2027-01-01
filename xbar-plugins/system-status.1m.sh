#!/bin/bash
# System status for xbar (InferBar).
# Interval comes from the filename: system-status.1m.sh -> every minute.
#
# One icon-only menu-bar item; the dropdown lists everything the native
# collectors gather. The title turns into a red warning triangle when
# something needs attention (low battery on battery power, degraded battery
# health, LLM servers unreachable, or the InferBar binary is missing).
#
# Binary resolution (tried in order):
#   1) $INFERBAR_BIN if set and valid
#   2) Walk upward from script location looking for .build/{debug,release}/InferBar
#      (works whether symlinked from repo or copied to xbar/plugins dir)
#   3) Common install locations (/Applications/InferBar.app,
#      ~/Projects/Apps/SystemMonitor, ~/Projects/InferBar)

set -u
if [ -z "${INFERBAR_BIN:-}" ] || [ ! -f "${INFERBAR_BIN:-/nonexistent}" ]; then
  FOUND=""
  SELF="$(realpath "$0" 2>/dev/null)"
  if [ -n "$SELF" ]; then
    # Walk upward from the script's directory, checking each parent for .build/{debug,release}/InferBar
    CANDIDATE_DIR="$(dirname "$SELF")"
    while [ "$CANDIDATE_DIR" != "/" ] && [ -z "$FOUND" ]; do
      if [ -f "${CANDIDATE_DIR}/.build/debug/InferBar" ]; then
        FOUND="${CANDIDATE_DIR}/.build/debug/InferBar"
      elif [ -f "${CANDIDATE_DIR}/.build/release/InferBar" ]; then
        FOUND="${CANDIDATE_DIR}/.build/release/InferBar"
      fi
      CANDIDATE_DIR="$(dirname "$CANDIDATE_DIR")"
    done
  fi
  if [ -n "$FOUND" ]; then
    export INFERBAR_BIN="$FOUND"
  fi
fi
# Fallback: check common install locations
if [ -z "${INFERBAR_BIN:-}" ] || [ ! -f "${INFERBAR_BIN:-/nonexistent}" ]; then
  for CANDIDATE in \
    ~/Applications/InferBar.app/Contents/MacOS/InferBar \
    /Applications/InferBar.app/Contents/MacOS/InferBar \
    ~/Projects/Apps/SystemMonitor/.build/release/InferBar \
    ~/Projects/Apps/SystemMonitor/.build/debug/InferBar \
    ~/Projects/InferBar/.build/release/InferBar \
    ~/Projects/InferBar/.build/debug/InferBar; do
    if [ -f "$CANDIDATE" ]; then
      export INFERBAR_BIN="$CANDIDATE"
      break
    fi
  done
fi

python3 - <<'PYEOF'
import json, os, subprocess, sys
from datetime import datetime


def human_bytes(n):
    n = float(n)
    for u in ("B", "KB", "MB", "GB", "TB"):
        if abs(n) < 1024 or u == "TB":
            return f"{n:.0f} {u}" if u == "B" else f"{n:.1f} {u}"
        n /= 1024.0


def human_rate(n):
    return human_bytes(n) + "/s"


def token_rates(server):
    read = server.get("prompt_tokens_per_sec")
    write = server.get("tokens_per_sec")
    if read is None and write is None:
        return None
    r_txt = f"{read:.0f}" if read is not None else "N/A"
    w_txt = f"{write:.1f}" if write is not None else "N/A"
    return f"Read {r_txt} · Write {w_txt} tok/s"


BIN = os.environ.get("INFERBAR_BIN", "")
if not BIN or not os.path.isfile(BIN):
    print("⚠️ | color=#ff3b30")
    print("---")
    print("InferBar · binary missing")
    print("")
    print("Build it first:  cd <repo> && swift build -c release")
    print("(or set INFERBAR_BIN to the executable)")
    sys.exit(0)

try:
    out = subprocess.run([BIN, "snapshot", "--json"], capture_output=True, text=True, timeout=60).stdout
    snap = json.loads(out)
except Exception as e:
    print("⚠️ | color=#ff3b30")
    print("---")
    print(f"InferBar · snapshot failed: {e}")
    sys.exit(0)

batt = snap.get("battery") or {}
warnings = []
if batt and not batt.get("external_connected", True) and batt.get("percent", 100) <= 20:
    warnings.append(f"Low battery ({batt['percent']:.0f}%) on battery power")
hp = batt.get("health_pct")
if hp is not None and hp < 80:
    warnings.append(f"Battery health degraded ({hp:.0f}%)")
if "omlx" not in snap and "llamacpp" not in snap:
    warnings.append("LLM server unreachable")

title = "⚠️ | color=#ff3b30" if warnings else "📊"

L = []
ts = str(snap.get("timestamp", ""))
try:
    ts = datetime.fromisoformat(ts.replace("Z", "+00:00")).astimezone().strftime("%a %b %d %H:%M:%S")
except Exception:
    pass
L.append(f"InferBar · {ts}")
for w in warnings:
    L.append("⚠️ " + w)

if batt:
    L.append("")
    L.append("🔋 Battery")
    state = "charging" if batt.get("is_charging") else ("on AC" if batt.get("external_connected") else "battery power")
    line = f"{batt['percent']:.0f}% · {state}" if batt.get("percent") is not None else state
    if batt.get("power_watts"):
        line += f" · {batt['power_watts']:+.0f} W"
    L.append(line)
    parts = []
    if hp is not None:
        parts.append(f"health {hp:.0f}%")
    if batt.get("cycle_count") is not None:
        parts.append(f"{batt['cycle_count']} cycles")
    if parts:
        L.append(" · ".join(parts))

smc = snap.get("smc") or {}
if smc:
    L.append("")
    L.append("🌡️ SMC")
    if "cpu_temp_avg_c" in smc:
        L.append(f"CPU {smc['cpu_temp_avg_c']:.1f}°C avg · {smc.get('cpu_temp_max_c', 0):.1f}°C max")
    if "gpu_temp_avg_c" in smc:
        L.append(f"GPU {smc['gpu_temp_avg_c']:.1f}°C avg · {smc.get('gpu_temp_max_c', 0):.1f}°C max")
    if "system_power_watts" in smc:
        L.append(f"System power {smc['system_power_watts']:.0f} W")
    tp = smc.get("thermal_pressure_level")
    if tp is not None:
        names = {0: "nominal", 1: "moderate", 2: "heavy", 3: "trapping", 4: "sleeping"}
        L.append(f"Thermal pressure: {names.get(int(tp), tp)}")

gpu = snap.get("gpu") or {}
if gpu:
    L.append("")
    L.append("🖥️ GPU")
    parts = []
    if "gpu_cores" in gpu:
        parts.append(f"{gpu['gpu_cores']} cores")
    if "gpu_mem_in_use_bytes" in gpu:
        parts.append(f"{human_bytes(gpu['gpu_mem_in_use_bytes'])} in use")
    if "gpu_mem_alloc_bytes" in gpu:
        parts.append(f"{human_bytes(gpu['gpu_mem_alloc_bytes'])} allocated")
    L.append(" · ".join(parts))

mem = snap.get("memory") or {}
if mem and mem.get("total_bytes"):
    L.append("")
    L.append("🧠 Memory")
    t, u = mem["total_bytes"], mem.get("used_bytes", 0)
    pressure = mem.get("pressure_name")
    p_suffix = f" · {pressure}" if pressure else ""
    L.append(f"{human_bytes(u)} used of {human_bytes(t)} ({100.0 * u / t:.0f}%){p_suffix}")
    parts = []
    if "app_bytes" in mem:
        parts.append(f"app {human_bytes(mem['app_bytes'])}")
    if "wired_bytes" in mem:
        parts.append(f"wired {human_bytes(mem['wired_bytes'])}")
    if "cached_bytes" in mem:
        parts.append(f"cached {human_bytes(mem['cached_bytes'])}")
    if "free_bytes" in mem:
        parts.append(f"free {human_bytes(mem['free_bytes'])}")
    if parts:
        L.append(" · ".join(parts))
    if "compressed_bytes" in mem:
        comp_line = f"Compressed {human_bytes(mem['compressed_bytes'])}"
        raw = mem.get("uncompressed_in_compressor_bytes")
        ratio = mem.get("compression_ratio")
        if raw:
            extra = f"{human_bytes(raw)} raw"
            if ratio:
                extra += f" · {ratio:.2f}×"
            comp_line += f" ({extra})"
        L.append(comp_line)
    if "swap_total_bytes" in mem:
        swap_line = f"Swap {human_bytes(mem.get('swap_used_bytes', 0))} of {human_bytes(mem['swap_total_bytes'])}"
        s_in = mem.get("swap_in_bytes_per_s", 0)
        s_out = mem.get("swap_out_bytes_per_s", 0)
        if s_in >= 1024 or s_out >= 1024:
            swap_line += f" (in {human_rate(s_in)} · out {human_rate(s_out)})"
        if mem.get("swap_encrypted"):
            swap_line += " · encrypted"
        L.append(swap_line)

dsk = snap.get("disk") or {}
if dsk and dsk.get("total_bytes"):
    L.append("")
    L.append("💾 Disk")
    L.append(f"{human_bytes(dsk['free_bytes'])} free of {human_bytes(dsk['total_bytes'])} ({dsk.get('used_pct', 0):.0f}% used)")
    if "read_bytes_per_s" in dsk:
        L.append(f"Read {human_rate(dsk['read_bytes_per_s'])} · Write {human_rate(dsk.get('write_bytes_per_s', 0))}")

net = snap.get("network") or {}
if net:
    L.append("")
    L.append("🌐 Network")
    if "rx_bytes_per_s" in net:
        L.append(f"Down {human_rate(net['rx_bytes_per_s'])} · Up {human_rate(net.get('tx_bytes_per_s', 0))}")
    if net.get("wifi_rssi_dbm"):
        w = f"Wi-Fi RSSI {net['wifi_rssi_dbm']} dBm"
        if net.get("wifi_ssid"):
            w += f" · {net['wifi_ssid']}"
        L.append(w)

cpu = snap.get("cpu") or {}
if cpu:
    L.append("")
    L.append("⚙️ CPU")
    if "utilization_pct" in cpu:
        cores = ""
        if cpu.get("logical_cpus"):
            cores = f" of {cpu['logical_cpus']} cores ({cpu.get('perf_cores', '?')}P/{cpu.get('eff_cores', '?')}E)"
        L.append(f"{cpu['utilization_pct']:.0f}%{cores}")
    if "load_1m" in cpu:
        L.append(f"Load {cpu['load_1m']:.2f} / {cpu.get('load_5m', 0):.2f} / {cpu.get('load_15m', 0):.2f}")

proc = snap.get("processes") or {}
if proc:
    L.append("")
    L.append(f"📋 Processes ({proc.get('count', '?')})")
    for p in (proc.get("top_cpu") or [])[:5]:
        L.append(f"CPU {p['cpu_pct']:>5.1f}%  {str(p.get('name', ''))[:34]}")
    for p in (proc.get("top_mem") or [])[:5]:
        L.append(f"MEM {human_bytes(p['mem_bytes']):>9}  {str(p.get('name', ''))[:34]}")

omlx = snap.get("omlx") or {}
if omlx:
    L.append("")
    L.append("⚡ oMLX")
    loaded = omlx.get("loaded_model_ids") or []
    loading = omlx.get("loading_models") or []
    name = omlx.get("display_name") or (loaded[0] if loaded else (loading[0] if loading else "none"))
    phase = omlx.get("inference_phase") or ("generating" if omlx.get("inference_active") else ("loading" if loading and not loaded else "idle"))
    mem_used = omlx.get("memory_used_bytes") or omlx.get("model_memory_bytes")
    mem_max = omlx.get("memory_max_bytes")
    mem_str = ""
    if mem_used:
        mem_str = f" · {human_bytes(mem_used)}/{human_bytes(mem_max)}" if mem_max else f" · {human_bytes(mem_used)}"
    L.append(f"{name} ({phase}){mem_str}")
    if token_rates(omlx):
        L.append(token_rates(omlx))

lcpp = snap.get("llamacpp") or {}
if lcpp:
    L.append("")
    L.append("🦙 llama.cpp")
    loaded = lcpp.get("loaded_model_ids") or []
    loading = lcpp.get("loading_models") or []
    name = lcpp.get("display_name") or (loaded[0] if loaded else (loading[0] if loading else "none"))
    state_str = "generating" if lcpp.get("inference_active") else ("loading" if loading and not loaded else ("idle" if loaded else "idle"))
    L.append(f"{name} ({state_str})")
    if token_rates(lcpp):
        L.append(token_rates(lcpp))

if not omlx and not lcpp:
    L.append("")
    L.append("🧠 Local LLM")
    L.append("unreachable (server down?)")

L.append("")
L.append("Refresh now | refresh=true")

print(title)
print("---")
for line in L:
    print(line)
PYEOF
