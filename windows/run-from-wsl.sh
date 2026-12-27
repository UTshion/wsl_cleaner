#!/usr/bin/env bash
#
# run-from-wsl.sh — start CDriveCleaner.ps1 on Windows from a WSL shell
#
# Compacting stops WSL, and with it this shell and everything on \\wsl.localhost.
# So the script is copied to %LOCALAPPDATA%\CDriveCleaner and opened in a window
# of its own, which does not depend on WSL. Nothing is cleaned from here: the new
# window shows what it found and asks before every step.
#
# Usage:
#   windows/run-from-wsl.sh                      # choose mode, level and drives in the window
#   windows/run-from-wsl.sh --dry-run            # preview only
#   windows/run-from-wsl.sh --level 3 --drives C,D
#   windows/run-from-wsl.sh --no-admin           # without the administrator prompt (UAC)
#
# License: MIT. See LICENSE.
set -uo pipefail

args=(); verb=1
die() { echo "$1" >&2; exit "${2:-1}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)  args+=(-DryRun) ;;
    --level)    [[ "${2:-}" =~ ^[0-4]$ ]] || { echo "--level takes 0 to 4" >&2; exit 2; }
                args+=(-Level "$2"); shift ;;
    --drives)   [[ "${2:-}" =~ ^[A-Za-z](,[A-Za-z])*$ ]] || { echo "--drives takes letters such as C,D" >&2; exit 2; }
                args+=(-Drives "$2"); shift ;;
    --no-admin) verb=0 ;;
    -h|--help)  awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/CDriveCleaner.ps1"
[ -f "$src" ] || die "not found: $src"
command -v wslpath >/dev/null 2>&1 || die "wslpath is missing. This script only works inside WSL."

# Windows programs are often not on PATH here ([interop] appendWindowsPath=false).
win_exe() { # win_exe <name> <path below the drive>: prints where it is, or fails
  command -v "$1" 2>/dev/null && return 0
  local m p
  # every mounted Windows drive: the mount root can be changed in /etc/wsl.conf
  while IFS= read -r m; do
    p="$(printf '%b' "$m")/$2"
    [ -f "$p" ] && { printf '%s\n' "$p"; return 0; }
  done < <(awk '($3 == "9p" || $3 == "drvfs" || $3 == "virtiofs") { print $2 }' "$MOUNTS")
  return 1
}
BINFMT="${WSL_CLEANER_BINFMT:-/proc/sys/fs/binfmt_misc}"
MOUNTS="${WSL_CLEANER_MOUNTS:-/proc/self/mounts}"   # another file only for tests
if ! ps=$(win_exe powershell.exe Windows/System32/WindowsPowerShell/v1.0/powershell.exe); then
  if awk '($3 == "9p" || $3 == "drvfs" || $3 == "virtiofs") && $0 ~ /[A-Za-z]:/ { f = 1 } END { exit !f }' "$MOUNTS"; then
    die "powershell.exe is not on PATH, and it is not in Windows/System32/WindowsPowerShell/v1.0 on any mounted Windows drive."
  fi
  die "powershell.exe is not on PATH, and no Windows drive is mounted here. Check [automount] in /etc/wsl.conf."
fi

# From a folder that Windows can see, so that powershell.exe does not complain about a UNC path.
cd "${ps%/*}" 2>/dev/null || cd /

# Found, but does it start? Without interop Linux refuses to run a Windows program.
if ! err=$(timeout 30 "$ps" -NoProfile -NonInteractive -Command 'exit 0' </dev/null 2>&1 >/dev/null); then
  err=$(printf '%s' "$err" | tr -d '\r\0' | head -n 1)
  if ! grep -qs '^enabled' "$BINFMT"/WSLInterop*; then
    die "powershell.exe is there, but Windows interop is off, so WSL cannot start it. Check [interop] in /etc/wsl.conf, then run 'wsl --shutdown' in Windows and open WSL again.${err:+ ($err)}"
  fi
  die "powershell.exe is there and interop is on, but it did not start.${err:+ ($err)} A new WSL window often helps."
fi

# shellcheck disable=SC2016  # PowerShell variables
base=$(timeout 30 "$ps" -NoProfile -NonInteractive -Command \
  '[Console]::OutputEncoding = [Text.Encoding]::UTF8; $env:LOCALAPPDATA' </dev/null 2>/dev/null | tr -d '\r' | tail -n 1)
[[ "$base" =~ ^[A-Za-z]:\\ ]] || die "could not ask Windows for %LOCALAPPDATA%"
dir="$(wslpath -u "$base")/CDriveCleaner" || die "could not translate the path of %LOCALAPPDATA%"
if ! { mkdir -p "$dir" && cp -- "$src" "$dir/CDriveCleaner.ps1" && cmp -s -- "$src" "$dir/CDriveCleaner.ps1"; }; then
  die "could not copy the script to %LOCALAPPDATA%\\CDriveCleaner"
fi

# The arguments were checked above, so none of them can break out of the string.
# PowerShell 7 if it is there, otherwise the 5.1 that comes with Windows. The
# execution policy is lifted for this one process only.
# shellcheck disable=SC2016
cmd='$ErrorActionPreference = "Stop"
$exe = (Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $exe) { $exe = "powershell.exe" }
$file = "$env:LOCALAPPDATA\CDriveCleaner\CDriveCleaner.ps1"
$start = @{ FilePath = $exe; WorkingDirectory = $env:SystemRoot
            ArgumentList = "-NoProfile -ExecutionPolicy Bypass -NoExit -File `"$file`" '"${args[*]-}"'" }
'
# shellcheck disable=SC2016
[ "$verb" -eq 1 ] && cmd+='$start.Verb = "RunAs"
'
cmd+='try { Start-Process @start } catch { exit 3 }'
# As one encoded argument, so that no layer in between changes the quotes.
if ! "$ps" -NoProfile -NonInteractive -EncodedCommand "$(printf '%s' "$cmd" | iconv -t UTF-16LE | base64 -w0)" </dev/null >/dev/null 2>&1; then
  die "the window did not open. If you declined the administrator prompt, try again or use --no-admin." 3
fi
echo "CDriveCleaner is open in a Windows window. This shell is no longer needed."
echo "Compacting there stops WSL: save your work in every WSL window before you say yes to it."
