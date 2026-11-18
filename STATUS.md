# SystemMonitor — Status (stopped 2026-11-18)

**Where I stopped:** mid-verification that xbar v2 actually executes the new single plugin. All code work is done and headless-verified; only live menu-bar confirmation remains, plus small cleanup/docs. GUI/M2 explicitly deferred — do not start it without go-ahead.

## Work completed

### M0 (done)
- macmon 0.12.0 rootless sample + SMC probe working → `spike/results.md` §1–2. Gate passed; plan.md items checked.

### M1 data layer (done, all modules verified in `snapshot --json`)
- Plain-Swift SPM executable, no third-party deps. Modules: battery, cpu, disk, gpu, lmstudio, memory, network, processes, smc. Collector returns nil → module omitted from JSON (graceful degradation per plan §5).
- Key fixes landed this session:
  - `Battery.swift`: IOKit returns the `AppleSmartBattery` `BatteryData` property as a **dictionary** (`__NSDictionaryM`), not the ASCII string ioreg renders. `blobNum(_:)` now handles both shapes → `health_pct: 95.02` (8261/8694) verified.
  - `LMStudio.swift`: base URL = `$LMSTUDIO_URL ?? http://localhost:1234`, trailing slashes stripped, + `/api/v1/models`. Dead port → module omitted (verified).
- Binary built Nov 18 12:12 with both fixes: `.build/debug/SystemMonitor` (352 KB).
- Fresh simultaneous macmon cross-check clean; GPU idle ~5°C Tg sensors filtered by `(10,150]`°C parity window.

### xbar plugin v2 (done headless; live verification pending)
- Design per user: **icon-only title** (`📊`, or `⚠️ | color=#ff3b30` on warnings); dropdown lists every collected module + Refresh item. One file, no other plugins.
- File: [xbar-plugins/system-status.1m.sh](/Users/grant/Projects/SystemMonitor/xbar-plugins/system-status.1m.sh) (executable). Interval from filename (`1m`). Bash resolves binary → python3 stdlib heredoc renders JSON.
  - Binary resolution: `$SYSTEMMONITOR_BIN` if set+valid, else `$(dirname "$(realpath "$0")")/../.build/debug/SystemMonitor`. Missing binary / snapshot failure → red ⚠️ state with instructions; exit 0 on all handled paths.
- Warning states (red): battery on power ≤20%, health_pct <80, LM Studio module absent. Thermal pressure shown as data only.
- Headless tests all pass: normal run, `LMSTUDIO_URL=http://localhost:9` → "⚠️ LM Studio unreachable", missing binary → build instructions. Two bugs found+fixed during testing (missing `export`; off-by-one `..`).
- Installed into xbar as **symlink**: `~/Library/Application Support/xbar/plugins/system-status.1m.sh` → repo file.

## Work todo (in order)

1. **Resolve why no tick yet.** ~3+ min of waiting + ps sampling: no `/tmp/sm-heartbeat.txt`, no `system-status` process, xbar running (PID 25950 at time of stop).
   - Checked `pkg/plugins/installed_plugins.go`: scan uses `ioutil.ReadDir` and only skips dirs/dotfiles/`.vars.json` — a symlink to a file should pass. So the skip is likely elsewhere (app-level watcher) or it's just timing/restart needed.
   - Next: check xbar v2 app code for plugin-dir watching; simplest unblock = **restart xbar** (`kill 25950`, relaunch from /Applications), wait ~75–90 s, re-check heartbeat + ps (plugin runs ~3 s/tick so it's catchable).
   - Fallback if symlinks are skipped: install as a **copy** (+ `install.sh` that bakes `SYSTEMMONITOR_BIN` or writes `.vars.json`).
2. **On verified tick:** restore clean plugin from `/tmp/sm-clean-backup.sh` (removes heartbeat line 15), re-run one normal headless check.
3. **Delete obsolete plugins** — repo AND xbar dir:
   - `xbar-plugins/system-status.sh` (half-written, has `# __PART2__` marker; replaced by `.1m.sh`)
   - `xbar-plugins/battery-health.sh`, `xbar-plugins/lmstudio-status.sh` + their copies in `~/Library/Application Support/xbar/plugins/`
4. **Docs:** rewrite [xbar-plugins/README.md](/Users/grant/Projects/SystemMonitor/xbar-plugins/README.md) (build prerequisite, symlink/copy install, `LMSTUDIO_URL` via env or `.vars.json`); add short xbar notes to `spike/results.md`.
5. **Ask user for visual confirmation** of the single icon in the menu bar (`screencapture` is TCC-blocked; needs their eyes). Then stop before GUI/M2.

## Key files & state at stop time

| Path | State |
|---|---|
| `xbar-plugins/system-status.1m.sh` | complete, executable, **heartbeat line 15 armed** (leave it until tick verified) |
| `/tmp/sm-clean-backup.sh` | clean copy without heartbeat — restore from here after verification |
| `/tmp/sm-heartbeat.txt` | absent = no ticks yet; check first thing on resume |
| `~/Library/Application Support/xbar/plugins/` | symlink to new plugin + old copies (`battery-health.sh`, `lmstudio-status.sh`) still present |
| `.build/debug/SystemMonitor` | built Nov 18 12:12, both Swift fixes in |
| `plan.md` §8 checklist | all four M0/M1 items [x] |

## Resume gotchas

- **This machine serves the assistant's own inference** (LM Studio localhost:1234, qwen3.8-27b Q8_0). GPU heats during generation; Tg sensors snap to ~5°C between turns — don't "fix" that.
- xbar v2 gotchas: no useful unified-log output; `~/Library/Application Support/xbar/cache/` hash files are HTTP response caches, NOT plugin output. No `tooltip=` param (warnings go in first dropdown lines). Separator is exactly `---`; lines beginning with `--` become submenus.
- Heartbeat technique: line appending `$(date +%H:%M:%S)` to a /tmp file; wait ~75–90 s for an m:1 tick. Scripts finishing <~1 s are invisible to per-second ps sampling — this plugin runs ~3 s/tick, so it is catchable.
- Invalid-but-set `SYSTEMMONITOR_BIN` falls back to the discovered binary by design; only when neither exists does python render the missing-binary state.
- Git: single initial commit 592a94d; plan.md, spike/, Package.swift, Sources/, xbar-plugins/ all untracked (user hasn't asked to commit).
