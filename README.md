# SystemMonitor

Local macOS menu-bar monitor + LM Studio awareness (M1 Pro).

**Now:** icon-only AppKit menu-bar popover (CPU/GPU/RAM/temp/battery health/model; tok/s when available), plus CLI `snapshot --json` and an xbar fallback. No battery % in-app.

Build only on this machine — `.build/` is gitignored:

```sh
swift build
.build/debug/SystemMonitor              # menu-bar app
.build/debug/SystemMonitor snapshot --json
```

JSON keys (omit on failure): `battery` `cpu` `disk` `gpu` `memory` `network` `processes` `smc` `lmstudio`

- Spec / milestones: `plan.md`
- Bugs / next: `STATUS.md`
- Spike traps: `spike/results.md`
- xbar: `xbar-plugins/`
