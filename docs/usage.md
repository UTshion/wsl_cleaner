# wsl-cleaner — Detailed usage

[English] | [日本語](usage.ja.md)

This document explains what each category does, why the space accumulates, the
risk level, and the crucial host-side step that actually shrinks the Windows
`.vhdx`.

## Table of contents

1. [How WSL2 disk growth works](#1-how-wsl2-disk-growth-works)
2. [Running the script](#2-running-the-script)
3. [What each category cleans](#3-what-each-category-cleans)
4. [System-level (sudo) category](#4-system-level-sudo-category)
5. [Host-side: shrinking the .vhdx](#5-host-side-shrinking-the-vhdx)
6. [Prevention](#6-prevention)
7. [Safety model & guarantees](#7-safety-model--guarantees)
8. [Troubleshooting](#8-troubleshooting)

---

## 1. How WSL2 disk growth works

Your WSL2 distro's filesystem lives in a virtual disk file on Windows, typically:

```
%LOCALAPPDATA%\Packages\<DistroPackage>\LocalState\ext4.vhdx
```

This is a **dynamically expanding** VHDX: it grows as the guest writes data, but
it does **not** shrink when you delete files. So there are two distinct numbers:

- **Guest usage** — what `df -h /` reports inside Linux. Cleaning lowers this.
- **Host footprint** — the size of the `.vhdx` file on your C: drive. This only
  drops after you *trim* freed blocks (`fstrim`) and then *compact* the VHDX
  from Windows.

`wsl-cleaner` handles the first number and offers `fstrim`; the compaction is a
Windows-side action (§5) because it requires WSL to be shut down.

> **Docker Desktop note:** if you use Docker Desktop's WSL integration, its
> images/volumes live in a **separate** `docker_data.vhdx` (often under
> `%LOCALAPPDATA%\Docker` or a custom drive). It is frequently the single
> largest hidden consumer and must be compacted independently.

---

## 2. Running the script

```bash
./wsl-cleaner.sh --dry-run   # always start here
./wsl-cleaner.sh             # interactive
./wsl-cleaner.sh --yes       # auto-run safe categories, ask for the rest
```

First everything is measured at once, and a chart shows how much each category
could free:

```
== What can be freed ==
  safe  Old build output            ████████████████████████████  40.0 GiB
  safe  Package caches              ███████·····················  10.0 GiB
  ask   Docker containers + images  ███▌························   5.0 GiB
  ask   Large folders in ~/.cache   ██████████████··············  20.0 GiB
```

Then the categories come one after another. *safe* ones ask `y/N` (or run by
themselves with `--yes`). *ask* ones that hold several things list them, largest
first, and you answer with numbers:

```
  ? Remove which images? (e.g. 1 3-5, a = all, Enter = none)
```

Under `--dry-run` no question appears and nothing is deleted; the `[dry-run]`
lines show what *would* happen. Categories with less than 1 MiB are left out.

Without a terminal (cron, a pipe) only `--yes` does anything, and only for the
safe categories.

### Scope: which directories are scanned

By default the script scans `$HOME` down to a depth of 8, but **prunes**
tool-internal directories so it never deletes a `node_modules` or `.venv` that
belongs to an installed tool (VS Code/Cursor server extensions, package-manager
caches, etc.). The prune list includes `.cache`, `.cargo`, `.rustup`, `.npm`,
`.local`, `.vscode-server`, `.cursor-server`, and more, plus every hidden folder
directly under `$HOME`. The one exception is Cargo build folders in `~/.cache` and
`~/.local/share`, which are recognised by the marker file Cargo writes into them.

### What counts as old

A build folder is *old* when neither it nor the sources next to it changed in the
last 14 days (`WSL_CLEANER_STALE_DAYS`). For `node_modules` the git index counts
too. Old build output is in the safe tier. Recent build output is listed in a
category of its own, always asks, and is never removed by `--yes`.

Add extra roots (e.g. code on another drive) with `WSL_CLEANER_ROOTS`, and
adjust the prune list with `WSL_CLEANER_EXCLUDE`.

### Progress while it runs

While measuring there is one row per category, with a tick and the size as soon as
it is done. While deleting, the bar shows how much space has been gained so far:

```
  ✔ Package caches              ████████████████  10.0 GiB
  ◉ Recent build output               ████              3s
▒▒    Removing  ███████▊··················  3.0 GiB of 10.0 GiB  …me/you/app/target
```

Commands that print nothing until they are done run behind a spinner with the
elapsed time, and their output is printed afterwards. In Windows Terminal the
overall progress also appears on the tab and the taskbar button. All of this is
shown only on a terminal, never in pipes, logs or CI. `NO_COLOR` removes the
colours.

### Summary

At the end every category gets a line with the space it freed and the time it
took, followed by a bar that is full at `WSL_CLEANER_GOAL_GB` (default 20 GiB):

```
== Done ==
  ✔ Old build output            ████████████████  40.0 GiB  1:12
  ✔ Package caches              ████············  10.0 GiB  0:31
  · Unused locales              skipped
  2 of 3 done in 2:04
```

Then the script reads the size of the `.vhdx` files from Windows (read-only) and
prints how much compacting should give back, with the exact commands (§5).

### sudo: one password prompt

`sudo` asks for the password once, from the terminal, when the first step that
needs it runs.

---

## 3. What each category cleans

| Tier | Category | How it comes back | Notes |
|------|----------|-------------------|-------|
| safe | **Old build output**: Rust `target/`, `.next`, `.nuxt`, `.turbo`, `.svelte-kit`, `.parcel-cache`, `.mypy_cache`, `.ruff_cache`, `.pytest_cache` | next build | Untouched for 14+ days only. |
| safe | **Old node_modules** | `npm ci` / `pnpm i` / `bun i` | Only with a lockfile, and untouched for 14+ days. |
| safe | **Package caches**: uv, npm (`_npx` too), bun, pnpm, pip, Go, cargo registry, Nix downloads | downloaded again | Uses the tool's own command where there is one. |
| safe | **Editor server logs** | recreated | VS Code / Cursor, older than 2 days. |
| safe | **Docker build cache** | next `docker build` | Untagged images as well. Containers and tagged images stay. |
| safe | **Nix store** | rebuilt or fetched | Garbage collection, then `--optimise`. Old generations and unused direnv environments are separate questions. |
| ask | **Docker containers + images** | `docker pull` / build | Stopped containers, then images no container uses. You pick. |
| ask | **Recent build output** | next build | A full rebuild of something you are working on. |
| ask | **Project environments**: `.venv`, Lean `.lake`, Terraform providers | `uv sync`, `lake`, `terraform init` | Large downloads. Marked when no manifest is there. |
| ask | **Large folders in `~/.cache`** | depends on the tool | 100 MiB and up. Hugging Face models are listed one by one. |
| ask | **Old tool versions**: Claude Code, cursor-agent, editor servers, Orca's server | reinstall | The ones in use are not listed. |
| ask | **Orca workspaces** | `git worktree add` | See below. |
| ask | **Large Git repositories** | not needed | `git gc` where `.git` is over 100 MiB. |

**Build output.** Rust `target/` directories are the most common runaway. The
script removes the folder itself instead of calling `cargo clean`: with a shared
`target-dir` configured, `cargo clean` empties the shared folder and leaves the old
one where it is.

**Docker.** Earlier versions ran `docker system prune -af`, which also removes every
stopped container and with it whatever the container wrote outside a volume. Now
only the build cache and untagged images go without a choice. Volumes are only
mentioned, never removed.

**Orca workspaces.** [Orca](https://github.com/stablyai/orca) makes one git worktree
per task under `~/orca/workspaces`. Worktrees with uncommitted files, or with commits
that no branch holds, are shown but cannot be picked. The rest is removed with
`git worktree remove` (never `--force`), so branches and commits stay. Ignored files
in a worktree, such as an `.env`, are lost, and the list says so when there are any.
Folders that a terminal or an agent is working in are skipped. Leftover
`.orca-trash-*` folders are listed too.

**Git.** A plain `git gc` repacks without rewriting history. `--aggressive` is not
used, since it rewrites every pack for little gain. If a repository is large because
**big files were committed and later deleted**, `gc` cannot help: that takes a fresh
clone or `git filter-repo`, which rewrites history. The script does neither.

---

## 4. System-level (sudo) category

These need `sudo` and touch OS-managed areas. Each asks separately.

- **system logs + crash dumps** — `journalctl --vacuum-size=200M`, and the core
  dumps in `/var/lib/systemd/coredump`.
- **distro package cache** — Arch: `paccache -rk1` and `-ruk0` (one version of each
  installed package stays) or `pacman -Sc` without `pacman-contrib`; Debian/Ubuntu:
  `apt-get clean` + `autoremove`. Orphan packages are listed before you are asked.
- **unused locales** — prunes `/usr/share/locale/*` except the prefixes in
  `WSL_CLEANER_KEEP_LOCALES` (default: `en`, `C` and the language in your `$LANG`).
  Reinstalled on package upgrades unless you add a `NoExtract` rule (see §6).
- **ext4 reserved blocks 5% → 1%** — `tune2fs -m 1 <root-device>`, offered only
  while the reserve is 2% or more. On a large
  WSL root disk the default 5% root reserve can be **tens of GB** of unusable
  space. Lowering it to 1% is an online, non-destructive metadata change that
  immediately increases *available* free space. This is a **one-time** action —
  do not loop it. **Do not use `-m 0`**: removing the reserve entirely raises
  fragmentation risk and can lock out root when the disk is full.
- **system CUDA** (`--include-cuda` only) — off by default because removing
  `/opt/cuda` breaks `nvcc` and anything depending on the system toolkit.

> `tune2fs -m 1` increases *usable free space* but does not itself reduce the
> `.vhdx` footprint — its value is giving you a big cushion before the disk
> grows again.

---

## 5. Host-side: shrinking the .vhdx

After the cleanup, do this from **Windows**. It stops every distro, so save your
work first.

```powershell
wsl --shutdown

# WSL 2.9.8 or later. No admin rights needed.
wsl --manage <DistroName> --compact
#   list names with:  wsl -l -v
#   get a newer WSL:  wsl --update
```

`--compact` stops the distro, trims its filesystem while nothing is mounted, and
then compacts the file. That matters: WSL mounts ext4 without `discard`, so blocks
freed inside are still marked as used in the `.vhdx`, and compacting alone gives
back little.

On an older WSL, run the script's `fstrim` step, then one of these in an admin
PowerShell:

```powershell
# A: with Hyper-V (Windows Pro)
Optimize-VHD -Path "C:\path\to\ext4.vhdx" -Mode Full

# B: without Hyper-V
diskpart
  select vdisk file="C:\path\to\ext4.vhdx"
  attach vdisk readonly
  compact vdisk
  detach vdisk
  exit
```

Find the VHDX path:

```powershell
Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss |
  Get-ItemProperty | Select DistributionName, BasePath
```

**Docker Desktop:** its `docker_data.vhdx` is not a distro disk, so `--compact` does
not reach it. Quit Docker Desktop and use `Optimize-VHD` or `diskpart` on that file.

**How often:** compacting moves blocks inside the file, so it writes to the SSD. Do
it after a large cleanup rather than on a schedule.

**Sparse mode is not a shortcut.** `sparseVhd=true` in `.wslconfig` only applies to
distros created after it was set. For existing ones `--set-sparse true` was switched
off for a while because of possible
[data corruption](https://github.com/microsoft/WSL/issues/13075) and is marked
experimental since. A sparse file can also get in the way of `Optimize-VHD`. This
guide recommended both earlier; it no longer does.

---

## 6. Prevention

- **Shared Cargo target dir** (offered by the script). Point every
  Rust build at one directory so dependencies aren't duplicated per project:
  ```toml
  # ~/.cargo/config.toml
  [build]
  target-dir = "/home/<you>/.cache/cargo-target"
  ```
  Consider [`sccache`](https://github.com/mozilla/sccache) too, to make the
  post-clean rebuild cheap.
- **Keep locales/docs pruned across upgrades** — add to `/etc/pacman.conf`
  (Arch):
  ```
  NoExtract = usr/share/locale/* !usr/share/locale/{en,ja,C}*
  NoExtract = usr/share/doc/*
  NoExtract = usr/share/man/*
  ```
- **Periodic cache prune** — schedule the *cache-only* steps (never destructive
  `rm`) weekly, e.g. a systemd user timer or cron running:
  ```
  uv cache prune; npm cache clean --force; go clean -cache; nix-collect-garbage; docker buildx prune -af
  ```
  Avoid `docker system prune -af` here: it removes stopped containers too.
- **Share folders between Orca worktrees** — `worktree.sharedDirectories` in a
  repository's `orca.yaml` keeps large folders from being copied into every
  worktree. Orca can also clean up finished ones: Settings → Workspace Cleanup.

---

## 7. Safety model & guarantees

- **Nothing is deleted without an answer** (except under `--yes`, and only in the
  "safe" categories).
- **Nothing in use is deleted.** Before removing a folder the script checks whether a
  running process has a file open in it or works in it.
- **`--dry-run` performs zero writes** — no deletions, no config edits.
- **Tool-internal directories are pruned** from the scan, so an installed
  tool's vendored `node_modules`/`venv` is never removed.
- **node_modules are removed only when a lockfile exists**, guaranteeing a
  reproducible reinstall.
- **Docker volumes are never removed**, and containers only when you pick them.
- **Worktrees with unsaved work cannot be picked**, and branches always stay.
- **Git history is never rewritten.** Only a plain `git gc` is offered.
- **Missing tools are skipped**, not errored — the script degrades gracefully.

---

## 8. Troubleshooting

- **"Guest freed space but the `.vhdx` didn't shrink."** You skipped the
  host-side step (§5). If it *still* won't shrink and you use Docker Desktop, you're likely
  looking at the wrong VHDX — compact `docker_data.vhdx` as well.
- **`Optimize-VHD` is unavailable.** You're on Windows Home / without Hyper-V.
  Use `wsl --manage <DistroName> --compact` or the `diskpart compact vdisk` path.
- **`sudo` is denied / not present.** The system-level categories are skipped.
- **`uv cache clean` ends with an error.** Another uv process held the cache for more
  than a minute. Close it and run the script again.
- **A project rebuild is slow after cleanup.** Expected — you removed its build
  cache. This is the trade-off; use the shared Cargo target dir + `sccache`
  (§6) to soften it.
- **Reserved-block change didn't lower `df used`.** Correct — `tune2fs -m 1`
  raises *available* free space, it doesn't reduce *used*. It's a headroom
  change, not a deletion.
