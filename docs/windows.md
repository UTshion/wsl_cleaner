# CDriveCleaner — the Windows side

**English** | [日本語](windows.ja.md)

[`windows/CDriveCleaner.ps1`](../windows/CDriveCleaner.ps1) frees space on Windows
drives, and does the second half of `wsl-cleaner.sh`: it compacts the virtual disks of
WSL and Docker Desktop. Its messages are in English or Japanese.

> It has been tested only in a simulated environment (PowerShell 7 on Wine, with fake
> `wsl`, `docker` and `git` commands), not on a real Windows machine. Start with
> `-DryRun`.

## Running it

Clean up inside WSL first, so that compacting once is enough.

### From WSL

`wsl-cleaner.sh` offers to open it at the end. You can also start it directly:

```bash
windows/run-from-wsl.sh --dry-run              # preview
windows/run-from-wsl.sh                        # choose everything in the window
windows/run-from-wsl.sh --level 3 --drives C,D
```

This copies the script to `%LOCALAPPDATA%\CDriveCleaner` and opens it in a separate
Windows window, after the usual administrator prompt (skip that with `--no-admin`). The
window has to be separate, because compacting stops WSL and the shell you started it from.
**Save your work in every WSL window before you agree to compacting.**

### From Windows

Copy the file to a Windows drive. It refuses to run from inside WSL (`\\wsl.localhost`),
where it would disappear halfway.

```powershell
# preview: deletes nothing
powershell -ExecutionPolicy Bypass -File .\CDriveCleaner.ps1 -DryRun -Level 3

# choose the mode, level and drives on screen
powershell -ExecutionPolicy Bypass -File .\CDriveCleaner.ps1
```

| Parameter | Effect |
|-----------|--------|
| `-DryRun` / `-Live` | Preview only / really run. Asked when neither is given. |
| `-Level 0..4` | Highest level to offer. |
| `-Drives C,D` | Drives to work on. |
| `-OrcaRoot <path>` | Where Orca keeps its worktrees, if not `%USERPROFILE%\orca\workspaces` or the folder in Orca's settings. |
| `-Ascii` | Draw bars with `#` and `-`. |
| `-Lang ja\|en\|auto` | Language of the messages. `auto` looks at the environment variable `WSL_CLEANER_LANG`, then at the display language of Windows, and uses English unless that is Japanese. |

## Levels

Everything is measured first and shown as a chart. Then each item asks.

| Level | What it offers |
|-------|----------------|
| 0 | Measures only. |
| 1 | Temporary files, old WSL `swap.vhdx` files, browser, pip and npm caches, update installers, leftovers of removed Orca worktrees. |
| 2 | Larger caches that come back: shaders, app caches (Teams, Slack, Cursor, Orca ...), uv, game web caches, Docker build cache, recycle bin, Windows Update, DISM. |
| 3 | Picked one by one or hard to undo: Orca worktrees, stopped containers, unused images, old Blender settings, DISM ResetBase, page file size, compacting. |
| 4 | Deletes data or models, or moves WSL and the page file to another drive. Asks for typed confirmation. |

## What it takes care of

- A temporary folder goes only if nothing inside it changed for 2 days (3 for Claude Code sessions).
- Junctions and symbolic links are not followed.
- Orca worktrees with uncommitted changes, with commits on no branch, in use, or changed
  in the last 24 hours cannot be picked. Branches stay. Files Git ignores, such as `.env`, are lost.
- Files that are in use are kept. The programs holding them are listed at the end, and
  you can close them and retry.
- An interrupted run can be resumed. State and logs are in `%LOCALAPPDATA%\CDriveCleaner`.
- WinSxS, `C:\Windows\Installer`, Package Cache and `pagefile.sys` are never deleted directly.

## Compacting

It runs last. With WSL 2.9.8 or later it uses `wsl --manage <distro> --compact`,
otherwise `fstrim` followed by `Optimize-VHD` or `diskpart` as administrator. Docker's
disk always needs administrator rights and Docker Desktop closed. A distro is skipped
when less than 2 GB would come back, because compacting writes to the SSD. Success is
judged by the size of the file, not by the exit code.

## If it does not open from WSL

`run-from-wsl.sh` finds `powershell.exe` on the mounted Windows drives by itself, also with
`appendWindowsPath=false` in `/etc/wsl.conf`. Its message says which of these it is:

- **not found, or no Windows drive mounted**: check `[automount]` in `/etc/wsl.conf`.
- **interop is off**: check `enabled` under `[interop]`, then run `wsl --shutdown` in Windows.
- **found, but did not start**: open a new WSL window and try again.

In every case the script can still be started from Windows, as described above.
