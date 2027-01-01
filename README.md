# wsl-cleaner

**English** | [日本語](README.ja.md)

An interactive, safe-by-default shell script that reclaims disk space inside a
**WSL2** Linux distro — then shows you how to actually shrink the Windows
`.vhdx`.

WSL2 stores your Linux filesystem in a virtual disk (`ext4.vhdx`) that **grows
but never shrinks on its own**. Deleting files inside the guest lowers `df used`,
but the `.vhdx` keeps hogging your C: drive until you trim and compact it. This
tool automates the cleanup and walks you through the compaction.

## Highlights

- **Measures first** — every category is measured at the same time, then a chart
  shows where the space is before the first question.
- **Safe by default** — every category asks before touching anything. What you may
  still need (containers, images, virtualenvs, models, recent builds) is picked
  item by item, and folders a running process has open are skipped.
- **`--dry-run`** — preview exactly what would run; deletes nothing.
- **Portable** — no hardcoded paths; discovers work under `$HOME` and skips
  tool-internal dirs (`.cache`, `.cargo`, IDE servers, …). Runs on any WSL2 distro.
- **Idempotent** — re-run any time; missing targets are skipped.
- **Targets the real offenders** — Rust `target/` dirs (shared ones in `~/.cache`
  and `~/.local/share` too), `node_modules`, package-manager caches, Docker, large
  folders in `~/.cache`, old tool versions, finished [Orca](https://github.com/stablyai/orca)
  worktrees, Nix, logs, the distro package cache and unused locales.
- **Shows what it is doing** — a live row per category while measuring, a bar by
  bytes freed while deleting, progress on the Windows Terminal tab and taskbar
  button, and a closing checklist with the size and time of each step.

## Quick start

```bash
git clone https://github.com/UTshion/wsl_cleaner.git
cd wsl_cleaner

# 1. See what it would do (nothing is deleted):
./wsl-cleaner.sh --dry-run

# 2. Run it interactively (confirm each category):
./wsl-cleaner.sh

# 3. From Windows, actually shrink the disk (the script prints this too):
#    (at the end the script offers to open windows/CDriveCleaner.ps1, which does this for you)
#    wsl --shutdown
#    wsl --manage <DistroName> --compact      # WSL 2.9.8 or later
```

## Options

| Flag | Effect |
|------|--------|
| `--dry-run` | Preview only. No deletion, no config changes. |
| `--yes`, `-y` | Auto-run the *safe* categories (old build output, caches); still asks for everything else. |
| `--include-cuda` | Also offer to remove a system CUDA toolkit (`/opt/cuda`). Off by default. |
| `--lang ja\|en\|auto` | Language of the messages (default `auto`, see [Language](#language)). |
| `--help`, `-h` | Show usage. |

## Language

Messages appear in Japanese or English. The first of these that names a language
decides:

1. `--lang ja` or `--lang en`
2. the environment variable `WSL_CLEANER_LANG` (`ja`, `en` or `auto`)
3. the locale: `LC_ALL`, `LC_MESSAGES`, then `LANG` (`LANGUAGE` takes precedence
   over them, except in the `C` locale)
4. `LANG` in `/etc/locale.conf` or `/etc/default/locale`, when no locale is set

Any other language gets English. The Windows script follows the first two as `-Lang`
and `WSL_CLEANER_LANG`, then the display language of Windows. Only the text changes:
answers such as `y`, options and exit codes are the same in both languages.

## Environment overrides

| Variable | Default | Purpose |
|----------|---------|---------|
| `WSL_CLEANER_ROOTS` | `$HOME` | Colon-separated extra dirs to scan for projects. |
| `WSL_CLEANER_STALE_DAYS` | `14` | Projects untouched for this many days count as old. Only old build output is removed by `--yes`. |
| `WSL_CLEANER_NIX_KEEP_DAYS` | `14` | Nix generations older than this are offered for removal. |
| `WSL_CLEANER_ORCA_ROOT` | `~/orca/workspaces` | Where Orca keeps its worktrees. |
| `WSL_CLEANER_KEEP_LOCALES` | `en C` and your `$LANG` | Space-separated locale prefixes to keep. e.g. `"en ja C"`. |
| `WSL_CLEANER_EXCLUDE` | (built-in list) | Space-separated dir basenames to never descend into. |
| `WSL_CLEANER_LANG` | `auto` | Language of the messages: `ja`, `en` or `auto`. |
| `WSL_CLEANER_GOAL_GB` | `20` | Reclaim goal in GiB. The end-of-run progress bar reaches 100% at this much freed. |

At the end the script prints how much was reclaimed and a bar that fills as you
approach the goal. `sudo` asks for your password once, when the first step that
needs it runs.

```bash
# Also scan an extra code dir, and count projects as old after 30 days:
WSL_CLEANER_STALE_DAYS=30 WSL_CLEANER_ROOTS="$HOME:$HOME/work" ./wsl-cleaner.sh
```

## ⚠️ Important

Freeing space **inside** the guest does **not** shrink the Windows `.vhdx` by
itself. You must run the host-side steps the script prints at the end
(`wsl --shutdown`, then compact). It reads the size of the `.vhdx` from Windows and
tells you how much compacting should give back. Docker Desktop keeps its data in a
**separate** `docker_data.vhdx` that must be compacted too.

The script never rewrites git history and never removes Docker volumes. Stopped
containers, images, virtualenvs, worktrees and CUDA are never removed without
your choice, not even with `--yes`.

## Documentation

- [docs/usage.md](docs/usage.md) — full walkthrough of every category, risks, and the host-side compaction ([日本語](docs/usage.ja.md)).
- [docs/windows.md](docs/windows.md) — `windows/CDriveCleaner.ps1`, which cleans the Windows drives and does the compaction ([日本語](docs/windows.ja.md)).

## Requirements

Bash, coreutils, `findmnt`, and `sudo` for the system-level steps. Optional
tools are used only when present (`uv`, `pnpm`, `npm`, `go`,
`docker`, `nix`, `git`, `paccache`, `tune2fs`).

## Credits

The progress bar, the spinners and the layouts of the live table, the chart and the
closing checklist are ported from [cli-kit](https://github.com/benjilx/cli-kit)
(MIT, © 2026 Ben Gordon). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

[MIT](LICENSE)
