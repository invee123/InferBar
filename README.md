# SystemMonitor

Local macOS menu-bar monitor + LM Studio awareness (M1 Pro, macOS 27).

**Now:** Swift CLI `snapshot --json` + one xbar plugin. **Not started:** native AppKit app (M2+).

Build only on this machine — `.build/` is gitignored. xbar needs a local binary:

```sh
swift build
.build/debug/SystemMonitor snapshot --json
```

JSON keys (omit on failure): `battery` `cpu` `disk` `gpu` `memory` `network` `processes` `smc` `lmstudio`

- Menu script: `xbar-plugins/system-status.1m.sh` (see that dir’s README)
- Spec / milestones: `plan.md`
- Bugs / next: `STATUS.md`
- Spike traps: `spike/results.md`
