# VIctory AMD

An AMD Radeon-focused fork of the VIctory Xbox Series compatibility layer, tuned for stable frame pacing and a one-click launcher.

This repository and its releases contain no game content. You supply the files yourself.

## Requirements

| | Minimum | Recommended |
|---|---|---|
| GPU | AMD RDNA2 (RX 6000) with mesh shaders | RDNA3 (RX 7000) or RDNA4 (RX 9000) |
| VRAM | 8 GB | 16 GB or more |
| RAM | 16 GB, pagefile on an SSD | 32 GB |
| OS | Windows 10 (64-bit) | Windows 11 |
| Driver | Current AMD Adrenalin | Current AMD Adrenalin |

NVIDIA and Intel GPUs are not supported.

## Quick start

1. Download the latest zip from [Releases](../../releases) and extract it to a folder on an SSD.
2. Run `VIctory Launcher.cmd`.
3. Click `...` next to **Game folder** and pick the folder that holds your own files.
4. Click **Warm Shaders** once and let it finish, then click **PLAY**.

The launcher detects your GPU generation, VRAM, RAM and CPU threads and picks settings to match. Settings are saved to `victory.ini` next to the launcher.

## Launcher options

| Option | Choices | Notes |
|---|---|---|
| Quality | Auto, High, Medium, Low | Auto: High on 16 GB+ VRAM, Medium on 12 GB, Low below |
| Resolution | Auto, 1080p, 1440p, 4K | Auto: 1440p on 16 GB+ VRAM, 1080p below |
| Console profile | Auto, Series X, Series S | Auto: Series X needs 32 GB RAM and 16 GB VRAM; otherwise Series S |
| Frame rate | Locked 30, Locked 30 + Frame Gen, Uncapped (unstable) | Frame Gen uses AMD FidelityFX |
| Ray tracing | Off, Software | Software costs performance |
| Window | Borderless, Windowed | |
| F3 overlay at start | Off, On | F3 toggles it in game either way |
| Mouse and keyboard | On, Off | |
| Advanced switches | `KEY=value` pairs (keys starting with `VICTORY_` or `MIMALLOC_`) | `;` separated (values may contain spaces); for testing only |

| Button | What it does |
|---|---|
| PLAY | Starts the game with the settings above |
| Warm Shaders | Builds the shader cache ahead of time (run once, and after updates) |
| Fix Shaders | Moves the shader cache aside so it is rebuilt; run Warm Shaders next |
| Import Save | Imports a save from a zip |
| Logs | Opens the `logs` folder (one run log and settings file per launch) |
| Updates | Checks this repository's GitHub releases for a newer version |

## Controls

| Key | Action |
|---|---|
| F3 | FPS / stats overlay |
| F11 or Alt+Enter | Borderless fullscreen on/off |
| F2 or `~` | Mouse-look on/off (Esc frees the cursor) |
| Mouse and keyboard | Mapped to the controller when "Mouse and keyboard" is On |

A controller works as well.

## Troubleshooting

- **Black screen or crash at start:** update the AMD driver and install the Visual C++ 2015-2022 x64 runtime. Check the newest `logs\run-*.log`.
- **Stutter in new areas:** run **Warm Shaders** again. If visuals are broken after an update, use **Fix Shaders** and then **Warm Shaders**.
- **Out of memory / exits mid-game:** set Console profile to Series S and Quality to Low, and make sure the pagefile is on an SSD and system managed.
- **Textures load late or look wrong:** lower Quality one step; close other GPU-heavy apps.
- **Reporting a bug:** attach the `run-*.log` and `settings-*.txt` from the same launch (Logs button).

## Credits

Built on [Marvisak/VIctory](https://github.com/Marvisak/VIctory) and the community forks [RAZDA4A-XEN](https://github.com/crossducking/RAZDA4A-XEN), hazza, LibsMQG/hle-d3d12-amd, VIctory-RX7600 and OP-lite. See [THIRD-PARTY.md](THIRD-PARTY.md).

## License

GPL-3.0, see [LICENSE](LICENSE). Bundled third-party binaries keep their own licenses (see [THIRD-PARTY.md](THIRD-PARTY.md)). Not affiliated with or endorsed by Microsoft or AMD.
