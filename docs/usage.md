# wsl-cleaner — Detailed usage

[English] | [日本語](usage.ja.md)

This document explains what each module does, why the space accumulates, the
risk level, and the crucial host-side step that actually shrinks the Windows
`.vhdx`.

## Table of contents

1. [How WSL2 disk growth works](#1-how-wsl2-disk-growth-works)
2. [Finding out where the space went](#2-finding-out-where-the-space-went)
3. [Running the script](#3-running-the-script)
4. [Tiers: safe / deep / max](#4-tiers-safe--deep--max)
5. [What each module cleans](#5-what-each-module-cleans)
6. [System-level (sudo) modules](#6-system-level-sudo-modules)
7. [Host-side: shrinking the .vhdx](#7-host-side-shrinking-the-vhdx)
8. [Prevention](#8-prevention)
9. [Safety model & guarantees](#9-safety-model--guarantees)
10. [Troubleshooting](#10-troubleshooting)

---

## 1. How WSL2 disk growth works

Your WSL2 distro's filesystem lives in a virtual disk file on Windows, typically:

```
%LOCALAPPDATA%\Packages\<DistroPackage>\LocalState\ext4.vhdx
```

This is a **dynamically expanding** VHDX: it grows as the guest writes data, but
it does **not** shrink when you delete files. So there are two distinct numbers:

- **Guest usage** — what `df -h /` reports inside Linux. Cleaning lowers this.
- **Host footprint** — the size of the `.vhdx` file on your C: drive, i.e. what
  WizTree or Explorer shows you. This only drops after you *trim* freed blocks
  (`fstrim`) and then *compact* the VHDX from Windows.

A gap between the two is normal and expected. If WizTree says 169 GB and
`df` says 141 GB, the 28 GB difference is the VHDX's high-water mark: blocks it
once used and never gave back.

`wsl-cleaner` handles the guest number end-to-end and takes you up to `fstrim`;
the compaction is a Windows-side action (§7) because it requires WSL to be shut
down. The script also inspects your `.wslconfig` and tells you whether
`sparseVhd=true` is set — without it, that gap only ever grows.

> **Docker Desktop note:** if you use Docker Desktop's WSL integration, its
> images/volumes live in a **separate** `docker_data.vhdx` (often under
> `%LOCALAPPDATA%\Docker` or a custom drive). It is frequently the single
> largest hidden consumer and must be compacted independently.

---

## 2. Finding out where the space went

Start here. `--analyze` is read-only and deletes nothing:

```bash
./wsl-cleaner.sh --analyze
```

It prints three things:

**A disk map** — the largest consumers, merging the top level of `/`, the top
level of `$HOME`, and the top level of `~/.cache`, so nested hogs surface next
to their parents:

```
  Largest consumers
   102.7 GiB  /home
    66.6 GiB  /home/satellite/.cache
    35.1 GiB  /home/satellite/.cache/cargo-target
    24.3 GiB  /nix
    16.3 GiB  /home/satellite/.cache/uv
    14.3 GiB  /home/satellite/.cache/huggingface
```

**A reclaim estimate, tagged by tier** — so you can see what `safe` buys you
versus what you'd only get at `deep` or `max`:

```
  Reclaimable by this script
    35.1 GiB  safe   Rust shared target dir
    16.3 GiB  safe   uv (Python) cache
    24.3 GiB  deep   Nix store*
    14.7 GiB  max    HuggingFace/torch models
  ------------------------------------------------
   103.6 GiB  total candidate
```

`*` The Nix row shows the whole store; GC reclaims only unreferenced paths.

**Large data it will not touch** — every non-dotfile directory over 2 GiB under
`$HOME`. These are listed for your judgement only; the script never proposes to
delete them. Media, datasets, and model checkpoints you downloaded yourself
live here, and only you know which are still needed.

---

## 3. Running the script

```bash
./wsl-cleaner.sh --analyze              # read-only report
./wsl-cleaner.sh --dry-run --level max  # preview the most aggressive run
./wsl-cleaner.sh                        # interactive, safe tier
./wsl-cleaner.sh -y --level deep        # unattended, deep tier
```

Interactively, each module prints its findings then asks `[Y/n]` — note that
**Enter accepts**. Answer `n` to skip. With `-y` nothing is asked at all. Under
`--dry-run` no prompt appears and nothing is deleted; you see `[dry-run]` lines
showing exactly what *would* happen.

### Scope: which directories are scanned

The script scans `$HOME` down to a depth of 8, but **prunes** tool-internal
directories so it never deletes a `node_modules` or `.venv` belonging to an
installed tool (VS Code/Cursor server extensions, package-manager internals,
etc.). The prune list includes `.cache`, `.cargo`, `.rustup`, `.npm`, `.local`,
`.vscode-server`, `.cursor-server`, `nix`, and more.

Those pruned directories are **not** ignored — they're handled by dedicated
modules that know the right tool-specific command for each (`uv cache prune`,
`nix-collect-garbage`, and so on). Pruning them from the generic scan just
prevents blind `rm -rf` on paths where a targeted command is safer.

Add extra roots (e.g. code on another drive) with `WSL_CLEANER_ROOTS`, and
adjust the prune list with `WSL_CLEANER_EXCLUDE`.

### Per-module accounting

Every module measures `df` before and after itself, so the summary tells you
exactly where your disk went:

```
  Reclaimed per module
    34.8 GiB  Rust shared target dir (~/.cache/cargo-target)
    16.3 GiB  Package-manager & toolchain caches
     9.1 GiB  Nix store optimise + garbage collect
     1.6 GiB  IDE remote servers

  Total
  used: 141.2 GiB  ->  74.9 GiB   (freed 66.3 GiB, goal 20 GiB)
  ████████████████████████████████ 100%  toward 20 GiB goal
```

The bar reaches **100% at the reclaim goal** (`--goal-gb`, default 20 GiB) and
turns green once you hit it. Under `--dry-run` the bar shows 0%.

### sudo: one password prompt, up front

`sudo` is authenticated **once, before any module runs**, reading your password
directly from the terminal. A background keepalive refreshes the timestamp for
the rest of the run. This means a `-y` run never stalls halfway through waiting
for input — which matters when the run takes several minutes.

If `sudo` is unavailable or authentication fails, every root-requiring module
self-skips and the script prints the equivalent manual commands. `--no-sudo`
does the same deliberately.

---

## 4. Tiers: safe / deep / max

The tier is the single knob that decides how much regeneration cost you accept.
No tier deletes anything irreplaceable.

### `safe` (default)

Age-based pruning via `--keep-days` (default 14). Caches you've touched
recently survive; cold entries go. Specifically:

- Cargo target dir: `incremental/` and `examples/` removed outright (pure
  cache), compilation units older than `--keep-days` pruned.
- `uv cache prune`, `pnpm store prune`, `go clean -cache` — the tools' own
  "remove what's unreferenced" commands, not full wipes.
- `~/.cache/*` subdirectories pruned by age rather than emptied.

Use this for a routine weekly run. The cost is a handful of incremental
rebuilds.

### `deep`

Everything in `safe`, but unconditional:

- Cargo target dir emptied completely (next build is a full rebuild).
- `uv cache clean`, `go clean -modcache`, `~/.m2/repository`, `~/.gradle/caches`
  and friends removed entirely.
- `nix-collect-garbage -d` — deletes **all** old generations, so you lose
  rollback targets. The current generation is untouched.
- Non-default rustup toolchains uninstalled; `rust-docs` removed (often ~900 MB).
- All but the newest managed CPython removed, *except* versions pinned by a
  `.python-version` anywhere in your scan roots.
- All but the newest IDE remote-server build removed; `workspaceStorage` and
  editor `History` older than 30 days pruned.
- `/usr/share/doc`, `/usr/share/man`, `/usr/share/info` emptied; locales pruned.

This is the recommended setting for a real reclaim. Nothing is lost
permanently — the cost is download and rebuild time.

### `max`

Everything in `deep`, plus the two categories that cost real bandwidth:

- **Model caches** — `~/.cache/huggingface/hub`, `~/.cache/torch/hub`,
  `~/.cache/whisper`, and similar. Frequently 10–20 GB. Re-downloaded
  automatically on next use, but that can be a very long wait.
- **System CUDA toolkit** — `/opt/cuda` or `/usr/local/cuda`, typically ~5 GB.
  Removing it breaks `nvcc` and local CUDA compilation. Your GPU *runtime* is
  unaffected: WSL provides the driver libraries via `/usr/lib/wsl`, so
  PyTorch and other pre-built CUDA wheels keep working.

Both can be enabled individually at a lower tier with `--include-models` and
`--include-cuda`.

---

## 5. What each module cleans

| # | Module | Min tier | Typical size | Regenerated by | Risk |
|---|--------|----------|--------------|----------------|------|
| 1 | **Rust shared target dir** (`~/.cache/cargo-target`) | safe | often the largest single item | `cargo build` | Low. Next build is slower once. |
| 2 | **Per-project build artifacts** — `target/`, `.next`, `.nuxt`, `.turbo`, `.svelte-kit`, `.angular`, `.vite`, `.output`, `__pycache__`, `.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `.tox`, `.terraform` | safe | GBs | a rebuild / `terraform init` | Low. |
| 3 | **node_modules** (lockfile present) | safe | GBs | `npm ci` / `pnpm i` / `bun i` | Low. Reinstalled from lockfile. |
| 4 | **PM/toolchain caches** — cargo, uv, bun, pnpm, npm, go, pip, poetry, maven, gradle, composer, gem, deno | safe | GBs | re-downloaded on next use | Low. Pure download caches. |
| 5 | **Generic `~/.cache` sweep** — browsers, playwright/puppeteer, typescript, prisma, fontconfig, editors, and ~30 more; plus Trash and stale `/tmp` | safe | MBs–GBs | recreated on demand | Low. |
| 6 | **Nix** — `nix store optimise` + `nix-collect-garbage` | safe | GBs | rebuilt / refetched | Low at `safe` (age-based). At `deep`, old generations are gone. |
| 7 | **Docker** — unused images + build cache | safe | GBs | rebuilt / repulled | Low. Named volumes kept (no `--volumes`). |
| 8 | **Python virtualenvs** — `.venv`/`venv` | safe | GBs each | `uv sync` / `pip install -r` | Low–Medium. Only removed when a manifest exists. |
| 9 | **Stale runtimes & toolchains** — extra rustup toolchains, `rust-docs`, old CPythons, old node versions | deep | GBs | reinstall via the version manager | Low. Pinned versions are detected and kept. |
| 10 | **IDE remote servers** — VS Code / Cursor / Windsurf | safe | GBs | re-downloaded by the IDE on connect | Low. At `deep`, only the newest build is kept. |
| 11 | **Model caches** — HuggingFace, torch, whisper | max | 10–20 GB | re-downloaded on next use | **Medium — opt-in.** Large, slow downloads. |
| 12 | **System: package cache + journal** | safe (sudo) | GBs | re-downloaded | Low. Also removes orphan packages and rotated logs. |
| 13 | **System: docs, man, locales** | deep (sudo) | hundreds of MB | package reinstall | Low. You lose offline `man`. |
| 14 | **ext4 reserved blocks** 5% → 1% | safe (sudo) | tens of GB of *headroom* | n/a | Low, one-time. See §6. |
| 15 | **System CUDA toolkit** | max (sudo) | ~5 GB | reinstall the package | **Medium — opt-in.** Breaks `nvcc`, not the GPU runtime. |
| 16 | **Git repack** — `git gc --aggressive` on repos >100 MB | safe | MBs | n/a (in-place) | Low. No history rewrite. See below. |
| 17 | **Prevention** — configure a shared Cargo target dir | safe | n/a | n/a | Low, config only. |

**Module 1 — the shared Cargo target dir.** If you took module 17's advice (or
set `build.target-dir` yourself), *all* your Rust builds write into one
directory. That's excellent for avoiding per-project duplication, but the
directory is **not self-limiting**: it accumulates artifacts from every project
you've ever built and nothing evicts them. It is very often the largest single
consumer on a Rust developer's WSL disk — tens of GB, with `debug/deps` and
`debug/incremental` dominating. This module is what keeps it in check, and it's
the main reason to run the script periodically rather than once.

**Module 3 — node_modules.** Removed only when the project has both a
`package.json` and a lockfile, so reinstallation is deterministic. Anything
without a lockfile is listed and kept.

**Module 8 — virtualenvs.** Split into two passes. Environments whose project
has a manifest (`uv.lock` / `requirements.txt` / `pyproject.toml` /
`Pipfile.lock`) are grouped and offered for removal. Environments *without* a
manifest are listed but never auto-removed, because regeneration isn't
guaranteed. ML environments (torch + CUDA libraries) are multi-GB and slow to
re-download — consider `--keep-days` habits over deleting the one you use daily.

**Module 16 — git repack.** A plain `git gc` reclaims loose objects and repacks,
which is always safe. However, if a repo bloated because **large files were
committed and later deleted**, `gc` alone won't shrink it — those blobs are
still reachable from history. Fixing that requires either a fresh `git clone`
(if the remote is already clean) or `git filter-repo` (a **history rewrite**).
This script deliberately does **neither** automatically — rewriting history on a
shared repository breaks everyone else's clones. Do that manually, with care,
only on repos you control.

---

## 6. System-level (sudo) modules

- **journal vacuum** — `journalctl --vacuum-size=200M` (50M at `deep`). Drops
  old logs only.
- **distro package cache** — Arch: `paccache -rk1` (keeps 1 version each) plus
  `paccache -ruk0` (drops cached packages you no longer have installed), or
  `pacman -Sc`/`-Scc`; Debian/Ubuntu: `apt-get clean` + `autoremove --purge`;
  also `dnf` and `zypper`. Orphan packages are removed where the package manager
  can identify them.
- **rotated logs & coredumps** — `*.gz`/`*.old`/`*.N` under `/var/log`, and
  `/var/lib/systemd/coredump`.
- **docs, man, info** (`deep`) — emptied. Packages still work; you just lose
  offline documentation.
- **unused locales** (`deep`) — prunes `/usr/share/locale/*` except the prefixes
  in `WSL_CLEANER_KEEP_LOCALES` (default `en C`; set `"en ja C"` for Japanese).
  Reinstalled on package upgrades unless you add a `NoExtract` rule (see §8).
- **ext4 reserved blocks 5% → 1%** — `tune2fs -m 1 <root-device>`. On a large
  WSL root disk the default 5% root reserve can be **tens of GB** of unusable
  space. Lowering it to 1% is an online, non-destructive metadata change that
  immediately increases *available* free space. This is a **one-time** action;
  the script detects when you're already at 1% and skips. **Do not use `-m 0`**:
  removing the reserve entirely raises fragmentation risk and can lock out root
  when the disk is full.
- **system CUDA** (`--include-cuda` / `--level max`) — off by default. Uses the
  package manager where it owns the directory, falling back to `rm -rf`.

> `tune2fs -m 1` increases *usable free space* but does not itself reduce the
> `.vhdx` footprint — its value is giving you a big cushion before the disk
> grows again.

---

## 7. Host-side: shrinking the .vhdx

After running the cleanup and the `fstrim` step, do this from **Windows**:

```powershell
wsl --shutdown

# Preferred (modern WSL): sparse mode; the disk self-compacts on shutdown.
wsl --manage <DistroName> --set-sparse true
#   list names with:  wsl -l -v
#   already sparse? toggle false -> true to force a re-optimise.

# Alternative A (Hyper-V present): direct compaction
Optimize-VHD -Path "C:\path\to\ext4.vhdx" -Mode Full

# Alternative B (no Hyper-V / Home edition): diskpart
diskpart
  select vdisk file="C:\path\to\ext4.vhdx"
  attach vdisk readonly
  compact vdisk
  detach vdisk
  exit
```

Find the VHDX path:

```powershell
Get-ChildItem -Recurse $env:LOCALAPPDATA\Packages -Filter *.vhdx |
  Select FullName,@{n='GB';e={[math]::Round($_.Length/1GB,1)}}
```

Make it automatic on every shutdown — add to `%UserProfile%\.wslconfig`:

```ini
[experimental]
sparseVhd=true
```

The script checks this file for you at the end of every run and warns if the
setting is missing. **This is the most common reason a cleaned-up distro still
shows a huge `.vhdx` in WizTree.**

**Docker Desktop users:** repeat the compaction for `docker_data.vhdx`, or use
Docker Desktop → Settings → Resources to reclaim its disk.

---

## 8. Prevention

- **Shared Cargo target dir** (offered by module 17). Point every Rust build at
  one directory so dependencies aren't duplicated per project:
  ```toml
  # ~/.cargo/config.toml
  [build]
  target-dir = "/home/<you>/.cache/cargo-target"
  ```
  Remember it grows without bound — pair it with periodic runs of this script.
  Consider [`sccache`](https://github.com/mozilla/sccache) too, to make the
  post-clean rebuild cheap.
- **Keep locales/docs pruned across upgrades** — add to `/etc/pacman.conf`
  (Arch):
  ```
  NoExtract = usr/share/locale/* !usr/share/locale/{en,ja,C}*
  NoExtract = usr/share/doc/*
  NoExtract = usr/share/man/*
  ```
- **Enable `sparseVhd=true`** in `.wslconfig` (see §7) so freed space returns to
  Windows automatically on shutdown.
- **Schedule a safe-tier run** weekly — it's non-destructive by design:
  ```
  0 3 * * 0  /path/to/wsl-cleaner.sh -y --no-sudo >> ~/.local/state/wsl-cleaner.log 2>&1
  ```
  Keep `sudo` steps out of unattended runs unless you have a NOPASSWD rule.

---

## 9. Safety model & guarantees

- **Nothing is deleted without confirmation** unless you pass `-y`, which is an
  explicit request for an unattended run.
- **Tiers are opt-in ladders.** `safe` never does an unconditional wipe;
  model caches and CUDA require `max` or an explicit `--include-*` flag.
- **`--dry-run` performs zero writes** — no deletions, no config edits.
- **`--analyze` is strictly read-only.**
- **Tool-internal directories are pruned** from the generic scan, so an
  installed tool's vendored `node_modules`/`venv` is never removed.
- **node_modules are removed only when a lockfile exists**; virtualenvs only
  when a manifest exists. Both guarantee a reproducible restore.
- **Your data directories are never touched.** The script only deletes from
  known cache/artifact locations. It reports large personal directories but
  makes no proposal about them.
- **Pinned language versions are detected** via `.python-version` and kept.
- **Named Docker volumes are preserved** (the script never passes `--volumes`).
- **Git history is never rewritten.** Only a plain, reversible `git gc` is run.
- **Missing tools are skipped**, not errored — the script degrades gracefully.

---

## 10. Troubleshooting

- **"Guest freed space but the `.vhdx` didn't shrink."** Almost always
  `sparseVhd`. Check the "Host reclaim readiness" block the script prints at the
  end. Otherwise you skipped the host-side step: run `fstrim`, then
  `wsl --shutdown`, then compact/set-sparse (§7). If it *still* won't shrink and
  you use Docker Desktop, you're looking at the wrong VHDX — compact
  `docker_data.vhdx` as well.
- **`Optimize-VHD` is unavailable.** You're on Windows Home / without Hyper-V.
  Use `wsl --manage --set-sparse true` or the `diskpart compact vdisk` path.
- **`sudo` is denied / not present.** Root-requiring modules self-skip and the
  script prints the commands so you can run them manually.
- **The run takes a long time.** `du` over a 100 GB+ filesystem is genuinely
  slow, and `--analyze` walks it several times. This is I/O, not a hang.
- **A project rebuild is slow after cleanup.** Expected — you removed its build
  cache. Use `--keep-days` (higher = more retained) at the `safe` tier, and the
  shared Cargo target dir + `sccache` (§8) to soften it.
- **`nix-collect-garbage` freed less than the store's size.** Expected. GC only
  removes paths not referenced by a live profile or generation. `--level deep`
  adds `-d` to drop old generations, which frees considerably more.
- **Reserved-block change didn't lower `df used`.** Correct — `tune2fs -m 1`
  raises *available* free space, it doesn't reduce *used*. It's a headroom
  change, not a deletion.
