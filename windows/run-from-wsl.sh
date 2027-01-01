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
#   windows/run-from-wsl.sh --lang ja            # show it in Japanese (ja, en or auto)
#
# Language: --lang, else WSL_CLEANER_LANG, else the locale here. The new window
# follows the first two, else the display language of Windows.
#
# License: MIT. See LICENSE.
set -uo pipefail

args=(); verb=1

# Language, chosen as in wsl-cleaner.sh. Messages are written in pairs, English first.
lang_of() { # <value> — ja or en. Fails when the value leaves the choice open.
  case "$1" in
    ''|[Aa][Uu][Tt][Oo]) return 1 ;;
    [Jj][Aa]|[Jj][Aa][-_.@]*|[Jj]apanese*) echo ja ;;
    *) echo en ;;
  esac
}
system_lang() {
  local v="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" l="${LANGUAGE:-}"
  [ -n "$v" ] || v=$(sed -n 's/^LANG=//p' /etc/locale.conf /etc/default/locale 2>/dev/null | tr -d \"\' | head -n 1)
  case "$v" in
    ''|C|C.*|POSIX) echo en ;;
    *) lang_of "${l%%:*}" || lang_of "$v" || echo en ;;
  esac
}
lang_opt=auto; v=
for a in "$@"; do
  if [ "$v" = --lang ]; then lang_opt="$a"; v=; continue; fi
  case "$a" in --lang) v=--lang ;; --lang=*) lang_opt="${a#*=}" ;; esac
done
chosen=$(lang_of "$lang_opt" || lang_of "${WSL_CLEANER_LANG:-}")
UI_LANG="${chosen:-$(system_lang)}"
[ -z "$chosen" ] || args+=(-Lang "$chosen")
L() { if [ "$UI_LANG" = ja ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
die() { L "$1" "$2" >&2; echo >&2; exit "${3:-1}"; }   # die <English> <Japanese> [status]

usage() {
  if [ "$UI_LANG" != ja ]; then awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; return; fi
  cat <<'USAGE'

run-from-wsl.sh — Windows の CDriveCleaner.ps1 を WSL のシェルから起動する

圧縮を始めると WSL が止まり、このシェルも \\wsl.localhost の中身も使えなくなります。
そこで、スクリプトを %LOCALAPPDATA%\CDriveCleaner にコピーし、WSL に依存しない別の
ウィンドウで開きます。ここからは何も掃除しません。開いたウィンドウが、見つけたものを
表示し、手順ごとに確認します。

使い方:
  windows/run-from-wsl.sh                      # モード、レベル、ドライブを画面で選ぶ
  windows/run-from-wsl.sh --dry-run            # 内容を見るだけ
  windows/run-from-wsl.sh --level 3 --drives C,D
  windows/run-from-wsl.sh --no-admin           # 管理者権限の確認 (UAC) を出さない
  windows/run-from-wsl.sh --lang en            # 英語で表示する（ja、en、auto）

表示する言語: --lang、環境変数 WSL_CLEANER_LANG、ここのロケールの順に決めます。開いた
ウィンドウは、前の 2 つがなければ Windows の表示言語に合わせます。

ライセンス: MIT（LICENSE を参照）
USAGE
}
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)  args+=(-DryRun) ;;
    --level)    [[ "${2:-}" =~ ^[0-4]$ ]] || die "--level takes 0 to 4" "--level には 0 から 4 を指定してください" 2
                args+=(-Level "$2"); shift ;;
    --drives)   [[ "${2:-}" =~ ^[A-Za-z](,[A-Za-z])*$ ]] || die "--drives takes letters such as C,D" "--drives には C,D のようにドライブ文字を指定してください" 2
                args+=(-Drives "$2"); shift ;;
    --no-admin) verb=0 ;;
    --lang|--lang=*)
                [ "$1" != --lang ] || shift
                case "${1:-}" in ja|en|auto|--lang=ja|--lang=en|--lang=auto) ;; *)
                  die "--lang must be ja, en or auto" "--lang には ja、en、auto のどれかを指定してください" 2 ;; esac ;;
    -h|--help)  usage; exit 0 ;;
    *) die "Unknown argument: $1" "不明な引数です: $1" 2 ;;
  esac
  shift
