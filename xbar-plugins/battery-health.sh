#!/bin/bash
# Battery health for xbar / SwiftBar (SystemMonitor, plan §8 item 4)
# m:5
#
# Headline mirrors what macOS itself reports (System Settings → Battery Health):
# maximum capacity % + condition. The raw mAh ratio from ioreg goes in the
# dropdown — it moves every cycle while the OS number stays smoothed.

set -u

python3 - <<'PYEOF'
import json, re, subprocess, sys


def sh(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20).stdout
    except Exception:
        return ""


sp = sh(["system_profiler", "SPPowerDataType", "-json"])
ioreg_out = sh(["ioreg", "-rc", "AppleSmartBattery"])

try:
    batt = json.loads(sp)["SPPowerDataType"][0]
except Exception:
    sys.exit(0)  # no battery / no data → print nothing, xbar hides the item (plan §5)

health = batt.get("sppower_battery_health_info") or {}
charge = batt.get("sppower_battery_charge_info") or {}
condition = health.get("sppower_battery_health", "?")
cycles = health.get("sppower_battery_cycle_count")
mcap = re.search(r"(\d+)%", health.get("sppower_battery_health_maximum_capacity") or "")
pct = int(mcap.group(1)) if mcap else None


def ioreg_val(key):
    mm = re.search(r'"%s"\s*=\s*(\w+)' % key, ioreg_out)
    return mm.group(1) if mm else None


raw_max = ioreg_val("AppleRawMaxCapacity")
design = ioreg_val("DesignCapacity")
external = ioreg_val("ExternalConnected") == "Yes"

if condition in ("Good", "Normal"):
    color = "#30d158" if (pct is None or pct >= 90) else ("#ff9f0a" if pct >= 80 else "#ff453a")
else:
    color = "#ff453a"

title = f"🔋 {pct}%" if pct is not None else "🔋"
lines = [f"{title} | color={color}", f"Condition: {condition}"]
if raw_max and design:
    lines.append(f"Raw capacity: {raw_max}/{design} mAh ({round(100 * int(raw_max) / int(design))}%)")
if cycles is not None:
    lines.append(f"Cycles: {cycles}")
lines.append("--")

state = []
soc = charge.get("sppower_battery_state_of_charge")
if soc is not None:
    state.append(f"{soc}% charged")
if charge.get("sppower_battery_is_charging") == "TRUE":
    state.append("charging")
elif external:
    state.append("on AC")
else:
    state.append("battery power")
lines.append(" · ".join(state))

print("\n".join(lines))
PYEOF

