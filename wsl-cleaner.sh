#!/usr/bin/env bash
#
# wsl-cleaner.sh — Reclaim disk space on a WSL2 Linux distro (measure first, then confirm)
#
# Measures everything that can be freed, shows it as a chart, cleans category by
# category, then trims freed blocks so the Windows .vhdx can be compacted.
#
# Design goals:
#   - Safe by default: every category asks y/N before touching anything, and
#     what may still be needed is picked item by item.
#   - Nothing in use is deleted: folders that a running process has open are
#     skipped, and recently used build output is never removed by --yes.
#   - Portable: no hardcoded project paths; discovers work under $HOME (and any
#     extra roots you pass via WSL_CLEANER_ROOTS). Runs on any WSL2 distro.
#   - Idempotent: re-running is safe; missing targets are skipped.
#   - Transparent: --dry-run shows exactly what would run, deletes nothing.
#
# Usage:
#   ./wsl-cleaner.sh                 # measure, then confirm category by category
#   ./wsl-cleaner.sh --dry-run       # preview only (no deletion)
#   ./wsl-cleaner.sh --yes           # auto-run "safe" tiers; still prompts for the rest
#   ./wsl-cleaner.sh --include-cuda  # also offer to remove a system CUDA toolkit
#   ./wsl-cleaner.sh --lang ja       # show it in Japanese (ja, en or auto)
#   ./wsl-cleaner.sh --help
#
# Language: --lang, else WSL_CLEANER_LANG, else the locale (LC_ALL, LC_MESSAGES,
# LANG, /etc/locale.conf). Japanese and English; anything else is English.
#
# Environment overrides:
#   WSL_CLEANER_ROOTS="/path/a:/path/b"   # dirs to scan for projects (default: $HOME)
#   WSL_CLEANER_STALE_DAYS=14             # untouched for this long = "stale" (default: 14)
#   WSL_CLEANER_NIX_KEEP_DAYS=14          # offer to drop older Nix generations (default: 14)
#   WSL_CLEANER_KEEP_LOCALES="en ja C"    # locale prefixes to keep
#                                         # (default: en, C and your own $LANG)
#   WSL_CLEANER_EXCLUDE="a b"             # folder names to never descend into
#   WSL_CLEANER_ORCA_ROOT=/path           # Orca workspaces (default: ~/orca/workspaces)
#   WSL_CLEANER_GOAL_GB=20                # the closing bar is full at this much freed
#
# NOTE: This only increases FREE space inside the guest. To actually shrink the
#       Windows .vhdx you must run the host-side steps printed at the end.
#
# License: MIT. See LICENSE. Parts ported from cli-kit: see THIRD_PARTY_NOTICES.md.
#
set -uo pipefail

# ---------- options ----------
DRY_RUN=0
ASSUME_YES=0
INCLUDE_CUDA=0

# ---------- language ----------
# Messages are written in pairs, English first: say "Hello" "こんにちは".
# Only what people read is translated: answers (y, a, 1 3-5 ...), options and
# exit codes are the same in both languages.

# lang_of <value> — ja or en. Fails when the value leaves the choice open.
lang_of() {
  case "$1" in
    ''|[Aa][Uu][Tt][Oo]) return 1 ;;
    [Jj][Aa]|[Jj][Aa][-_.@]*|[Jj]apanese*) echo ja ;;
    *) echo en ;;
  esac
}
system_lang() {
  local v="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" l="${LANGUAGE:-}"
  # No locale at all, e.g. in a cron job: the one that the distro is set to.
  [ -n "$v" ] || v=$(sed -n 's/^LANG=//p' /etc/locale.conf /etc/default/locale 2>/dev/null | tr -d \"\' | head -n 1)
  case "$v" in
    ''|C|C.*|POSIX) echo en ;;
    *) lang_of "${l%%:*}" || lang_of "$v" || echo en ;;
  esac
}
# Looked up before the other options, so that their errors are translated too.
LANG_OPT=auto; v=
for arg in "$@"; do
  if [ "$v" = --lang ]; then LANG_OPT="$arg"; v=; continue; fi
  case "$arg" in --lang) v=--lang ;; --lang=*) LANG_OPT="${arg#*=}" ;; esac
done
# Set only when somebody chose it, for the Windows script opened at the end.
CHOSEN_LANG=$(lang_of "$LANG_OPT" || lang_of "${WSL_CLEANER_LANG:-}")
UI_LANG="${CHOSEN_LANG:-$(system_lang)}"

# pick_text <English> [Japanese] — puts the one to show into TEXT.
pick_text() { TEXT="$1"; if [ "$UI_LANG" = ja ] && [ $# -gt 1 ]; then TEXT="$2"; fi; }
L() { pick_text "$@"; printf '%s' "$TEXT"; }
die() { pick_text "$@"; printf '%s\n' "$TEXT" >&2; exit 2; }

usage() {
  if [ "$UI_LANG" != ja ]; then
    # the comment block at the top, up to the first line that is not a comment
    awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
    return
  fi
  cat <<'USAGE'

wsl-cleaner.sh — WSL2 の Linux の中のディスク容量を空ける（先に測り、確認してから削除）

空けられるものをすべて測ってグラフで見せ、項目ごとに掃除します。最後に空いた
ブロックを解放し、Windows の .vhdx を圧縮できる状態にします。

特徴:
  - 項目ごとに y/N を確認するまで、何も変更しません。まだ必要かもしれないものは
    1 件ずつ選べます。
  - 使用中のものは削除しません。実行中のプロセスが開いているフォルダは飛ばし、
    最近使ったビルド成果物は --yes でも削除しません。
  - プロジェクトの場所は決め打ちせず、${HOME}（と WSL_CLEANER_ROOTS で足した場所）の
    下から探します。WSL2 のどのディストリビューションでも動きます。
  - 何度実行しても問題ありません。見つからない対象は飛ばします。
  - --dry-run は、実行する内容を見せるだけで何も削除しません。

使い方:
  ./wsl-cleaner.sh                 # 測ってから、項目ごとに確認する
  ./wsl-cleaner.sh --dry-run       # 内容を見るだけ（削除しない）
  ./wsl-cleaner.sh --yes           # 「安全」の項目は自動で実行し、ほかは確認する
  ./wsl-cleaner.sh --include-cuda  # システムの CUDA ツールキットの削除も選べるようにする
  ./wsl-cleaner.sh --lang en       # 英語で表示する（ja、en、auto）
  ./wsl-cleaner.sh --help

環境変数:
  WSL_CLEANER_ROOTS="/path/a:/path/b"   # プロジェクトを探す場所（既定: ${HOME}）
  WSL_CLEANER_STALE_DAYS=14             # この日数さわっていなければ「古い」とみなす
  WSL_CLEANER_NIX_KEEP_DAYS=14          # これより古い Nix の世代の削除を選べるようにする
  WSL_CLEANER_KEEP_LOCALES="en ja C"    # 残すロケールの先頭部分
                                        # （既定: en、C と、自分の ${LANG}）
  WSL_CLEANER_EXCLUDE="a b"             # 中を探さないフォルダの名前
  WSL_CLEANER_ORCA_ROOT=/path           # Orca の作業場所（既定: ~/orca/workspaces）
  WSL_CLEANER_GOAL_GB=20                # 最後のバーが満タンになる量
  WSL_CLEANER_LANG=ja                   # 表示する言語（ja、en、auto）

表示する言語: --lang、環境変数 WSL_CLEANER_LANG、ロケール（LC_ALL、LC_MESSAGES、
LANG、/etc/locale.conf）の順に決めます。日本語と英語に対応し、それ以外は英語です。

注意: これで増えるのは WSL の中の空き容量だけです。Windows の .vhdx を実際に縮めるには、
      最後に表示する Windows 側の手順を実行してください。

ライセンス: MIT（LICENSE を参照）。一部は cli-kit から移植（THIRD_PARTY_NOTICES.md を参照）。
USAGE
}

v=
for arg in "$@"; do
  if [ "$v" = --lang ]; then arg="--lang=$arg"; v=; fi
  case "$arg" in
    --lang) v=--lang ;;
    --lang=ja|--lang=en|--lang=auto) ;;
    --lang=*) v=--lang; break ;;
    --dry-run) DRY_RUN=1 ;;
    --yes|-y)  ASSUME_YES=1 ;;
    --include-cuda) INCLUDE_CUDA=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $arg" "不明な引数です: $arg" ;;
  esac
done
[ -z "$v" ] || die "--lang must be ja, en or auto" "--lang には ja、en、auto のどれかを指定してください"

# ---------- config (overridable via env) ----------
# Roots to scan for regenerable project artifacts. Colon-separated. Default: $HOME.
IFS=':' read -r -a SCAN_ROOTS <<< "${WSL_CLEANER_ROOTS:-$HOME}"
# Locale prefixes to keep when pruning /usr/share/locale. The language you use
# is always part of the default.
_lang="${LC_ALL:-${LANG:-}}"; _lang="${_lang%%[_.@]*}"
case "$_lang" in en|C|POSIX) _lang= ;; esac
read -r -a KEEP_LOCALES <<< "${WSL_CLEANER_KEEP_LOCALES:-en C $_lang}"
# Max depth when searching for project artifact dirs.
FIND_DEPTH=8
STALE_DAYS="${WSL_CLEANER_STALE_DAYS:-14}"
NIX_KEEP_DAYS="${WSL_CLEANER_NIX_KEEP_DAYS:-14}"
# Reclaim goal in GiB — the progress bar hits 100% at this much freed.
# "A good result fills the bar." Override with WSL_CLEANER_GOAL_GB.
GOAL_GB="${WSL_CLEANER_GOAL_GB:-20}"
for v in "$STALE_DAYS" "$NIX_KEEP_DAYS" "$GOAL_GB"; do
  case "$v" in ''|*[!0-9]*) die "Not a whole number: '$v' (check the WSL_CLEANER_* variables)" "整数ではありません: '$v'（WSL_CLEANER_* の環境変数を確認してください）" ;; esac
done
# Directory basenames to never descend into (tool internals, caches, VCS, mounts).
# These hold vendored node_modules / venvs that belong to installed tools, not
# your projects — deleting them breaks the tool. Hidden folders directly under
# $HOME are skipped as well. Override with WSL_CLEANER_EXCLUDE.
IFS=' ' read -r -a PRUNE_NAMES <<< "${WSL_CLEANER_EXCLUDE:-\
.cache .bun .cargo .rustup .npm .pnpm-store .local .config .vscode-server \
.cursor-server .cursor .vscode .nvm .rye .tenv .m2 .gradle .ollama \
.git-credential-cache Trash snap .steam .wine}"

# ---------- display helpers ----------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  c_reset=$'\e[0m'; c_bold=$'\e[1m'; c_grn=$'\e[32m'; c_ylw=$'\e[33m'
  c_cyn=$'\e[36m'; c_dim=$'\e[2m'; c_red=$'\e[31m'
else
  c_reset=; c_bold=; c_grn=; c_ylw=; c_cyn=; c_dim=; c_red=
