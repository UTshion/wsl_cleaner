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
if ! command -v powershell.exe >/dev/null 2>&1 || ! command -v wslpath >/dev/null 2>&1; then
  die "powershell.exe is not reachable from here. Is Windows interop turned off in /etc/wsl.conf?"
fi

# From a folder that Windows can see, so that powershell.exe does not complain about a UNC path.
cd /mnt/c 2>/dev/null || cd /

# shellcheck disable=SC2016  # PowerShell variables
base=$(timeout 30 powershell.exe -NoProfile -NonInteractive -Command \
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
if ! powershell.exe -NoProfile -NonInteractive -EncodedCommand "$(printf '%s' "$cmd" | iconv -t UTF-16LE | base64 -w0)" </dev/null >/dev/null 2>&1; then
  die "the window did not open. If you declined the administrator prompt, try again or use --no-admin." 3
fi
echo "CDriveCleaner is open in a Windows window. This shell is no longer needed."
echo "Compacting there stops WSL: save your work in every WSL window before you say yes to it."
