#!/bin/bash
# System status for xbar / SwiftBar (SystemMonitor, plan §8 item 4)
# m:1
#
# One compact menu-bar icon; clicking opens a dropdown with battery health +
# LM Studio status. The inline title is just the glyph — it becomes a red ⚠️
# when something needs attention (low charge on battery power, degraded
# battery condition, or LM Studio unreachable).
#
# Battery data is cached for 5 min in $TMPDIR (system_profiler is slow);
# LM Studio is polled fresh every run. Override the server with LMSTUDIO_URL
# (default http://localhost:1234).

set -u
python3 - <<'PYEOF'
import json, os, re, subprocess, sys, tempfile, time, urllib.request

BASE = os.environ.get("LMSTUDIO_URL", "http://localhost:1234")
CACHE = os.path.join(tempfile.gettempdir(), "sm-sysmon-battery.json")
TTL = 300


def sh(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20).stdout
    except Exception:
        return ""


def fetch_battery():
    sp = sh(["system_profiler", "SPPowerDataType", "-json"])
    ioreg_out = sh(["ioreg", "-rc", "AppleSmartBattery"])
    try:
        batt = json.loads(sp)["SPPowerDataType"][0]
    except Exception:
        return None

    def ioreg_val(key):
        mm = re.search(r'"%s"\s*=\s*(\w+)' % key, ioreg_out)
        return mm.group(1) if mm else None

    health = batt.get("sppower_battery_health_info") or {}
    charge = batt.get("sppower_battery_charge_info") or {}
    mcap = re.search(r"(\d+)%", health.get("sppower_battery_health_maximum_capacity") or "")
    return {
        "condition": health.get("sppower_battery_health", "?"),
        "cycles": health.get("sppower_battery_cycle_count"),
        "mcap_pct": int(mcap.group(1)) if mcap else None,
        "soc": charge.get("sppower_battery_state_of_charge"),
        "charging": charge.get("sppower_battery_is_charging") == "TRUE",
        "external": ioreg_val("ExternalConnected") == "Yes",
        "raw_max": ioreg_val("AppleRawMaxCapacity"),
        "design": ioreg_val("DesignCapacity"),
    }


def battery():
    try:
        with open(CACHE) as f:
            c = json.load(f)
        if time.time() - c.get("ts", 0) < TTL:
            return c["data"]
    except Exception:
        pass
    data = fetch_battery()
    if data is not None:
        try:
            with open(CACHE, "w") as f:
                json.dump({"ts": time.time(), "data": data}, f)
        except Exception:
            pass
    return data
# __PART2__
PYEOF
