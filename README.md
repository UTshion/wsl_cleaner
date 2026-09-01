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

- **`--analyze` first** — a read-only disk map that tells you where the bytes
  actually went, and how many of them this script can reclaim, before you
  delete anything.
- **Three tiers** — `safe` / `deep` / `max`. You pick how much regeneration
  cost you're willing to pay. Nothing irreplaceable is ever touched.
- **Genuinely unattended** — `-y` runs every module in the chosen tier with no
  prompts, and authenticates `sudo` once up front so nothing stalls midway.
- **`--dry-run`** — preview exactly what would run; deletes nothing.
- **Per-module accounting** — the summary shows how much each module freed, so
  you learn where your disk goes.
- **Diagnoses the real problem** — checks whether `sparseVhd` is enabled in
  your `.wslconfig`. If it isn't, cleaning the guest will *never* shrink the
  `.vhdx`, and the script tells you so.
- **Targets the real offenders** — the shared Cargo target dir, `uv` / `bun` /
  `go` / `npm` caches, the whole of `~/.cache`, the Nix store, stale toolchains
  and IDE server builds, model caches, `node_modules`, Docker, journal,
  distro package cache, docs/man/locales, and the ext4 5% reserved-block waste.
- **Idempotent & portable** — re-run any time; no hardcoded paths; missing
  targets are skipped. Runs on any WSL2 distro.

## Quick start

```bash
git clone git@github.com:UTshion/wsl_cleaner.git
cd wsl_cleaner

# 1. Where did the space go? (read-only, deletes nothing)
./wsl-cleaner.sh --analyze

# 2. Preview the most aggressive run:
./wsl-cleaner.sh --dry-run --level max

# 3. The usual command — unattended, deep tier:
./wsl-cleaner.sh -y --level deep

# 4. From Windows, actually shrink the disk (the script prints this too):
#    wsl --shutdown
#    wsl --manage <DistroName> --set-sparse true
```

## Tiers

| Level | What it does | Cost of undoing it |
|-------|--------------|--------------------|
| `safe` (default) | Pure caches and regenerable build artifacts, age-pruned via `--keep-days` (default 14). Warm entries survive. | Nearly none — a few incremental rebuilds. |
| `deep` | Full cache wipes regardless of age, Nix GC of old generations, stale toolchains and IDE server builds, docs + man pages + locales. | Slower next build / install. Nothing lost permanently. |
| `max` | `deep` plus large model caches (HuggingFace, torch) and the system CUDA toolkit. | Gigabytes of re-downloads. Opt in deliberately. |

Model caches and CUDA are **never** touched unless you ask for them, either via
`--level max` or the individual `--include-models` / `--include-cuda` flags.

## Options

| Flag | Effect |
|------|--------|
| `--analyze`, `-a` | Print a disk map and a reclaimable-by-tier breakdown, then exit. Deletes nothing. |
| `--dry-run`, `-n` | Preview every action. No deletion, no config changes. |
| `--yes`, `-y` | Never prompt. Run every module in the active tier. |
| `--level LEVEL`, `-l` | `safe` (default), `deep`, or `max`. |
| `--keep-days N`, `-k` | Age threshold for the `safe` tier. Default `14`. |
| `--include-models` | Also remove HuggingFace / torch model caches. Implied by `--level max`. |
| `--include-cuda` | Also remove a system CUDA toolkit (`/opt/cuda`). Implied by `--level max`. |
| `--no-sudo` | Skip everything that needs root. |
| `--no-trim` | Skip the final `fstrim`. |
| `--goal-gb N` | Progress bar reaches 100% at N GiB freed. Default `20`. |
| `--help`, `-h` | Show usage. |

## Environment overrides

| Variable | Default | Purpose |
|----------|---------|---------|
| `WSL_CLEANER_ROOTS` | `$HOME` | Colon-separated extra dirs to scan for projects. |
| `WSL_CLEANER_KEEP_LOCALES` | `en C` | Space-separated locale prefixes to keep. e.g. `"en ja C"`. |
| `WSL_CLEANER_EXCLUDE` | (built-in list) | Space-separated dir basenames to never descend into. |
| `WSL_CLEANER_GOAL_GB` | `20` | Reclaim goal in GiB. The end-of-run progress bar reaches 100% at this much freed. |

The run ends with a per-module breakdown of what was freed, a total, and a
progress bar that fills as you approach the goal. When system steps are
included you enter your `sudo` password **once**, before any module runs, so a
`-y` run never blocks waiting for input.

```bash
# Japanese user, also scanning an extra code dir:
WSL_CLEANER_KEEP_LOCALES="en ja C" WSL_CLEANER_ROOTS="$HOME:/mnt/d/code" ./wsl-cleaner.sh
```

## ⚠️ Important

Freeing space **inside** the guest does **not** shrink the Windows `.vhdx` by
itself. You must run the host-side steps the script prints at the end
(`fstrim` → `wsl --shutdown` → compact / `--set-sparse`). The script checks
your `.wslconfig` and warns you if `sparseVhd=true` is missing — that single
setting is the usual reason a cleaned-up distro still shows a huge `.vhdx`.
If you use Docker Desktop's WSL integration, its data lives in a **separate**
`docker_data.vhdx` that must be compacted too.

What the script will **not** do: rewrite git history, remove named Docker
volumes, delete a `node_modules` without a lockfile, delete a virtualenv
without a manifest, or touch your own data directories. `--analyze` lists any
non-dotfile directory over 2 GiB under `$HOME` as "yours to judge" rather than
proposing to delete it.

## Documentation

- [docs/usage.md](docs/usage.md) — full walkthrough of every category, risks, and the host-side compaction ([日本語](docs/usage.ja.md)).

## Requirements

Bash, coreutils, `findmnt`, and `sudo` for the system-level steps. Optional
tools are used only when present (`cargo`, `uv`, `bun`, `pnpm`, `npm`, `go`,
`pip`, `docker`, `nix`, `git`, `paccache`, `tune2fs`).

## License

[MIT](LICENSE)