done

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/CDriveCleaner.ps1"
[ -f "$src" ] || die "not found: $src" "見つかりません: $src"
command -v wslpath >/dev/null 2>&1 || die "wslpath is missing. This script only works inside WSL." "wslpath がありません。このスクリプトは WSL の中でだけ動きます。"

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
    die "powershell.exe is not on PATH, and it is not in Windows/System32/WindowsPowerShell/v1.0 on any mounted Windows drive." \
      "powershell.exe が PATH になく、マウントされたどの Windows ドライブの Windows/System32/WindowsPowerShell/v1.0 にもありません。"
  fi
  die "powershell.exe is not on PATH, and no Windows drive is mounted here. Check [automount] in /etc/wsl.conf." \
    "powershell.exe が PATH になく、Windows のドライブもマウントされていません。/etc/wsl.conf の [automount] を確認してください。"
fi

# From a folder that Windows can see, so that powershell.exe does not complain about a UNC path.
cd "${ps%/*}" 2>/dev/null || cd /

# Found, but does it start? Without interop Linux refuses to run a Windows program.
if ! err=$(timeout 30 "$ps" -NoProfile -NonInteractive -Command 'exit 0' </dev/null 2>&1 >/dev/null); then
  err=$(printf '%s' "$err" | tr -d '\r\0' | head -n 1)
  if ! grep -qs '^enabled' "$BINFMT"/WSLInterop*; then
    die "powershell.exe is there, but Windows interop is off, so WSL cannot start it. Check [interop] in /etc/wsl.conf, then run 'wsl --shutdown' in Windows and open WSL again.${err:+ ($err)}" \
      "powershell.exe はありますが、Windows との相互運用 (interop) が無効なため、WSL から起動できません。/etc/wsl.conf の [interop] を確認し、Windows で 'wsl --shutdown' を実行してから WSL を開き直してください。${err:+ ($err)}"
  fi
  die "powershell.exe is there and interop is on, but it did not start.${err:+ ($err)} A new WSL window often helps." \
    "powershell.exe はあり、interop も有効ですが、起動しませんでした。${err:+ ($err)} WSL のウィンドウを開き直すと直ることがあります。"
fi

# shellcheck disable=SC2016  # PowerShell variables
base=$(timeout 30 "$ps" -NoProfile -NonInteractive -Command \
  '[Console]::OutputEncoding = [Text.Encoding]::UTF8; $env:LOCALAPPDATA' </dev/null 2>/dev/null | tr -d '\r' | tail -n 1)
[[ "$base" =~ ^[A-Za-z]:\\ ]] || die "could not ask Windows for %LOCALAPPDATA%" "%LOCALAPPDATA% の場所を Windows に確認できませんでした"
dir="$(wslpath -u "$base")/CDriveCleaner" || die "could not translate the path of %LOCALAPPDATA%" "%LOCALAPPDATA% のパスを WSL 側のパスに変換できませんでした"
if ! { mkdir -p "$dir" && cp -- "$src" "$dir/CDriveCleaner.ps1" && cmp -s -- "$src" "$dir/CDriveCleaner.ps1"; }; then
  die "could not copy the script to %LOCALAPPDATA%\\CDriveCleaner" "スクリプトを %LOCALAPPDATA%\\CDriveCleaner にコピーできませんでした"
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
  die "the window did not open. If you declined the administrator prompt, try again or use --no-admin." \
    "ウィンドウが開きませんでした。管理者権限の確認を断った場合は、もう一度試すか、--no-admin を付けてください。" 3
fi
L "CDriveCleaner is open in a Windows window. This shell is no longer needed." "CDriveCleaner を Windows のウィンドウで開きました。このシェルはもう使いません。"; echo
L "Compacting there stops WSL: save your work in every WSL window before you say yes to it." "圧縮すると WSL が止まります。同意する前に、すべての WSL のウィンドウで作業を保存してください。"; echo
