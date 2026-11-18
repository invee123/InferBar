# xbar / SwiftBar plugins

Quick-win menu bar items that ship before the native GUI (plan §8 item 4).
Self-contained — bash + python3 stdlib only, no dependency on the SPM build.

| Plugin | Interval | Shows |
|---|---|---|
| `battery-health.sh` | 5 min | Headline = max capacity % as macOS reports it (System Settings → Battery Health). Dropdown: condition, raw mAh ratio, cycles, charge state. Prints nothing on machines without a battery → item hidden. |
| `lmstudio-status.sh` | 1 min | Server up/down + loaded model(s) with quant/ctx; full model list below. `LMSTUDIO_URL` env overrides the default `http://localhost:1234`. |

## Install (xbar or SwiftBar — neither installed on this machine yet)

```sh
mkdir -p "$HOME/Library/Application Support/xbar/plugins"   # xbar's dir; SwiftBar shows its own in preferences
ln -s "$PWD/battery-health.sh"  "$HOME/Library/Application Support/xbar/plugins/"
ln -s "$PWD/lmstudio-status.sh" "$HOME/Library/Application Support/xbar/plugins/"
```

Symlinks keep this repo as the single source of truth. Both apps re-run each plugin on its interval and hide an item that prints nothing.
