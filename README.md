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

- **Safe by default** — every category asks `y/N` before touching anything.
- **`--dry-run`** — preview exactly what would run; deletes nothing.
- **Portable** — no hardcoded paths; discovers work under `$HOME` and skips
  tool-internal dirs (`.cache`, `.cargo`, IDE servers, …). Runs on any WSL2 distro.
- **Idempotent** — re-run any time; missing targets are skipped.
- **Targets the real offenders** — Rust `target/` dirs, `node_modules`,
  framework build caches, package-manager caches, Docker, Nix, journal,
  distro package cache, unused locales, and the ext4 5% reserved-block waste.

## Quick start

```bash
git clone https://github.com/UTshion/wsl_cleaner.git
cd wsl_cleaner

# 1. See what it would do (nothing is deleted):
./wsl-cleaner.sh --dry-run

# 2. Run it interactively (confirm each category):
./wsl-cleaner.sh

# 3. From Windows, actually shrink the disk (the script prints this too):
#    wsl --shutdown
#    wsl --manage <DistroName> --set-sparse true
```

## Options

| Flag | Effect |
|------|--------|
| `--dry-run` | Preview only. No deletion, no config changes. |
| `--yes`, `-y` | Auto-run the *safe* tiers (regenerable caches/artifacts); still prompts for everything else. |
| `--include-cuda` | Also offer to remove a system CUDA toolkit (`/opt/cuda`). Off by default. |
| `--help`, `-h` | Show usage. |

## Environment overrides

| Variable | Default | Purpose |
|----------|---------|---------|
| `WSL_CLEANER_ROOTS` | `$HOME` | Colon-separated extra dirs to scan for projects. |
| `WSL_CLEANER_KEEP_LOCALES` | `en C` | Space-separated locale prefixes to keep. e.g. `"en ja C"`. |
| `WSL_CLEANER_EXCLUDE` | (built-in list) | Space-separated dir basenames to never descend into. |
| `WSL_CLEANER_GOAL_GB` | `20` | Reclaim goal in GiB. The end-of-run progress bar reaches 100% at this much freed. |

At the start and end the script prints how much was reclaimed and a progress
bar that fills as you approach the goal — so a good cleanup visibly hits 100%.
When system (sudo) steps run, you enter your password **once** at the start of
that section.

```bash
# Japanese user, also scanning an extra code dir:
WSL_CLEANER_KEEP_LOCALES="en ja C" WSL_CLEANER_ROOTS="$HOME:/mnt/d/code" ./wsl-cleaner.sh
```

## ⚠️ Important

Freeing space **inside** the guest does **not** shrink the Windows `.vhdx` by
itself. You must run the host-side steps the script prints at the end
(`fstrim` → `wsl --shutdown` → compact / `--set-sparse`). If you use Docker
Desktop's WSL integration, its data lives in a **separate** `docker_data.vhdx`
that must be compacted too.

The script never rewrites git history and never removes named Docker volumes.
Anything risky (virtualenvs, CUDA, git repacks) is opt-in per category.

## Documentation

- [docs/usage.md](docs/usage.md) — full walkthrough of every category, risks, and the host-side compaction ([日本語](docs/usage.ja.md)).

## Requirements

Bash, coreutils, `findmnt`, and `sudo` for the system-level steps. Optional
tools are used only when present (`cargo`, `uv`, `bun`, `pnpm`, `npm`, `go`,
`pip`, `docker`, `nix`, `git`, `paccache`, `tune2fs`).

## Credits

Progress bar and spinner frames are ported from
[cli-kit](https://github.com/benjilx/cli-kit) (MIT, © 2026 Ben Gordon).

## License

[MIT](LICENSE)
