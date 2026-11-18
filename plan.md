# Plan

Native menu-bar widget for system health + LM Studio (loaded model, temps, battery).
Machine: MBP 16" M1 Pro. Differentiator: LLM module. Interim UI: xbar.

## Milestones

| # | What | State |
|---|---|---|
| M0 | Prove data sources | Done → `spike/results.md` |
| M1 | `snapshot --json` + xbar | Done |
| M2 | Native status item + popover | Not started — needs Grant OK |
| M3 | SQLite history, alerts, sparklines | Not started |
| M4 | Settings, island/notch, optional `:1235` proxy | Open |

## Ship today

`Sources/SystemMonitor/`: `main.swift`, `Core/`, `Collectors/` (CPU Memory Disk Network Battery Processes GPU SMC LMStudio). Zero deps. SPM macOS 14+.

xbar: `xbar-plugins/system-status.1m.sh` → shells out to snapshot.

## M2 target (when approved)

Status item like `⚡60% · 58° · <model>` + popover: CPU, mem, battery health, top procs, LLM (loaded model + GPU-busy). Login item. Idle CPU < ~1%.

## Hard constraints

- No sudo. Degrade/hide missing sensors.
- tok/s only visible for clients we see (or optional later proxy). No LM Studio live `/metrics` yet.
- SMC keys vary by chip — enumerate, don’t hardcode.
- Private APIs break across OS updates; prefer SMC over IOReport power.

## Layout (target)

```
Sources/SystemMonitor/
  App/          # M2
  Collectors/   # present
  Store/        # M3
  UI/           # M2/M3
  Core/         # present
```