fi
# Each takes the text in English and, when it differs, in Japanese.
say()  { pick_text "$@"; printf '%s\n' "$TEXT"; }
# A paragraph, broken between words on a terminal.
para() { pick_text "$@"; _para "$TEXT" ""; }
note() { pick_text "$@"; _para "$TEXT" "$c_dim"; }
_para() { # <text> <color>
  local l w=400
  [ "$LIVE" -eq 1 ] && w=$(( $(term_cols) - 3 ))
  while IFS= read -r l; do printf '  %s%s%s\n' "$2" "$l" "$c_reset"; done < <(wrap "$1" "$w")
}
hdr()  { pick_text "$@"; printf '\n%s== %s ==%s\n' "$c_bold$c_cyn" "$TEXT" "$c_reset"; }
ok()   { pick_text "$@"; printf '  %s[ok]%s %s\n'   "$c_grn" "$c_reset" "$TEXT"; }
skip() { pick_text "$@"; printf '  %s[--]%s %s\n'   "$c_dim" "$c_reset" "$TEXT"; }
warn() { pick_text "$@"; printf '  %s[!]%s %s\n'    "$c_ylw" "$c_reset" "$TEXT"; }

# Columns that <text> takes on the terminal: Japanese characters are 3 bytes in
# UTF-8 and two columns wide. Counted in bytes, so the locale does not matter.
text_width() { local LC_ALL=C a; a="${1//[! -~]/}"; printf '%s' $(( ${#a} + (${#1} - ${#a}) * 2 / 3 )); }
# pad <text> <columns> — text filled up with spaces on the right.
pad() { local n=$(( $2 - $(text_width "$1") )); [ "$n" -gt 0 ] || n=0; printf '%s%*s' "$1" "$n" ''; }
# wrap <text> <columns> — lines no wider than that. fold counts bytes and would
# cut Japanese characters in half, so Japanese is broken here: anywhere except
# inside a word of Latin letters or before closing punctuation.
wrap() {
  local t="$1" line="" n=0 tok k one=あ
  if [ "$UI_LANG" != ja ]; then printf '%s\n' "$t" | fold -s -w "$2"; return; fi
  [ "${#one}" -eq 1 ] || { printf '%s\n' "$t"; return; }   # not a UTF-8 locale
  while [ -n "$t" ]; do
    tok="${t%%[! -~]*}"; tok="${tok%% *}"
    if [ -n "$tok" ]; then k=${#tok}; else tok="${t:0:1}"; k=2; [ "$tok" = " " ] && k=1; fi
    t="${t#"$tok"}"
    if [ $(( n + k )) -gt "$2" ] && [ -n "$line" ]; then
      case "$tok" in 、|。|）|」) ;; *) printf '%s\n' "$line"; line=""; n=0; [ "$tok" = " " ] && continue ;; esac
    fi
    line+="$tok"; n=$(( n + k ))
  done
  printf '%s\n' "$line"
}

have() { command -v "$1" >/dev/null 2>&1; }
has_tty() { { : </dev/tty; } 2>/dev/null; }
disk_line() { df -h / | awk -v f="$(L 'used %s / free %s (%s)' '使用 %s / 空き %s（使用率 %s）')" 'NR==2{printf f "\n",$3,$4,$5}'; }
# Used space on / in KiB (portable via POSIX df -k).
disk_used_kb() { df -k / | awk 'NR==2{print $3}'; }

# Human-readable size from KiB.
hkb() {
  awk -v k="${1:-0}" 'BEGIN{
    if (k>=1048576)   printf "%.1f GiB", k/1048576;
    else if (k>=1024) printf "%.0f MiB", k/1024;
    else              printf "%d KiB", k;
  }'
}
clock() { printf '%d:%02d' $(( $1 / 60 )) $(( $1 % 60 )); }
# $HOME -> ~
tilde() { case "$1" in "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;; *) printf '%s' "$1" ;; esac; }

# du in KiB for all paths together, 0 if missing.
du_kb() {
  local p list=()
  for p in "$@"; do [ -n "$p" ] && [ -e "$p" ] && list+=("$p"); done
  [ "${#list[@]}" -gt 0 ] || { echo 0; return; }
  du -skc -- "${list[@]}" 2>/dev/null | awk 'END{print $1+0}'
}

# Scan results and lists live here. Scans run in the background, so what they
# find is passed on in files.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/wsl-cleaner.XXXXXX") || exit 1

# ---------- progress display ----------
# Bar and spinner frames follow "smooth", "searching" and "compacting", the
# rows of the measuring table follow "parallel", and the closing list follows
# "steps", all from cli-kit (https://github.com/benjilx/cli-kit, MIT,
# (c) 2026 Ben Gordon). See THIRD_PARTY_NOTICES.md.
BAR_PART=("" "▏" "▎" "▍" "▌" "▋" "▊" "▉")
# shellcheck disable=SC2034  # used by name in spin
SPIN_searching=("●···" "·●··" "··●·" "···●" "···●" "··●·" "·●··" "●···")
# shellcheck disable=SC2034
SPIN_compacting=("░░░░" "░░░░" "▒░░ " "▒░░ " "▒▒  " "▒▒  " "▓░  " "▓░  " "█   " "█   " "█   ")
ROW_SPIN=("◌" "○" "◎" "◉" "●" "◉" "◎" "○")

# The progress line is drawn on fd 3, so it stays visible inside $(...) and
# when a command's own stderr is redirected. Never in pipes, logs or CI.
exec 3>&2
LIVE=0
[ -t 1 ] && [ -t 2 ] && [ -z "${CI:-}" ] && [ "${TERM:-dumb}" != dumb ] && LIVE=1
STEP=0; STEPS=0            # item <STEP> of <STEPS>; the line gets a bar when STEPS > 1
GOAL_KB=0; GOAL_FROM=0     # when set, the bar shows KiB freed since GOAL_FROM instead

term_cols() { local c; c=$(stty size <&3 2>/dev/null | cut -d' ' -f2); [ "${c:-0}" -gt 0 ] || c=80; echo "$c"; }
term_rows() { local r; r=$(stty size <&3 2>/dev/null | cut -d' ' -f1); [ "${r:-0}" -gt 0 ] || r=24; echo "$r"; }

# Progress on the tab and the taskbar button of Windows Terminal, so that a long
# run can be followed from another window. taskbar <percent>, or nothing to clear.
taskbar() {
  [ "$LIVE" -eq 1 ] && [ -n "${WT_SESSION:-}" ] || return 0
  if [ $# -eq 0 ]; then printf '\e]9;4;0;0\a' >&3; else printf '\e]9;4;1;%d\a' "$1" >&3; fi
}

# bar <value> <max> <width> — proportional bar with 1/8-character steps.
bar() {
  local val="$1" max="$2" width="$3" n i=0 out="" rest=""
  [ "$width" -gt 0 ] || return 0
  [ "$max" -gt 0 ] || max=1
  [ "$val" -gt 0 ] || val=0
  n=$(( val * width * 8 / max )); [ "$n" -gt $(( width * 8 )) ] && n=$(( width * 8 ))
  [ "$val" -gt 0 ] && [ "$n" -eq 0 ] && n=1
  while [ "$i" -lt $(( n / 8 )) ]; do out+="█"; i=$(( i + 1 )); done
  if [ $(( n % 8 )) -gt 0 ]; then out+="${BAR_PART[$(( n % 8 ))]}"; i=$(( i + 1 )); fi
  while [ "$i" -lt "$width" ]; do rest+="·"; i=$(( i + 1 )); done
  printf '%s%s%s%s' "$out" "$c_dim" "$rest" "$c_reset"
}

# fit <text> <columns> — cut the front so that the end of a path stays readable.
# Full-width characters (3 bytes in UTF-8) count as two columns.
_bytes() { local LC_ALL=C; printf '%s' "${#1}"; }
fit() {
  local t="$1" room="$2"
  [ "$room" -ge 6 ] || return 0
  [ $(( ${#t} + ($(_bytes "$t") - ${#t}) / 2 )) -le "$room" ] && { printf '%s' "$t"; return; }
  [ "${#t}" -gt "$room" ] && t="${t: -$room}"
  while [ $(( ${#t} + ($(_bytes "$t") - ${#t}) / 2 )) -ge "$room" ]; do t="${t:1}"; done
  printf '…%s' "$t"
}

# item <text before> <label> <columns> — one line of a list. "name  (remark)"
# puts the remark on a line of its own when both do not fit, so neither is lost.
item() {
  local name="${2%%  (*}" extra=""
  [ "$name" != "$2" ] && extra="(${2#*  (}"
  if [ "$(text_width "$2")" -le "$3" ]; then printf '%s%s%s%s%s\n' "$1" "$name" "$c_dim" "${extra:+  $extra}" "$c_reset"; return; fi
  printf '%s%s\n' "$1" "$(fit "$name" "$3")"
  [ -z "$extra" ] || wrap "$extra" $(( $3 + 18 )) | sed "s/^/         $c_dim/; s/\$/$c_reset/"
}

# spin <searching|compacting> <label> <detail> <command...>
# Runs the command (in a subshell) with a progress line once it takes longer
# than 0.3 s. Returns the command's status.
spin() {
  local kind="$1" label="$2" detail="$3"; shift 3
  if [ "$LIVE" -eq 0 ]; then ( "$@" ); return; fi
  local -n frames="SPIN_$kind"
  local pid rc i=0 cols w=0 count="" d t0=$SECONDS freed=0 lw of
  # A background job ignores Ctrl+C by default; the command must still get it.
  { trap - INT; "$@"; } 3>&- &
  pid=$!
  while [ "$i" -lt 15 ] && kill -0 "$pid" 2>/dev/null; do i=$(( i + 1 )); sleep 0.02; done
  if kill -0 "$pid" 2>/dev/null; then
    cols=$(term_cols)
    lw=$(text_width "$label"); of=$(L of /)
    w=$(( cols - lw - 40 )); [ "$w" -gt 26 ] && w=26; [ "$w" -lt 8 ] && w=0
    i=0
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$GOAL_KB" -gt 0 ]; then
        # real progress: how much the disk has gained so far
        if [ $(( i % 5 )) -eq 0 ]; then
          freed=$(( GOAL_FROM - $(disk_used_kb) )); [ "$freed" -lt 0 ] && freed=0
          [ "$freed" -gt "$GOAL_KB" ] && freed=$GOAL_KB
          count="$(hkb "$freed") $of $(hkb "$GOAL_KB")"
          [ "$w" -gt 0 ] && count="$c_cyn$(bar "$freed" "$GOAL_KB" "$w")$c_reset  $count"
          d=$(( w + 24 ))
        fi
      elif [ "$STEPS" -gt 1 ]; then
        count="$STEP/$STEPS"
        [ "$w" -gt 0 ] && count="$c_cyn$(bar $(( STEP - 1 )) "$STEPS" "$w")$c_reset  $count"
        d=$(( w + 3 + 2 * ${#STEPS} ))
      else
        count=$(clock $(( SECONDS - t0 ))); d=${#count}
      fi
      printf '\r\e[2K%s%s%s  %s  %s  %s%s%s' "$c_cyn" "${frames[$(( i % ${#frames[@]} ))]}" "$c_reset" \
        "$label" "$count" "$c_dim" "$(fit "$detail" $(( cols - lw - d - 11 )))" "$c_reset" >&3
      i=$(( i + 1 )); sleep 0.1
    done
    printf '\r\e[2K' >&3
  fi
  wait "$pid"; rc=$?
  return "$rc"
}

# Whatever happens: stop what was started, clear the line, show the cursor.
_cleanup() {
  local j; j=$(jobs -p)
  # shellcheck disable=SC2086
  [ -n "$j" ] && kill $j 2>/dev/null
  [ "$LIVE" -eq 1 ] && printf '\r\e[2K\e[?25h' >&3
  taskbar
  rm -rf -- "$WORK"
}
_stop() { printf '\n'; warn "interrupted." "中断しました。"; exit "$1"; }
trap _cleanup EXIT
trap '_stop 130' INT
trap '_stop 143' TERM

# Render the reclaim bar. draw_bar <percent 0-100> [label]
# The bar reaches 100% at the reclaim goal (see GOAL_GB), so a good cleanup fills it.
draw_bar() {
  local pct="$1" label="${2:-}"
  [ "$pct" -lt 0 ] && pct=0
  [ "$pct" -gt 100 ] && pct=100
  # color: red <34, yellow <67, green otherwise
  local col="$c_grn"
  [ "$pct" -lt 67 ] && col="$c_ylw"
  [ "$pct" -lt 34 ] && col="$c_red"
  printf '  %s%s%s %3d%%  %s\n' "$col" "$(bar "$pct" 100 32)" "$c_reset" "$pct" "$label"
}

# ---------- asking ----------
RAN=0   # set to 1 when the current category did something

# confirm "title" <safe|ask> "質問" — with --yes, "safe" runs by itself; "ask" always
# asks. The English title becomes a question here, the Japanese one already is.
confirm() {
  local title kind="$2" ans
  title=$(L "$1" "$3")
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '  %s[dry-run]%s %s -> %s\n' "$c_ylw" "$c_reset" "$title" "$(L "preview only" "表示だけで、実行しません")"
    return 0
  fi
  if [ "$ASSUME_YES" -eq 1 ] && [ "$kind" = safe ]; then
    printf '  %s[--yes]%s %s -> %s\n' "$c_grn" "$c_reset" "$title" "$(L auto 自動で実行)"
    RAN=1; return 0
  fi
  if ! has_tty; then skip "needs an answer, but there is no terminal: $title" "確認が必要ですが、端末がありません: $title"; return 1; fi
  printf '  %s?%s %s [y/N] ' "$c_ylw" "$c_reset" "$(L "$title?" "$title")"
  read -r ans </dev/tty || return 1
  [[ "$ans" =~ ^[Yy]$ ]] || { skip "skipped" "飛ばしました"; return 1; }
  RAN=1
}

# pick "question" <file> "質問" — the file has one line per item: <KiB>\t<label>\t<id>.
# Shows them largest first and asks which to remove. PICKED gets the ids.
PICKED=(); PICKED_KB=0
pick() {
  local q n=0 max=0 kb label id ans tok a b i lw=200 show=25 rows=() ids=() kbs=()
  q=$(L "$1" "$3")
  PICKED=(); PICKED_KB=0
  while IFS=$'\t' read -r kb label id; do
    [ -n "$id" ] || continue
    rows+=("$label"); ids+=("$id"); kbs+=("$kb"); n=$(( n + 1 ))
    [ "$kb" -gt "$max" ] && max=$kb
  done < <(sort -t$'\t' -k1,1nr "$2")
  [ "$n" -gt 0 ] || { skip "nothing found" "見つかりませんでした"; return 1; }
  [ "$LIVE" -eq 1 ] && lw=$(( $(term_cols) - 30 ))
  i=0
  while [ "$i" -lt "$n" ] && [ "$i" -lt "$show" ]; do
    item "$(printf '  %3d  %s%s%s %9s' $(( i + 1 )) "$c_cyn" "$(bar "${kbs[$i]}" "$max" 10)" "$c_reset" "$(hkb "${kbs[$i]}")")  " \
      "${rows[$i]}" "$lw"
    i=$(( i + 1 ))
  done
  [ "$n" -gt "$show" ] && note "... and $(( n - show )) smaller ones" "... ほかに、もっと小さいものが $(( n - show )) 件"
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would ask which of these to remove" "[dry-run] 実際には、この中のどれを削除するかを聞きます"; return 1; fi
  if ! has_tty; then skip "needs an answer, but there is no terminal" "確認が必要ですが、端末がありません"; return 1; fi
  printf '  %s?%s %s %s ' "$c_ylw" "$c_reset" "$q" "$(L "(e.g. 1 3-5, a = all, Enter = none)" "（例: 1 3-5、a = すべて、Enter = なし）")"
  read -r ans </dev/tty || return 1
  case "$ans" in
    '') skip "skipped" "飛ばしました"; return 1 ;;
    a|A|all) ans="1-$n" ;;
  esac
  local -A want=()
  for tok in ${ans//,/ }; do
    if [[ "$tok" =~ ^([0-9]{1,6})(-([0-9]{1,6}))?$ ]]; then
      a=$(( 10#${BASH_REMATCH[1]} )); b=$(( 10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}} ))
      if [ "$a" -ge 1 ] && [ "$b" -le "$n" ] && [ "$a" -le "$b" ]; then
        while [ "$a" -le "$b" ]; do want[$a]=1; a=$(( a + 1 )); done
        continue
      fi
    fi
    warn "not in the list: $tok. Nothing was removed." "一覧にない番号です: ${tok}。何も削除していません。"; return 1
  done
  for (( i = 1; i <= n; i++ )); do
    [ -n "${want[$i]:-}" ] || continue
    PICKED+=("${ids[$(( i - 1 ))]}"); PICKED_KB=$(( PICKED_KB + kbs[i - 1] ))
  done
  RAN=1
}

# ---------- removing ----------
# Files and folders that running processes have open, listed once per category.
_open_paths() {
  find /proc/[0-9]*/cwd /proc/[0-9]*/exe /proc/[0-9]*/fd -maxdepth 1 -type l -printf '%l\n' 2>/dev/null
  awk '$6 ~ /^\// {print $6}' /proc/[0-9]*/maps 2>/dev/null
}
in_use() {
  [ -f "$WORK/open" ] || _open_paths 2>/dev/null | sort -u > "$WORK/open"
  D="$1" awk 'BEGIN { d = ENVIRON["D"] } $0 == d || index($0, d "/") == 1 { f = 1; exit } END { exit !f }' "$WORK/open"
}

# rm_path <path> — with the checks that every removal must pass.
rm_path() {
  local p="$1" kb="${2:-}"
  # an absolute path at least two levels deep, and never $HOME or a parent of it
  case "$p" in /*/*) ;; *) warn "refusing to remove: $p" "削除できない場所です: $p"; return 1 ;; esac
  case "$HOME/" in "${p%/}"/*) warn "refusing to remove: $p" "削除できない場所です: $p"; return 1 ;; esac
  if [ ! -e "$p" ] && [ ! -L "$p" ]; then skip "not present: $(tilde "$p")" "ありません: $(tilde "$p")"; return; fi
  [ -n "$kb" ] || kb=$(du_kb "$p")
  local size name; size=$(hkb "$kb"); name=$(tilde "$p")
  if in_use "$p"; then skip "in use, kept ($size): $name" "使用中のため、残しました ($size): $name"; return; fi
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would remove ($size): $name" "[dry-run] 削除対象 ($size): $name"; return; fi
  if spin compacting "$(L Removing 削除中)" "$name" rm -rf -- "$p"; then ok "removed ($size): $name" "削除しました ($size): $name"
  else warn "could not remove all of: $name" "一部を削除できませんでした: $name"; fi
}
# rm_all <total KiB> <path...> — one bar over all of them, by how much is freed.
rm_all() {
  local total="$1" p; shift
  rm -f "$WORK/open"
  GOAL_KB=$total; GOAL_FROM=$(disk_used_kb)
  for p in "$@"; do rm_path "$p"; done
  GOAL_KB=0
}

run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] $*"; return 0; fi
  say "  ${c_dim}\$ $*${c_reset}"
  "$@"
}

# run_quiet <command...> — run_cmd for commands that say nothing until they are
# done: a spinner while they run, then the last lines of their output.
run_quiet() {
  if [ "$DRY_RUN" -eq 1 ]; then run_cmd "$@"; return; fi
  # sudo may have to ask for the password again; leave it the terminal then
  if [ "$1" = sudo ] && ! sudo -n true 2>/dev/null; then run_cmd "$@"; return; fi
  say "  ${c_dim}\$ $*${c_reset}"
  local out rc
  out=$(spin compacting "$(L Running 実行中)" "$*" "$@" 2>&1); rc=$?
  [ -n "$out" ] && printf '%s\n' "$out" | tail -n 4 | sed 's/^/    /'
  [ "$rc" -eq 0 ] || warn "exit code $rc: $1" "終了コード $rc: $1"
  return "$rc"
}

# sudo asks for the password once, from the terminal, when it is first needed.
# (Reading via </dev/tty avoids the "password typed but sudo failed" problem
#  when the script's stdin is a pipe or process substitution.)
SUDO_STATE=""
need_sudo() {
  [ "$DRY_RUN" -eq 1 ] && return 0
  sudo -n true 2>/dev/null && return 0
  [ "$SUDO_STATE" = no ] && { skip "sudo not available" "sudo を使えません"; return 1; }
  # shellcheck disable=SC2024  # sudo itself reads the password here
  if have sudo && has_tty && sudo -v </dev/tty; then return 0; fi
  SUDO_STATE=no; warn "sudo unavailable or auth failed; skipping." "sudo を使えないか、認証に失敗しました。飛ばします。"; return 1
}

CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"

# ================================================================
# Projects: one walk over the scan roots, shared by several categories
# ================================================================
# Cargo writes this signature line into target/CACHEDIR.TAG.
CARGO_TAG="created by cargo"

# True if <dir> has files (build output and .git left out) changed in STALE_DAYS.
_src_recent() {
  [ -n "$(find "$1" -maxdepth 4 \
      \( -name node_modules -o -name target -o -name .next -o -name .nuxt -o -name .turbo \
         -o -name .svelte-kit -o -name .parcel-cache -o -name .git -o -name .lake -o -name .venv \
         -o -name venv -o -name .direnv -o -name '.*_cache' \) -prune \
      -o -type f -mtime -"$STALE_DAYS" -print -quit 2>/dev/null)" ]
}
# True if the git index of the repository around <dir> changed in STALE_DAYS
# (checkout, commit, add). Works in linked worktrees too.
_git_recent() {
  local idx
  idx=$(git -C "$1" rev-parse --path-format=absolute --git-path index 2>/dev/null) || return 1
  [ -f "$idx" ] && [ -n "$(find "$idx" -mtime -"$STALE_DAYS" -print 2>/dev/null)" ]
}
# True if anything was written into <build dir> in STALE_DAYS.
_dir_recent() { [ -n "$(find "$1" -maxdepth 5 -type f -mtime -"$STALE_DAYS" -print -quit 2>/dev/null)" ]; }
_state() { if "$@"; then echo recent; else echo stale; fi; }
_target_recent() { _dir_recent "$1" || _src_recent "$2"; }
_project_recent() { _src_recent "$1" || _git_recent "$1"; }

# A lockfile next to package.json, or in a parent folder (workspaces keep one
# lockfile at the top). Prints nothing; true if there is one.
_has_lock() {
  local d="$1" f
  [ -f "$d/package.json" ] || return 1
  while [ "$d" != / ] && [ "$d" != "$HOME" ]; do
    for f in package-lock.json npm-shrinkwrap.json pnpm-lock.yaml bun.lock bun.lockb yarn.lock; do
      [ -f "$d/$f" ] && return 0
    done
    [ -e "$d/.git" ] && return 1
    d=$(dirname "$d")
  done
  return 1
}

# Cargo build folders outside the projects: a shared target-dir, or the ones a
# tool keeps for itself in ~/.cache and ~/.local/share. Often the largest of all.
_shared_targets() {
  local t
  find "$CACHE_HOME" "$HOME/.local/share" -maxdepth 4 \( -name uv -o -name huggingface -o -name node_modules -o -name Trash \) -prune \
    -o -type f -name CACHEDIR.TAG -print 2>/dev/null | while IFS= read -r t; do
    grep -qs "$CARGO_TAG" "$t" && printf '%s\n' "${t%/*}"
  done
  [ -n "${CARGO_TARGET_DIR:-}" ] && grep -qs "$CARGO_TAG" "$CARGO_TARGET_DIR/CACHEDIR.TAG" && printf '%s\n' "$CARGO_TARGET_DIR"
}

_walk() {
  local r n prune=( '(' )
  for n in "${PRUNE_NAMES[@]}"; do prune+=( -name "$n" -o ); done
  for r in "${SCAN_ROOTS[@]}"; do
    [ -d "$r" ] || continue
    local hidden=( -path "$HOME/go/pkg" )
    # hidden folders directly under $HOME belong to tools, not to projects
    [ "${r%/}" = "$HOME" ] && hidden+=( -o -path "$HOME/.*" )
    find "${r%/}" -xdev -maxdepth "$FIND_DEPTH" "${prune[@]}" "${hidden[@]}" ')' -prune \
      -o -type d \( -name target -o -name node_modules -o -name .next -o -name .nuxt -o -name .turbo \
           -o -name .parcel-cache -o -name .svelte-kit -o -name .mypy_cache -o -name .ruff_cache \
           -o -name .pytest_cache -o -name .venv -o -name venv -o -name .lake -o -name .terraform \
           -o -name .git -o -name .direnv \) -prune -print \
      -o -type f -name CACHEDIR.TAG -print 2>/dev/null
  done
}

# What each found folder is: <kind>\t<stale|recent>\t<path>. Only folders that
# can be positively identified are listed.
_classify() {
  local p base par
  while IFS= read -r p; do
    base=${p##*/}; par=${p%/*}
    case "$base" in
      target)
        [ -f "$par/Cargo.toml" ] || grep -qs "$CARGO_TAG" "$p/CACHEDIR.TAG" || continue
        printf 'build\t%s\t%s\n' "$(_state _target_recent "$p" "$par")" "$p" ;;
      CACHEDIR.TAG)   # a cargo build folder with another name (CARGO_TARGET_DIR)
        [ "${par##*/}" != target ] || continue
        grep -qs "$CARGO_TAG" "$p" || continue
        printf 'build\t%s\t%s\n' "$(_state _dir_recent "$par")" "$par" ;;
      .next|.nuxt|.turbo|.parcel-cache|.svelte-kit)
        [ -f "$par/package.json" ] || continue
        printf 'build\t%s\t%s\n' "$(_state _project_recent "$par")" "$p" ;;
      .mypy_cache|.ruff_cache|.pytest_cache)
        printf 'build\t%s\t%s\n' "$(_state _dir_recent "$p")" "$p" ;;
      node_modules)
        _has_lock "$par" || continue
        printf 'node\t%s\t%s\n' "$(_state _project_recent "$par")" "$p" ;;
      .venv|venv)
        [ -f "$p/pyvenv.cfg" ] || continue
        printf 'env\t%s\t%s\n' "$(_state _project_recent "$par")" "$p" ;;
      .lake)
        [ -f "$par/lake-manifest.json" ] || continue
        printf 'env\t%s\t%s\n' "$(_state _project_recent "$par")" "$p" ;;
      .terraform)     # only the plugins: the rest holds the backend and workspace
        [ -d "$p/providers" ] && printf 'env\t%s\t%s\n' "$(_state _project_recent "$par")" "$p/providers" ;;
      .git) printf 'git\t-\t%s\n' "$p" ;;
      .direnv) printf 'direnv\t%s\t%s\n' "$(_state _dir_recent "$p")" "$p" ;;
    esac
  done < <(_walk)
  while IFS= read -r p; do
    [ -n "$p" ] && printf 'build\t%s\t%s\n' "$(_state _dir_recent "$p")" "$p"
  done < <(_shared_targets)
}

# Writes $WORK/projects: <kind>\t<state>\t<KiB>\t<path>. The sizes are measured
# four at a time.
scan_projects() {
  _classify | sort -u > "$WORK/projects.found"
  cut -f3 "$WORK/projects.found" | tr '\n' '\0' | xargs -0 -r -P 4 -n 4 du -sk -- 2>/dev/null > "$WORK/projects.size"
  awk -F'\t' -v OFS='\t' 'NR==FNR { s[$2] = $1; next } ($3 in s) { print $1, $2, s[$3], $3 }' \
    "$WORK/projects.size" "$WORK/projects.found" > "$WORK/projects.tmp"
  mv "$WORK/projects.tmp" "$WORK/projects"
}
# projects <kind regex> <state regex> — lines of <KiB>\t<label>\t<path>, waits for the walk
projects() {
  while [ ! -f "$WORK/projects" ]; do sleep 0.1; done
  awk -F'\t' -v OFS='\t' -v k="^($1)\$" -v s="^($2)\$" -v h="$HOME/" \
    '$1 ~ k && $2 ~ s { l = $4; if (index(l, h) == 1) l = "~/" substr(l, length(h) + 1); print $3, l, $4 }' "$WORK/projects"
}
sum_kb() { awk -F'\t' '{ s += $1 } END { printf "%d", s }'; }
# rm_list <file of KiB\tlabel\tpath>
rm_list() {
  local paths=()
  mapfile -t paths < <(sort -t$'\t' -k1,1nr "$1" | cut -f3)
  rm_all "$(sum_kb < "$1")" ${paths[@]+"${paths[@]}"}
}

# ================================================================
# Categories. add_cat <key> <tier> <where> <name> <description> <名前> <説明>
#   tier   safe (regenerable, --yes runs it) or ask (always asks)
#   where  the disk that gains the space: wsl, docker or - (none)
#   scan_<key> prints the KiB that could be freed; run_<key> asks and cleans
# ================================================================
KEYS=(); declare -A TIER WHERE NAME DESC SIZE RESULT FREED TOOK
add_cat() { KEYS+=("$1"); TIER[$1]=$2; WHERE[$1]=$3; NAME[$1]=$(L "$4" "$6"); DESC[$1]=$(L "$5" "$7"); SIZE[$1]=0; RESULT[$1]=none; FREED[$1]=0; TOOK[$1]=0; }

# ---------------- safe ----------------
add_cat build safe wsl "Old build output" \
  "Rust target/, .next, .turbo, .mypy_cache ... of projects untouched for $STALE_DAYS+ days; rebuilt on the next build" \
  "古いビルド成果物" \
  "$STALE_DAYS 日以上さわっていないプロジェクトの Rust の target/、.next、.turbo、.mypy_cache など。次のビルドで作り直されます"
scan_build() { projects build stale > "$WORK/build"; sum_kb < "$WORK/build"; }
run_build() {
  local n; n=$(wc -l < "$WORK/build")
  confirm "Remove $n old build folders" safe "古いビルド成果物 $n 件を削除しますか？" && rm_list "$WORK/build"
}

add_cat node safe wsl "Old node_modules" \
  "projects untouched for $STALE_DAYS+ days that have a lockfile; restore with npm ci / pnpm i / bun i" \
  "古い node_modules" \
  "$STALE_DAYS 日以上さわっておらず、ロックファイルのあるプロジェクトのもの。npm ci / pnpm i / bun i で戻せます"
scan_node() { projects node stale > "$WORK/node"; sum_kb < "$WORK/node"; }
run_node() {
  local n; n=$(wc -l < "$WORK/node")
  confirm "Remove $n old node_modules" safe "古い node_modules $n 件を削除しますか？" && rm_list "$WORK/node"
}

add_cat caches safe wsl "Package caches" \
  "uv, npm, bun, pnpm, pip, Go, cargo, Nix downloads; fetched again when needed" \
  "パッケージキャッシュ" "uv、npm、bun、pnpm、pip、Go、cargo、Nix のダウンロード。必要になれば取り直します"
UV_DIR="${UV_CACHE_DIR:-$CACHE_HOME/uv}"
GO_BUILD="${GOCACHE:-$CACHE_HOME/go-build}"
GO_MOD="${GOMODCACHE:-${GOPATH:-$HOME/go}/pkg/mod}"
scan_caches() {
  du_kb "$UV_DIR" "$HOME/.npm/_cacache" "$HOME/.npm/_npx" "$HOME/.bun/install/cache" "$CACHE_HOME/pip" "$GO_BUILD" "$GO_MOD" \
    "$HOME/.cargo/registry/cache" "$HOME/.cargo/registry/src" "$CACHE_HOME/nix"
}
# Tools from a Nix dev shell are often not on PATH here. Their caches are plain
# folders then, except for the pnpm store, which projects link into.
run_caches() {
  confirm "Clean package caches" safe "パッケージキャッシュを掃除しますか？" || return
  rm -f "$WORK/open"
  # uv waits up to 5 minutes for other uv processes by default
  if [ -d "$UV_DIR" ]; then if have uv; then UV_LOCK_TIMEOUT="${UV_LOCK_TIMEOUT:-60}" run_quiet uv cache clean; else rm_path "$UV_DIR"; fi; fi
  if [ -d "$HOME/.npm/_cacache" ]; then if have npm; then run_quiet npm cache clean --force; else rm_path "$HOME/.npm/_cacache"; fi; fi
  if [ -d "$HOME/.npm/_npx" ]; then rm_path "$HOME/.npm/_npx"; fi
  if [ -d "$HOME/.bun/install/cache" ]; then rm_path "$HOME/.bun/install/cache"; fi
  have pnpm && run_quiet pnpm store prune
  if [ -d "$CACHE_HOME/pip" ]; then rm_path "$CACHE_HOME/pip"; fi
  if have go; then run_quiet go clean -cache -modcache
  else
    [ -d "$GO_BUILD" ] && rm_path "$GO_BUILD"
    # Go makes its module cache read-only
    if [ -d "$GO_MOD" ]; then [ "$DRY_RUN" -eq 1 ] || chmod -R u+w "$GO_MOD"; rm_path "$GO_MOD"; fi
  fi
  if [ -d "$HOME/.cargo/registry/src" ]; then rm_path "$HOME/.cargo/registry/src"; fi
  if [ -d "$HOME/.cargo/registry/cache" ]; then rm_path "$HOME/.cargo/registry/cache"; fi
  if [ -d "$CACHE_HOME/nix" ]; then rm_path "$CACHE_HOME/nix"; fi
}

add_cat logs safe wsl "Editor server logs" "VS Code / Cursor remote logs older than 2 days" \
  "エディタのサーバログ" "VS Code / Cursor のリモート側のログのうち、2 日より古いもの"
_old_logs() {
  local b
  for b in "$HOME/.vscode-server/data/logs" "$HOME/.cursor-server/data/logs"; do
    [ -d "$b" ] && find "$b" -mindepth 1 -maxdepth 1 -type d -mtime +2 -print
  done
}
scan_logs() { _old_logs | while IFS= read -r p; do printf '%s\t%s\t%s\n' "$(du_kb "$p")" "$p" "$p"; done > "$WORK/logs"; sum_kb < "$WORK/logs"; }
run_logs() { confirm "Remove old editor server logs" safe "エディタのサーバの古いログを削除しますか？" && rm_list "$WORK/logs"; }

add_cat dbuild safe docker "Docker build cache" "build cache and untagged images; containers and tagged images are not touched" \
  "Docker のビルドキャッシュ" "ビルドキャッシュと、タグのないイメージ。コンテナとタグ付きのイメージには触れません"
docker_up() { have docker && docker info >/dev/null 2>&1; }
# "12.3GB" (docker's SI units) on stdin, one per line -> KiB in total
_si_kb() {
  awk '{ v = $1 + 0
         if ($1 ~ /TB/) v *= 1e12; else if ($1 ~ /GB/) v *= 1e9; else if ($1 ~ /MB/) v *= 1e6; else if ($1 ~ /kB/) v *= 1e3
         s += v } END { printf "%d", s / 1024 }'
}
docker_used_kb() { docker system df --format '{{.Size}}' 2>/dev/null | _si_kb; }
_docker_df() { docker system df --format $'{{.Type}}\t{{.Reclaimable}}' 2>/dev/null | awk -F'\t' -v t="$1" '$1 == t { print $2 }'; }
scan_dbuild() { docker_up || { echo 0; return; }; _docker_df "Build Cache" | _si_kb; }
run_dbuild() {
  confirm "Clean the Docker build cache" safe "Docker のビルドキャッシュを掃除しますか？" || return
  run_quiet docker buildx prune -af
  run_quiet docker image prune -f      # untagged images only
}

# ---------------- ask ----------------
add_cat ditems ask docker "Docker containers + images" \
  "stopped containers, then images no container uses; you pick. Volumes are never removed" \
  "Docker のコンテナとイメージ" "停止中のコンテナと、どのコンテナも使っていないイメージ。自分で選びます。ボリュームは削除しません"
_stopped() {
  docker ps -a --filter status=exited --filter status=created --filter status=dead \
    --format $'{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Size}}' --size 2>/dev/null
}
_unused_images() {
  docker ps -aq 2>/dev/null | xargs -r docker inspect --format '{{.Image}}' 2>/dev/null | sort -u > "$WORK/img.used"
  docker image ls --no-trunc --format $'{{.ID}}\t{{.Repository}}:{{.Tag}}\t{{.Size}}\t{{.CreatedSince}}' 2>/dev/null \
    | awk -F'\t' 'NR==FNR { u[$1] = 1; next } !($1 in u)' "$WORK/img.used" -
}
scan_ditems() {
  docker_up || { echo 0; return; }
  local id name img st sz
  while IFS=$'\t' read -r id name img st sz; do
    printf '%s\t%s\t%s\n' "$(printf '%s\n' "$sz" | _si_kb)" "$name  ($img, $st)" "$id"
  done < <(_stopped) > "$WORK/containers"
  _docker_df Images | _si_kb
  _unused_images | grep -c . > "$WORK/images.n"
}
run_ditems() {
  local id tag sz since vol
  if [ -s "$WORK/containers" ]; then
    para "Stopped containers. What they wrote outside a volume is lost with them:" \
      "停止中のコンテナ。ボリュームの外に書いたものは、一緒に消えます:"
    if pick "Remove which containers?" "$WORK/containers" "どのコンテナを削除しますか？"; then
      run_quiet docker rm "${PICKED[@]}"
    fi
  fi
  # looked up now, because removing a container can leave its image unused
  while IFS=$'\t' read -r id tag sz since; do
    case "$tag" in *'<none>'*) tag=$id ;; esac
    printf '%s\t%s\t%s\n' "$(printf '%s\n' "$sz" | _si_kb)" "$tag  ($since)" "$tag"
  done < <(_unused_images) > "$WORK/images"
  if [ -s "$WORK/images" ]; then
    para "Images that no container uses, not even a stopped one (sizes include shared layers):" \
      "停止中のものも含め、どのコンテナも使っていないイメージ（サイズには共有のレイヤーも入ります）:"
    pick "Remove which images?" "$WORK/images" "どのイメージを削除しますか？" && run_quiet docker image rm "${PICKED[@]}"
  fi
  vol=$(_docker_df "Local Volumes")
  [ -n "$vol" ] && note "Unused volumes hold $vol. They are kept, because they may be databases." \
    "使っていないボリュームが $vol あります。データベースかもしれないため、残します。"
}

add_cat recent ask wsl "Recent build output" \
  "build folders and node_modules of projects in use in the last $STALE_DAYS days; removing one costs a full rebuild" \
  "最近のビルド成果物" \
  "この $STALE_DAYS 日に使ったプロジェクトのビルド先と node_modules。削除すると、全体のビルドし直しになります"
scan_recent() { projects 'build|node' recent > "$WORK/recent"; sum_kb < "$WORK/recent"; }
run_recent() { pick "Remove which?" "$WORK/recent" "どれを削除しますか？" && rm_all "$PICKED_KB" "${PICKED[@]}"; }

add_cat envs ask wsl "Project environments" \
  "Python .venv, Lean .lake, Terraform providers; large downloads to restore" \
  "プロジェクトの環境" "Python の .venv、Lean の .lake、Terraform のプロバイダ。戻すには大きなダウンロードが必要です"
scan_envs() {
  local kb label p
  projects env '.*' | while IFS=$'\t' read -r kb label p; do
    case "$p" in
      */.lake|*/providers) ;;
      *) local d=${p%/*}
         [ -f "$d/uv.lock" ] || [ -f "$d/requirements.txt" ] || [ -f "$d/pyproject.toml" ] || [ -f "$d/Pipfile.lock" ] \
           || label="$label  ($(L "no manifest: may not be restorable" "依存関係のファイルがなく、戻せないかもしれません"))" ;;
    esac
    printf '%s\t%s\t%s\n' "$kb" "$label" "$p"
  done > "$WORK/envs"
  sum_kb < "$WORK/envs"
}
run_envs() { pick "Remove which?" "$WORK/envs" "どれを削除しますか？" && rm_all "$PICKED_KB" "${PICKED[@]}"; }

add_cat bigcache ask wsl "Large folders in ~/.cache" \
  "100 MiB and up, plus the Trash; models from Hugging Face are listed one by one" \
  "~/.cache の大きなフォルダ" "100 MiB 以上のものと、ゴミ箱。Hugging Face のモデルは 1 つずつ並べます"
scan_bigcache() {
  local d
  {
    for d in "$CACHE_HOME"/* "$CACHE_HOME"/huggingface/hub/models--* "$CACHE_HOME"/huggingface/hub/datasets--* \
             "$HOME/.local/share/Trash"; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      # these have a category of their own
      case "$d" in "$UV_DIR"|"$GO_BUILD"|"$CACHE_HOME"/pip|"$CACHE_HOME"/nix|"$CACHE_HOME"/huggingface) continue ;; esac
      grep -qs "$CARGO_TAG" "$d/CACHEDIR.TAG" && continue
      printf '%s\0' "$d"
    done
  } | xargs -0 -r -P 4 -n 4 du -sk -- 2>/dev/null \
    | awk -F'\t' -v OFS='\t' -v h="$HOME/" '$1 >= 102400 { l = $2; if (index(l, h) == 1) l = "~/" substr(l, length(h) + 1); print $1, l, $2 }' > "$WORK/bigcache"
  sum_kb < "$WORK/bigcache"
}
run_bigcache() { pick "Remove which?" "$WORK/bigcache" "どれを削除しますか？" && rm_all "$PICKED_KB" "${PICKED[@]}"; }

add_cat oldver ask wsl "Old tool versions" \
  "earlier versions of Claude Code, cursor-agent, the editor servers and Orca's server; the ones in use are not listed" \
  "古いバージョンのツール" \
  "Claude Code、cursor-agent、エディタのサーバ、Orca のサーバの前のバージョン。使用中のものは並べません"
scan_oldver() {
  local base v links newest
  links=$(find "$HOME/.local/bin" -maxdepth 1 -type l -printf '%l\n' 2>/dev/null)
  for base in "$HOME/.local/share/claude/versions" "$HOME/.local/share/cursor-agent/versions" \
              "$HOME/.cursor-server/data/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/share/cursor-agent/versions" \
              "$HOME/.vscode-server/bin" "$HOME/.vscode-server/cli/servers" "$HOME/.cursor-server/bin"; do
    [ -d "$base" ] || continue
    newest=$(find "$base" -mindepth 1 -maxdepth 1 ! -name '*.json' -printf '%T@\t%f\n' | sort -rn | head -1 | cut -f2-)
    for v in "$base"/*; do
      [ -e "$v" ] && [ "${v##*/}" != "$newest" ] || continue
      case "$v" in *.json) continue ;; esac
      case "$links" in *"/${v##*/}"*) continue ;; esac
      printf '%s\t%s\t%s\n' "$(du_kb "$v")" "$(tilde "$v")" "$v"
    done
  done > "$WORK/oldver"
  _old_orcad >> "$WORK/oldver"
  sum_kb < "$WORK/oldver"
}
# Server builds that Orca put into ~/.orca-remote. Orca pins the active and the
# previous one in orcad-active.json and mentions others in the JSON files next to
# it; without a readable record nothing is listed.
_old_orcad() {
  local r="$HOME/.orca-remote" d v
  grep -qs '"active"[[:space:]]*:[[:space:]]*"' "$r/orcad-active.json" || return 0
  for d in "$r"/orcad-[0-9]*; do
    [ -d "$d" ] || continue
    v=${d##*/orcad-}
    [ -z "$(find "$r" -maxdepth 2 -name '*.json' -not -path "$r/orcad-[0-9]*" -exec grep -qsF -- "$v" {} \; -print -quit)" ] || continue
    [ -n "$(find "$d" -maxdepth 0 -mtime +"$STALE_DAYS")" ] || continue
    printf '%s\t%s\t%s\n' "$(du_kb "$d")" "$(tilde "$d")" "$d"
  done
}
run_oldver() { pick "Remove which?" "$WORK/oldver" "どれを削除しますか？" && rm_all "$PICKED_KB" "${PICKED[@]}"; }

add_cat orca ask wsl "Orca workspaces" \
  "Git worktrees Orca made for finished tasks; only clean ones can be picked, and their branches stay" \
  "Orca の worktree" "終わったタスクの git worktree。変更の残っていないものだけを選べます。ブランチは残ります"
ORCA_ROOT="${WSL_CLEANER_ORCA_ROOT:-$HOME/orca/workspaces}"
# Worktrees with uncommitted files, or with commits that no branch holds, go to
# orca.keep: they are shown but cannot be picked.
scan_orca() {
  local w g main b dirty ahead ign days why
  local -x GIT_OPTIONAL_LOCKS=0     # 'git status' would refresh the index file otherwise
  : > "$WORK/orca"; : > "$WORK/orca.keep"
  for w in "$ORCA_ROOT"/*/*; do
    [ -f "$w/.git" ] || continue      # a linked worktree has a .git file, not a folder
    g=$(git -C "$w" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || continue
    main=${g%/.git}
    b=$(git -C "$w" symbolic-ref -q --short HEAD)
    # not being able to tell counts as changed
    dirty=$(git -C "$w" status --porcelain 2>/dev/null | grep -c .); git -C "$w" status --porcelain >/dev/null 2>&1 || dirty=1
    ahead=$(git -C "$w" rev-list --count HEAD --not --remotes 2>/dev/null || echo 1)
    ign=$(git -C "$w" status --porcelain --ignored 2>/dev/null | grep -c '^!!')
    days=$(( ( $(date +%s) - $(git -C "$w" log -1 --format=%ct 2>/dev/null || echo 0) ) / 86400 ))
    why=""
    [ "$dirty" -gt 0 ] && why=$(L "$dirty uncommitted" "未コミット $dirty 件")
    [ -z "$b" ] && [ "$ahead" -gt 0 ] && why=$(L "commits on no branch" "どのブランチにもないコミットあり")
    if [ -n "$why" ]; then printf '%s  (%s)\n' "$(tilde "$w")" "$why" >> "$WORK/orca.keep"; continue; fi
    why=$(L "last commit $days days ago" "最後のコミットは $days 日前")
    [ "$ahead" -gt 0 ] && why+=$(L ", $ahead unpushed commits stay on $b" "、未 push のコミット $ahead 件は $b に残る")
    [ "$ign" -gt 0 ] && why+=$(L ", $ign ignored files or folders are lost" "、git 管理外のファイルやフォルダ $ign 件は消える")
    printf '%s\t%s  (%s)\t%s\n' "$(du_kb "$w")" "${w#"$ORCA_ROOT"/}" "$why" "$main|$w" >> "$WORK/orca"
  done
  # what Orca renamed for deletion and then could not finish deleting
  find "$ORCA_ROOT" -mindepth 1 -maxdepth 2 -type d -regextype posix-extended \
    -regex '.*/\.orca-trash-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' -print 2>/dev/null | while IFS= read -r w; do
    printf '%s\t%s  (%s)\t%s\n' "$(du_kb "$w")" "${w#"$ORCA_ROOT"/}" \
      "$(L "left over from a worktree Orca removed" "Orca が削除した worktree の残り")" "$w" >> "$WORK/orca"
  done
  sum_kb < "$WORK/orca"
}
run_orca() {
  local x w
  if [ -s "$WORK/orca.keep" ]; then
    say "  Kept, because work would be lost:" "  作業が失われるため、残すもの:"; sed 's/^/    /' "$WORK/orca.keep"
  fi
  pick "Remove which worktrees?" "$WORK/orca" "どの worktree を削除しますか？" || return
  rm -f "$WORK/open"
  for x in "${PICKED[@]}"; do
    w=${x#*|}
    if [ "$w" = "$x" ]; then rm_path "$x"; continue; fi
    if in_use "$w"; then skip "in use, kept: $(tilde "$w")" "使用中のため、残しました: $(tilde "$w")"; continue; fi
    # without --force, so that git itself refuses if something changed since
    run_quiet git -C "${x%%|*}" worktree remove -- "$w"
  done
}

add_cat gitgc ask wsl "Large Git repositories" \
  "'git gc' where .git is over 100 MiB. History is not rewritten; how much it frees is only known afterwards" \
  "大きな Git リポジトリ" ".git が 100 MiB を超えるところで 'git gc' を実行します。履歴は書き換えません。空く量は実行するまで分かりません"
scan_gitgc() { projects git - | awk -F'\t' -v OFS='\t' '$1 >= 102400 { sub(/\/\.git$/, "", $2); sub(/\/\.git$/, "", $3); print }' > "$WORK/gitgc"; echo 0; }
# Plain gc: --aggressive rewrites every pack for little gain, and --prune=now can
# damage a repository that another process is writing to.
run_gitgc() {
  local r
  pick "Run 'git gc' in which?" "$WORK/gitgc" "どれで 'git gc' を実行しますか？" || return
  for r in "${PICKED[@]}"; do run_quiet git -C "$r" gc; done
}

add_cat pkgs ask wsl "Distro package cache" "downloaded packages; the installed version of each stays" \
  "OS のパッケージ" "ダウンロード済みのパッケージ。入っているバージョンのものは残します"
PACMAN_CACHE=/var/cache/pacman/pkg
scan_pkgs() {
  if have paccache; then
    # "==> finished dry run: 12 candidates (disk space saved: 1.23 GiB)"
    { paccache -dk1; paccache -duk0; } 2>/dev/null | sed -nE 's/.*disk space saved: ([0-9.]+) ([KMGT]i?B|B).*/\1 \2/p' \
      | awk '{ v = $1; if ($2 ~ /^T/) v *= 1073741824; else if ($2 ~ /^G/) v *= 1048576; else if ($2 ~ /^M/) v *= 1024; else if ($2 == "B") v /= 1024; s += v } END { printf "%d", s }'
  elif have pacman; then
    # what 'pacman -Sc' drops: files whose version is not the installed one
    pacman -Q 2>/dev/null | tr ' ' '-' > "$WORK/pacman.q"
    find "$PACMAN_CACHE" -maxdepth 1 -type f -name '*.pkg.tar*' -printf '%k\t%f\n' 2>/dev/null \
      | awk -F'\t' 'NR==FNR { q[$0] = 1; next } { n = $2; sub(/-[^-]+\.pkg\.tar.*$/, "", n); if (!(n in q)) s += $1 } END { printf "%d", s }' "$WORK/pacman.q" -
  elif have apt-get; then du_kb /var/cache/apt/archives
  else echo 0; fi
}
run_pkgs() {
  local orphans
  if have pacman; then
    confirm "Clean the pacman cache" ask "pacman のキャッシュを掃除しますか？" || return
    need_sudo || return
    if have paccache; then
      run_quiet sudo paccache -rk1     # one version of each installed package
      run_quiet sudo paccache -ruk0    # nothing of packages that are gone
    else
      note "install pacman-contrib to also drop older versions of installed packages" \
        "pacman-contrib を入れると、入っているパッケージの古いバージョンも削除できます"
      run_quiet sudo pacman -Sc --noconfirm
    fi
    orphans=$(pacman -Qtdq 2>/dev/null || true)
    if [ -n "$orphans" ]; then
      say "  Packages that nothing depends on any more:" "  もう何からも必要とされていないパッケージ:"; printf '%s\n' "$orphans" | sed 's/^/    /'
      # shellcheck disable=SC2086
      confirm "Remove these orphans" ask "これらのパッケージを削除しますか？" && run_cmd sudo pacman -Rns --noconfirm $orphans
    fi
  else
    confirm "Clean the apt cache and remove unneeded packages" ask "apt のキャッシュを掃除し、不要なパッケージを削除しますか？" && need_sudo || return
    run_quiet sudo apt-get clean
    run_quiet sudo apt-get autoremove -y
  fi
}

add_cat syslogs ask wsl "System logs + crash dumps" "journal down to 200 MB; systemd core dumps" \
  "システムのログ" "ジャーナルを 200 MB まで縮め、systemd のコアダンプを削除します"
scan_syslogs() {
  local j c
  j=$(( $(du_kb /var/log/journal) - 204800 )); [ "$j" -gt 0 ] || j=0
  c=$(du_kb /var/lib/systemd/coredump); [ "$c" -ge 1024 ] || c=0
  echo "$j" > "$WORK/journal"; echo "$c" > "$WORK/dumps"
  echo $(( j + c ))
}
run_syslogs() {
  confirm "Shrink the journal and remove crash dumps" ask "ジャーナルを縮め、コアダンプを削除しますか？" && need_sudo || return
  [ "$(cat "$WORK/journal")" -gt 0 ] && run_quiet sudo journalctl --vacuum-size=200M
  [ "$(cat "$WORK/dumps")" -gt 0 ] && run_quiet sudo find /var/lib/systemd/coredump -mindepth 1 -maxdepth 1 -type f -delete
}

add_cat locales ask wsl "Unused locales" "/usr/share/locale, keeping: ${KEEP_LOCALES[*]}" \
  "使わないロケール" "/usr/share/locale。残すもの: ${KEEP_LOCALES[*]}"
_locales() {
  local k expr=()
  for k in "${KEEP_LOCALES[@]}"; do expr+=( ! -name "$k" ! -name "${k}[_@.]*" ); done
  find /usr/share/locale -mindepth 1 -maxdepth 1 -type d "${expr[@]}" "$@" 2>/dev/null
}
scan_locales() { _locales -print0 | xargs -0 -r du -skc -- 2>/dev/null | awk '$2 == "total" { s += $1 } END { printf "%d", s }'; }
run_locales() {
  confirm "Remove unused locales" ask "使わないロケールを削除しますか？" && need_sudo || return
  local list=(); mapfile -d '' -t list < <(_locales -print0)
  [ "${#list[@]}" -gt 0 ] || return
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would remove ${#list[@]} folders in /usr/share/locale" "[dry-run] 削除対象: /usr/share/locale のフォルダ ${#list[@]} 件"; return; fi
  spin compacting "$(L Removing 削除中)" "/usr/share/locale" sudo rm -rf -- "${list[@]}" \
    && ok "removed ${#list[@]} locales" "ロケールを ${#list[@]} 件削除しました"
}

if [ "$INCLUDE_CUDA" -eq 1 ]; then
  add_cat cuda ask wsl "System CUDA toolkit" "/opt/cuda or /usr/local/cuda; removing it loses nvcc and the like" \
    "システムの CUDA" "/opt/cuda か /usr/local/cuda。削除すると nvcc などが使えなくなります"
  CUDA_DIR=$([ -d /opt/cuda ] && echo /opt/cuda || echo /usr/local/cuda)
  scan_cuda() { du_kb "$CUDA_DIR"; }
  run_cuda() {
    confirm "Remove $CUDA_DIR" ask "$CUDA_DIR を削除しますか？" && need_sudo || return
    if have pacman && pacman -Qo "$CUDA_DIR" >/dev/null 2>&1; then run_cmd sudo pacman -R cuda --noconfirm
    else run_cmd sudo rm -rf "$CUDA_DIR"; fi
  }
fi

# ---------------- last: what the steps above released ----------------
add_cat nix safe wsl "Nix store" "garbage collection, then hard links for duplicates; old generations only if you say so" \
  "Nix ストア" "GC のあと、重複をハードリンクにまとめます。古い世代は、確認したときだけ削除します"
_nix_dead_kb() { nix-store --gc --print-dead 2>/dev/null | xargs -r nix-store -q --size 2>/dev/null | awk '{ s += $1 } END { printf "%d", s / 1024 }'; }
# Generations of your own profiles older than NIX_KEEP_DAYS, without the current one
_old_generations() {
  local prof cur l
  for prof in "$HOME"/.local/state/nix/profiles/* /nix/var/nix/profiles/per-user/"${USER:-$(id -un)}"/*; do
    [ -L "$prof" ] || continue
    cur=$(readlink "$prof"); cur=${cur##*/}
    case "$cur" in "${prof##*/}"-[0-9]*-link) ;; *) continue ;; esac
    for l in "$prof"-[0-9]*-link; do
      [ "${l##*/}" != "$cur" ] && [ -n "$(find "$l" -maxdepth 0 -mtime +"$NIX_KEEP_DAYS" 2>/dev/null)" ] && printf '%s\n' "$l"
    done
  done
}
# direnv environments not used for STALE_DAYS. They keep their packages alive.
_old_direnv() {
  local l t
  for l in /nix/var/nix/gcroots/auto/*; do
    t=$(readlink "$l" 2>/dev/null) || continue
    case "$t" in */.direnv/*) [ -L "$t" ] && [ -n "$(find "$t" -maxdepth 0 -mtime +"$STALE_DAYS" 2>/dev/null)" ] && printf '%s\n' "$t" ;; esac
  done
}
scan_nix() {
  have nix-store || { echo 0; return; }
  _old_generations > "$WORK/nixgen"; _old_direnv > "$WORK/direnv"
  local kb; kb=$(_nix_dead_kb)
  # at least 1, so that the category is offered when only old roots are left
  if [ "${kb:-0}" -eq 0 ] && { [ -s "$WORK/nixgen" ] || [ -s "$WORK/direnv" ]; }; then kb=1; fi
  echo "${kb:-0}"
}
run_nix() {
  local n l gc=(nix-collect-garbage)
  n=$(grep -c . "$WORK/nixgen")
  if [ "$n" -gt 0 ]; then
    sed 's/^/    /' "$WORK/nixgen" | head -n 10
    confirm "Also delete $n generations older than $NIX_KEEP_DAYS days (no rollback to them)" ask \
      "$NIX_KEEP_DAYS 日より古い世代 $n 件も削除しますか？（その世代には戻せなくなります）" && gc+=(--delete-older-than "${NIX_KEEP_DAYS}d")
  fi
  n=$(grep -c . "$WORK/direnv")
  if [ "$n" -gt 0 ]; then
    sed 's/^/    /' "$WORK/direnv" | head -n 10
    if confirm "Also release $n direnv environments unused for $STALE_DAYS+ days (rebuilt when you enter them)" ask \
         "$STALE_DAYS 日以上使っていない direnv の環境 $n 件も解放しますか？（次に入ったときに作り直されます）" && [ "$DRY_RUN" -eq 0 ]; then
      while IFS= read -r l; do [ -L "$l" ] && rm -f -- "$l"; done < "$WORK/direnv"
    fi
  fi
  confirm "Collect garbage in the Nix store" safe "Nix ストアの GC を実行しますか？" || return
  run_quiet "${gc[@]}"
  # after the collection: linking what is about to be deleted would be wasted writes
  run_quiet nix-store --optimise
}

add_cat trim ask - "Return free blocks" "fstrim, so that compacting the .vhdx on Windows gives the space back" \
  "空きブロックの解放" "fstrim。Windows で .vhdx を圧縮したときに、容量が戻るようにします"
scan_trim() { if have fstrim; then echo 1; else echo 0; fi; }
run_trim() {
  confirm "Run fstrim here" ask "ここで fstrim を実行しますか？" || return
  need_sudo && run_quiet sudo fstrim -av
}

# ================================================================
# Windows side: how large the .vhdx files are. Read-only.
# ================================================================
wait_host() { local i=0; while kill -0 "$1" 2>/dev/null && [ "$i" -lt 200 ]; do sleep 0.1; i=$(( i + 1 )); done; }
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
MOUNTS="${WSL_CLEANER_MOUNTS:-/proc/self/mounts}"   # another file only for tests
POWERSHELL=$(win_exe powershell.exe Windows/System32/WindowsPowerShell/v1.0/powershell.exe) || POWERSHELL=
WSL_EXE=$(win_exe wsl.exe Windows/System32/wsl.exe) || WSL_EXE=
host_info() { # prints: <name>\t<bytes>\t<path>
  [ -n "$POWERSHELL" ] || return 0
  # shellcheck disable=SC2016  # PowerShell variables
  timeout 20 "$POWERSHELL" -NoProfile -NonInteractive -Command '
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    Get-ChildItem HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss | ForEach-Object {
      $base = ([string]$_.GetValue("BasePath")).Replace("\\?\", "")
      $file = [string]$_.GetValue("VhdFileName"); if (-not $file) { $file = "ext4.vhdx" }
      $name = [string]$_.GetValue("DistributionName"); $vhd = Join-Path $base $file
      if ($name -eq "docker-desktop") { $name = "docker"; $vhd = Join-Path (Split-Path $base) "disk\docker_data.vhdx" }
      if (Test-Path -LiteralPath $vhd) { "$name`t$((Get-Item -LiteralPath $vhd).Length)`t$vhd" }
    }' 2>/dev/null </dev/null | tr -d '\r'
}
# wsl.exe has "--manage <distro> --compact" since WSL 2.9.8. It trims by itself.
has_compact() {
  local h
  [ -n "$WSL_EXE" ] || return 1
  h=$(timeout 10 "$WSL_EXE" --help 2>/dev/null </dev/null | tr -d '\0')
  [[ "$h" == *--compact* ]]
}

# ================================================================
# Measure everything at once
# ================================================================
NAMEW=0; for k in "${KEYS[@]}"; do w=$(text_width "${NAME[$k]}"); [ "$w" -gt "$NAMEW" ] && NAMEW=$w; done
declare -A PNAME; for k in "${KEYS[@]}"; do PNAME[$k]=$(pad "${NAME[$k]}" "$NAMEW"); done   # the names in equal width
T0=$SECONDS

_scan_one() {
  local kb
  kb=$("scan_$1" 2>/dev/null)
  case "$kb" in ''|*[!0-9]*) kb=0 ;; esac
  echo "$kb" > "$WORK/size.$1.tmp"; mv "$WORK/size.$1.tmp" "$WORK/size.$1"
}

# One row per category while it is measured. A block slides in the ones that are
# busy; on a small terminal it is a single line instead.
measure() {
  local n=${#KEYS[@]} k i done_n kb tick=0 cols table=0 w=16 pos cells pid measuring
  measuring=$(L Measuring 計測中)
  LIVE_WAS=$LIVE
  LIVE=0; host_info > "$WORK/host" & HOST_PID=$!
  scan_projects & pid=$!
  for k in "${KEYS[@]}"; do _scan_one "$k" & done
  LIVE=$LIVE_WAS
  if [ "$LIVE" -eq 1 ]; then
    cols=$(term_cols)
    [ "$cols" -ge $(( NAMEW + w + 18 )) ] && [ "$(term_rows)" -gt $(( n + 2 )) ] && table=1
    printf '\e[?25l' >&3
  fi
  while :; do
    done_n=0; for k in "${KEYS[@]}"; do [ -f "$WORK/size.$k" ] && done_n=$(( done_n + 1 )); done
    if [ "$LIVE" -eq 1 ]; then
      taskbar $(( done_n * 100 / n ))
      if [ "$table" -eq 1 ]; then
        [ "$tick" -gt 0 ] && printf '\e[%dA' "$n" >&3
        for k in "${KEYS[@]}"; do
          if [ -f "$WORK/size.$k" ]; then
            read -r kb < "$WORK/size.$k"
            printf '\r\e[2K  %s✔%s %s  %s%s%s %9s\n' "$c_grn" "$c_reset" "${PNAME[$k]}" "$c_grn" "████████████████" "$c_reset" \
              "$( [ "$kb" -gt 1 ] && hkb "$kb" || echo - )" >&3
          else
            pos=$(( tick % ((w - 4) * 2) )); [ "$pos" -gt $(( w - 4 )) ] && pos=$(( (w - 4) * 2 - pos ))
            cells=""; for (( i = 0; i < w; i++ )); do if [ "$i" -ge "$pos" ] && [ "$i" -lt $(( pos + 4 )) ]; then cells+="█"; else cells+=" "; fi; done
            printf '\r\e[2K  %s%s%s %s  %s%s%s %8ss\n' "$c_cyn" "${ROW_SPIN[$(( tick % 8 ))]}" "$c_reset" "${PNAME[$k]}" \
              "$c_cyn" "$cells" "$c_reset" $(( SECONDS - T0 )) >&3
          fi
        done
      else
        printf '\r\e[2K%s%s%s  %s  %s  %d/%d' "$c_cyn" "${SPIN_searching[$(( tick % 8 ))]}" "$c_reset" "$measuring" "$(bar "$done_n" "$n" 12)" "$done_n" "$n" >&3
      fi
    fi
    [ "$done_n" -eq "$n" ] && break
    tick=$(( tick + 1 )); sleep 0.1
  done
  wait "$pid"
  if [ "$LIVE" -eq 1 ]; then
    # the chart below takes the place of the table
    [ "$table" -eq 1 ] && printf '\e[%dA' "$n" >&3
    printf '\r\e[J\e[?25h' >&3
  fi
  for k in "${KEYS[@]}"; do read -r kb < "$WORK/size.$k"; SIZE[$k]=$kb; done
}

# True if there is something to do in category <key>. Under 1 MiB is not worth a
# question, except for 1 (a scan's way to say "offer it, the size is unknown").
worth() {
  [ "${SIZE[$1]}" -ge 1024 ] || [ "${SIZE[$1]}" -eq 1 ] && return 0
  case "$1" in
    gitgc) [ -s "$WORK/gitgc" ] ;;
    ditems) [ -s "$WORK/containers" ] ;;
    orca) [ -s "$WORK/orca" ] ;;
    *) return 1 ;;
  esac
}

# The chart: what can be freed, by category.
overview() {
  local k max=1 safe=0 ask=0 tag none=() w=24 cols tsafe task sep list
  tsafe="$c_grn$(L safe 安全)$c_reset"; task="$c_ylw$(L 'ask ' 確認)$c_reset"
  cols=$( [ "$LIVE" -eq 1 ] && term_cols || echo 100 )
  w=$(( cols - NAMEW - 24 )); [ "$w" -gt 28 ] && w=28; [ "$w" -lt 6 ] && w=0
  for k in "${KEYS[@]}"; do [ "${SIZE[$k]}" -gt "$max" ] && max=${SIZE[$k]}; done
  hdr "What can be freed" "空けられる容量"
  for k in "${KEYS[@]}"; do
    [ "$k" = trim ] && continue
    worth "$k" || { none+=("${NAME[$k]}"); continue; }
    if [ "${TIER[$k]}" = safe ]; then tag=$tsafe; safe=$(( safe + SIZE[$k] ))
    else tag=$task; ask=$(( ask + SIZE[$k] )); fi
    printf '  %s  %s  %s%s%s %9s\n' "$tag" "${PNAME[$k]}" "$c_cyn" "$(bar "${SIZE[$k]}" "$max" "$w")" "$c_reset" \
      "$( [ "${SIZE[$k]}" -gt 1 ] && hkb "${SIZE[$k]}" || echo '?' )"
  done
  say ""
  say "  $tsafe  $(hkb "$safe"), regenerable, runs by itself with --yes" "  $tsafe  $(hkb "$safe")。再生成できるもの。--yes なら自動で実行します"
  say "  $task  up to $(hkb "$ask"), always your choice, item by item where that helps" "  $task  最大 $(hkb "$ask")。必ず確認し、必要なものは 1 件ずつ選べます"
  if [ "${#none[@]}" -gt 0 ]; then
    sep=$(L ', ' '、'); list=$(printf "%s$sep" "${none[@]}"); list=${list%"$sep"}
    note "nothing to free: $list" "空けるものなし: $list"
  fi
  note "measured in $(clock $(( SECONDS - T0 )))" "計測時間 $(clock $(( SECONDS - T0 )))"
}

# ================================================================
say "${c_bold}wsl-cleaner${c_reset} — WSL2 disk reclaimer" "${c_bold}wsl-cleaner${c_reset} — WSL2 のディスク容量を空けます"
[ "$DRY_RUN" -eq 1 ] && warn "DRY-RUN: nothing will be deleted." "DRY-RUN: 何も削除しません。"
say "Scan roots: ${SCAN_ROOTS[*]}" "探す場所: ${SCAN_ROOTS[*]}"
START_USED_KB=$(disk_used_kb)
say "$(L Start: 開始時:) $(disk_line)"
say ""
LIVE_WAS=$LIVE; HOST_PID=
measure
overview

# ================================================================
# Clean, category by category
# ================================================================
WIDE=1; [ "$LIVE" -eq 1 ] && [ "$(term_cols)" -lt $(( NAMEW + 40 )) ] && WIDE=0   # room for the bars?
TODO=()
for k in "${KEYS[@]}"; do worth "$k" && TODO+=("$k"); done

i=0
for k in "${TODO[@]}"; do
  size=""; [ "${SIZE[$k]}" -gt 1 ] && size=" · $(hkb "${SIZE[$k]}")"
  printf '\n%s== [%d/%d] %s%s ==%s  %s%s%s\n' "$c_bold$c_cyn" $(( i + 1 )) "${#TODO[@]}" "${NAME[$k]}" "$size" "$c_reset" \
    "$c_cyn" "$( [ "$WIDE" -eq 1 ] && bar "$i" "${#TODO[@]}" 12 )" "$c_reset"
  note "${DESC[$k]}"
  taskbar $(( i * 100 / ${#TODO[@]} ))
  i=$(( i + 1 )); RAN=0; t=$SECONDS
  if [ "${WHERE[$k]}" = docker ]; then before=$(docker_used_kb); else before=$(disk_used_kb); fi
  "run_$k"
  GOAL_KB=0; STEPS=0
  TOOK[$k]=$(( SECONDS - t ))
  if [ "$DRY_RUN" -eq 1 ]; then RESULT[$k]=preview
  elif [ "$RAN" -eq 0 ]; then RESULT[$k]=skipped
  else
    RESULT[$k]=ran
    if [ "${WHERE[$k]}" = docker ]; then FREED[$k]=$(( before - $(docker_used_kb) )); else FREED[$k]=$(( before - $(disk_used_kb) )); fi
    # usage can rise if something was built meanwhile
    [ "${FREED[$k]}" -gt 0 ] || FREED[$k]=0
  fi
done
taskbar

# ================================================================
# One-time settings
# ================================================================
# ext4 keeps 5% for root by default, which is tens of GiB on a large disk.
if [ "$DRY_RUN" -eq 0 ] && has_tty && [ "$(findmnt -n -o FSTYPE / 2>/dev/null)" = ext4 ] && have tune2fs && sudo -n true 2>/dev/null; then
  ROOT_DEV=$(findmnt -n -o SOURCE /)
  read -r RESV BLOCKS < <(sudo tune2fs -l "$ROOT_DEV" 2>/dev/null | awk -F: '
    /^Reserved block count/ { r = $2 + 0 } /^Block count/ { b = $2 + 0 } END { print r + 0, b + 0 }')
  if [ "${BLOCKS:-0}" -gt 0 ] && [ $(( RESV * 100 / BLOCKS )) -ge 2 ]; then
    hdr "Setting: ext4 reserved blocks" "設定: ext4 の予約領域"
    note "$ROOT_DEV keeps $(( RESV * 100 / BLOCKS ))% for root. Lowering it raises the free space inside WSL, not on Windows." \
      "$ROOT_DEV は $(( RESV * 100 / BLOCKS ))% を root 用に確保しています。下げると WSL の中の空きが増えます（Windows の空きは変わりません）。"
    confirm "Lower it to 1% (tune2fs -m 1)" ask "1% に下げますか？（tune2fs -m 1）" && run_cmd sudo tune2fs -m 1 "$ROOT_DEV"
  fi
fi

CARGO_CFG="$HOME/.cargo/config.toml"
SHARED_TARGET="$HOME/.cache/cargo-target"
if [ -d "$HOME/.cargo" ] && ! grep -qs 'target-dir' "$CARGO_CFG" && [ -z "${CARGO_TARGET_DIR:-}" ]; then
  hdr "Setting: one shared Cargo target dir" "設定: Cargo の target を 1 か所にまとめる"
  note "Projects then share compiled dependencies. This script cleans that folder like any other target/." \
    "コンパイル済みの依存関係をプロジェクトどうしで共有します。このスクリプトは、ほかの target/ と同じようにそこも掃除します。"
  if confirm "Point all Rust builds at $SHARED_TARGET" ask "Rust のビルド先をすべて $SHARED_TARGET にしますか？"; then
    if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] append [build] target-dir to $CARGO_CFG" "[dry-run] $CARGO_CFG に [build] target-dir を追記します"
    else
      mkdir -p "$SHARED_TARGET"
      printf '\n[build]\ntarget-dir = "%s"\n' "$SHARED_TARGET" >> "$CARGO_CFG"
      ok "configured $CARGO_CFG (target-dir=$SHARED_TARGET)" "$CARGO_CFG を設定しました (target-dir=$SHARED_TARGET)"
    fi
  fi
fi

# ================================================================
# Summary
# ================================================================
hdr "Done" "完了"
wsl_kb=0; docker_kb=0; max=1; ran=0
for k in "${TODO[@]}"; do
  [ "${FREED[$k]}" -gt "$max" ] && max=${FREED[$k]}
  if [ "${WHERE[$k]}" = docker ]; then docker_kb=$(( docker_kb + FREED[$k] )); else wsl_kb=$(( wsl_kb + FREED[$k] )); fi
  [ "${RESULT[$k]}" = ran ] && ran=$(( ran + 1 ))
done
for k in "${TODO[@]}"; do
  case "${RESULT[$k]}" in
    ran) size=$(hkb "${FREED[$k]}"); [ "${WHERE[$k]}" = - ] && size=ok
         printf '  %s✔%s %s  %s%s%s %9s  %s%s%s\n' "$c_grn" "$c_reset" "${PNAME[$k]}" "$c_grn" "$( [ "$WIDE" -eq 1 ] && bar "${FREED[$k]}" "$max" 16 )" "$c_reset" \
           "$size" "$c_dim" "$(clock "${TOOK[$k]}")" "$c_reset" ;;
    preview) printf '  %s· %s  %s%s\n' "$c_dim" "${PNAME[$k]}" "$(L preview 表示のみ)" "$c_reset" ;;
    *)   printf '  %s· %s  %s%s\n' "$c_dim" "${PNAME[$k]}" "$(L skipped 飛ばした)" "$c_reset" ;;
  esac
done
note "$ran of ${#TODO[@]} done in $(clock $(( SECONDS - T0 )))" "${#TODO[@]} 件のうち $ran 件を実行（$(clock $(( SECONDS - T0 )))）"

total_kb=$(( wsl_kb + docker_kb )); goal_kb=$(( GOAL_GB * 1024 * 1024 ))
pct=$(( goal_kb > 0 ? total_kb * 100 / goal_kb : 0 ))
say ""
used="$(hkb "$START_USED_KB")  ->  $(hkb "$(disk_used_kb)")"
here="$c_grn$(hkb "$wsl_kb")$c_reset"; there="$c_grn$(hkb "$docker_kb")$c_reset"
say "  used: $used   (freed $here here, $there in Docker's disk)" "  使用量: $used   （空いた量: ここ ${here}、Docker のディスク ${there}）"
if [ "$DRY_RUN" -eq 1 ]; then
  draw_bar 0 "$(L "(dry-run: nothing was deleted)" "（dry-run のため、何も削除していません）")"
else
  draw_bar "$pct" "$(L "toward ${GOAL_GB} GiB goal" "目標の ${GOAL_GB} GiB まで")"
  [ "$pct" -ge 100 ] && say "  ${c_grn}Goal reached — nice cleanup!${c_reset}" "  ${c_grn}目標を達成しました。${c_reset}"
fi

# ---------------- what is left to do on Windows ----------------
hdr "Next: shrink the .vhdx on Windows" "次の手順: Windows で .vhdx を縮める"
spin searching "$(L Asking 問い合わせ中)" "Windows" wait_host "$HOST_PID"
distro="${WSL_DISTRO_NAME:-$(L "<DistroName>" "<ディストリビューション名>")}"
used_b=$(( $(disk_used_kb) * 1024 ))
while IFS=$'\t' read -r name bytes path; do
  case "$bytes" in ''|*[!0-9]*) continue ;; esac
  if [ "$name" = "$distro" ]; then
    gap=$(( (bytes - used_b) / 1024 )); [ "$gap" -gt 0 ] || gap=0
    size=$(hkb $(( bytes / 1024 ))); inside=$(hkb $(( used_b / 1024 ))); gap=$(hkb "$gap")
    printf '  %-16s %s%s%s  %s\n' "$name" "$c_cyn" "$(bar $(( used_b / 1024 )) $(( bytes / 1024 )) 24)" "$c_reset" \
      "$(L "$size on Windows, $inside used inside" "Windows 上 ${size}、中の使用量 $inside")"
    say "  Compacting should give back about ${c_grn}$gap${c_reset}." "  圧縮すると、約 ${c_grn}$gap${c_reset} 戻る見込みです。"
  elif [ "$name" = docker ]; then
    size=$(hkb $(( bytes / 1024 )))
    printf '  %-16s %s\n' "Docker" "$(L "$size on Windows" "Windows 上 $size")"; docker_vhd=$path
  fi
done < "$WORK/host"
say ""
para "Freeing space here does not shrink the file on Windows. Save your work, then in PowerShell on Windows (this stops every WSL distro and Docker):" \
  "ここで容量を空けても、Windows 上のファイルは縮みません。作業を保存してから、Windows の PowerShell で次を実行してください（すべての WSL と Docker が止まります）:"
say ""
say "    wsl --shutdown"
if has_compact; then
  say "    wsl --manage $distro --compact      # trims and compacts" "    wsl --manage $distro --compact      # 解放と圧縮をまとめて行う"
else
  say "    Optimize-VHD -Path \"<path of ext4.vhdx>\" -Mode Full      # admin, needs Hyper-V" \
    "    Optimize-VHD -Path \"<ext4.vhdx のパス>\" -Mode Full      # 管理者で実行。Hyper-V が必要"
  note "  After 'wsl --update' to 2.9.8 or later: wsl --manage $distro --compact" "  'wsl --update' で 2.9.8 以降にした場合: wsl --manage $distro --compact"
fi
if [ "${docker_kb}" -gt 0 ] || [ -n "${docker_vhd:-}" ]; then
  say ""
  para "Docker Desktop keeps its data in a separate file. Quit Docker Desktop first, then as admin:" \
    "Docker Desktop のデータは別のファイルにあります。Docker Desktop を終了してから、管理者で実行してください:"
  say "    Optimize-VHD -Path \"${docker_vhd:-$(L "<path of docker_data.vhdx>" "<docker_data.vhdx のパス>")}\" -Mode Full"
fi
say ""
note "Compacting moves blocks inside the file, so it writes to the SSD. Do it after a large cleanup rather than on a schedule." \
  "圧縮はファイルの中のブロックを移動するため、SSD への書き込みが発生します。定期的にではなく、大きく掃除したあとに行ってください。"

# The rest happens on Windows. Offer to open that script, never by itself.
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -x "$SELF_DIR/windows/run-from-wsl.sh" ] && [ -n "$POWERSHELL" ]; then
  hdr "Windows side" "Windows 側の掃除"
  if [ "$DRY_RUN" -eq 1 ]; then
    note "Preview it with: windows/run-from-wsl.sh --dry-run" "内容の確認: windows/run-from-wsl.sh --dry-run"
  else
    note "windows/CDriveCleaner.ps1 cleans the Windows drives and does the compacting. It opens in its own window and asks before every step." \
      "windows/CDriveCleaner.ps1 は Windows のドライブを掃除し、圧縮も行います。別のウィンドウで開き、手順ごとに確認します。"
    confirm "Open it now (Windows asks for administrator rights)" ask "今すぐ開きますか？（Windows が管理者権限を確認します）" \
      && "$SELF_DIR/windows/run-from-wsl.sh" --lang "${CHOSEN_LANG:-auto}"
  fi
fi
true   # a question answered with no is not an error
