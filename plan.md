# Plan

Native menu-bar widget for system health + LM Studio (loaded model, temps, battery health).
Machine: MBP 16" M1 Pro. Differentiator: LLM module. Interim UI: xbar.

## Milestones

| # | What | State |
|---|---|---|
| M0 | Prove data sources | Done → `spike/results.md` |
| M1 | `snapshot --json` + xbar | Done |
| M2 | Native status item + popover | Done ✅ (AppKit, 0 deps) |
| M3 | Icon-only + compact click popover (AI + system focus) | Done ✅ |
| M4 | SQLite history, alerts, sparklines | Not started |
| M5 | Settings, island/notch, optional `:1235` proxy | Open |

## Ship today

`Sources/SystemMonitor/`: `main.swift`, `App/`, `UI/`, `Core/`, `Collectors/` (CPU Memory Disk Network Battery Processes GPU SMC LMStudio). Zero deps. SPM macOS 14+.

xbar: `xbar-plugins/system-status.1m.sh` → shells out to snapshot.

## M3 target

- Status item: **small icon only** (no live text; macOS already shows battery %)
- Click icon → `NSPopover` (not an `NSMenu`)
- Compact sheet: CPU %, GPU (mem; util when available), RAM, system temp, battery **health** (not %), loaded model, tok/s when known
- Hide rows when sensors/metrics are missing
- Quit from popover
- Idle CPU < ~1%

## Hard constraints

- No sudo. Degrade/hide missing sensors.
- No battery % in our UI (system menu bar already has it).
- tok/s only when we have a client/proxy source. No LM Studio live `/metrics` yet — hide the row.
- SMC keys vary by chip — enumerate, don’t hardcode.
- Private APIs break across OS updates; prefer SMC over IOReport power.

## Layout (target)

```
Sources/SystemMonitor/
  App/          # M2+
  Collectors/   # present
  Store/        # M4
  UI/           # M2/M3
  Core/         # present
```
