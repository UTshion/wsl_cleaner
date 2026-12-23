#!/usr/bin/env bash
#
# wsl-cleaner.sh — Reclaim disk space on a WSL2 Linux distro (interactive, category-confirmed)
#
# Frees regenerable build artifacts and package/tooling caches, tidies system
# areas, then trims freed blocks so the Windows .vhdx can be compacted.
#
# Design goals:
#   - Safe by default: every category asks y/N before touching anything.
#   - Portable: no hardcoded project paths; discovers work under $HOME (and any
#     extra roots you pass via WSL_CLEANER_ROOTS). Runs on any WSL2 distro.
#   - Idempotent: re-running is safe; missing targets are skipped.
#   - Transparent: --dry-run shows exactly what would run, deletes nothing.
#
# Usage:
#   ./wsl-cleaner.sh                 # interactive, category-by-category
#   ./wsl-cleaner.sh --dry-run       # preview only (no deletion)
#   ./wsl-cleaner.sh --yes           # auto-run "safe" tiers; still prompts for the rest
#   ./wsl-cleaner.sh --include-cuda  # also offer to remove a system CUDA toolkit
#   ./wsl-cleaner.sh --help
#
# Environment overrides:
#   WSL_CLEANER_ROOTS="/path/a:/path/b"   # extra dirs to scan for projects
#                                         # (default: $HOME)
#   WSL_CLEANER_KEEP_LOCALES="en ja C"    # locale prefixes to keep (default: en C)
#
# NOTE: This only increases FREE space inside the guest. To actually shrink the
#       Windows .vhdx you must run the host-side steps printed at the end
#       (fstrim -> wsl --shutdown -> compact / set-sparse).
#
# License: MIT. See LICENSE.
#
set -uo pipefail

# ---------- options ----------
DRY_RUN=0
ASSUME_YES=0
INCLUDE_CUDA=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --yes|-y)  ASSUME_YES=1 ;;
    --include-cuda) INCLUDE_CUDA=1 ;;
    -h|--help)
      grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

# ---------- config (overridable via env) ----------
# Roots to scan for regenerable project artifacts. Colon-separated. Default: $HOME.
IFS=':' read -r -a SCAN_ROOTS <<< "${WSL_CLEANER_ROOTS:-$HOME}"
# Locale prefixes to keep when pruning /usr/share/locale.
read -r -a KEEP_LOCALES <<< "${WSL_CLEANER_KEEP_LOCALES:-en C}"
# Max depth when searching for project artifact dirs.
FIND_DEPTH=7
# Reclaim goal in GiB — the progress bar hits 100% at this much freed.
# "A good result fills the bar." Override with WSL_CLEANER_GOAL_GB.
GOAL_GB="${WSL_CLEANER_GOAL_GB:-20}"
# Directory basenames to never descend into (tool internals, caches, VCS, mounts).
# These hold vendored node_modules / venvs that belong to installed tools, not
# your projects — deleting them breaks the tool. Override with WSL_CLEANER_EXCLUDE.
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
say()  { printf '%s\n' "$*"; }
hdr()  { printf '\n%s== %s ==%s\n' "$c_bold$c_cyn" "$*" "$c_reset"; }
ok()   { printf '  %s[ok]%s %s\n'   "$c_grn" "$c_reset" "$*"; }
skip() { printf '  %s[--]%s %s\n'   "$c_dim" "$c_reset" "$*"; }
warn() { printf '  %s[!]%s %s\n'    "$c_ylw" "$c_reset" "$*"; }

have() { command -v "$1" >/dev/null 2>&1; }
disk_line() { df -h / | awk 'NR==2{printf "used %s / free %s (%s)\n",$3,$4,$5}'; }
size_of()   { [ -e "$1" ] && spin searching "Measuring" "$1" du -sh "$1" 2>/dev/null | cut -f1 || echo "-"; }

# Used space on / in KiB (portable via POSIX df -k).
disk_used_kb() { df -k / | awk 'NR==2{print $3}'; }

# Bar and spinner frames follow "smooth", "searching" and "compacting" from
# cli-kit (https://github.com/benjilx/cli-kit, MIT, (c) 2026 Ben Gordon).
BAR_PART=("" "▏" "▎" "▍" "▌" "▋" "▊" "▉")
# shellcheck disable=SC2034  # used by name in spin
SPIN_searching=("●···" "·●··" "··●·" "···●" "···●" "··●·" "·●··" "●···")
# shellcheck disable=SC2034
SPIN_compacting=("░░░░" "░░░░" "▒░░ " "▒░░ " "▒▒  " "▒▒  " "▓░  " "▓░  " "█   " "█   " "█   ")

# The progress line is drawn on fd 3, so it stays visible inside $(...) and
# when a command's own stderr is redirected. Never in pipes, logs or CI.
exec 3>&2
LIVE=0
[ -t 1 ] && [ -t 2 ] && [ -z "${CI:-}" ] && [ "${TERM:-dumb}" != dumb ] && LIVE=1
STEP=0; STEPS=0   # item <STEP> of <STEPS>; the line gets a bar when STEPS > 1

# bar <value> <max> <width> — proportional bar with 1/8-character steps.
bar() {
  local val="$1" max="$2" width="$3" n i=0 out="" rest=""
  [ "$max" -gt 0 ] || max=1
  n=$(( val * width * 8 / max )); [ "$n" -gt $(( width * 8 )) ] && n=$(( width * 8 ))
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

# spin <searching|compacting> <label> <detail> <command...>
# Runs the command (in a subshell) with a progress line once it takes longer
# than 0.3 s. Returns the command's status.
spin() {
  local kind="$1" label="$2" detail="$3"; shift 3
  if [ "$LIVE" -eq 0 ]; then ( "$@" ); return; fi
  local -n frames="SPIN_$kind"
  local pid rc i=0 cols count="" t0=$SECONDS
  # A background job ignores Ctrl+C by default; the command must still get it.
  { trap - INT; "$@"; } 3>&- &
  pid=$!
  while [ "$i" -lt 15 ] && kill -0 "$pid" 2>/dev/null; do i=$(( i + 1 )); sleep 0.02; done
  if kill -0 "$pid" 2>/dev/null; then
    cols=$(stty size <&3 2>/dev/null | cut -d' ' -f2); [ "${cols:-0}" -gt 0 ] || cols=80
    if [ "$STEPS" -gt 1 ]; then
      i=$(( cols - ${#label} - 30 )); [ "$i" -gt 26 ] && i=26; [ "$i" -lt 8 ] && i=8
      count="$c_cyn$(bar $(( STEP - 1 )) "$STEPS" "$i")$c_reset  $STEP/$STEPS"
      detail=$(fit "$detail" $(( cols - ${#label} - i - 2 * ${#STEPS} - 13 )))
    else
      detail=$(fit "$detail" $(( cols - ${#label} - 18 )))
    fi
    i=0
    while kill -0 "$pid" 2>/dev/null; do
      [ "$STEPS" -gt 1 ] || count=$(printf '%d:%02d' $(( (SECONDS - t0) / 60 )) $(( (SECONDS - t0) % 60 )))
      printf '\r\e[2K%s%s%s  %s  %s  %s%s%s' "$c_cyn" "${frames[$(( i % ${#frames[@]} ))]}" "$c_reset" \
        "$label" "$count" "$c_dim" "$detail" "$c_reset" >&3
      i=$(( i + 1 )); sleep 0.1
    done
    printf '\r\e[2K' >&3
  fi
  wait "$pid"; rc=$?
  return "$rc"
}

# Clear the progress line and stop what spin started.
_stop() {
  local j; j=$(jobs -p)
  # shellcheck disable=SC2086
  [ -n "$j" ] && kill $j 2>/dev/null
  [ "$LIVE" -eq 1 ] && printf '\r\e[2K' >&3
  printf '\n'; warn "interrupted."
  exit "$1"
}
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

# Category confirmation. With --yes, "safe" categories auto-run; others always ask.
# usage: confirm_category "title" <safe|ask>
confirm_category() {
  local title="$1" kind="${2:-ask}"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '%s[dry-run]%s %s -> preview only\n' "$c_ylw" "$c_reset" "$title"
    return 0
  fi
  if [ "$ASSUME_YES" -eq 1 ] && [ "$kind" = "safe" ]; then
    printf '%s[--yes]%s %s -> auto\n' "$c_grn" "$c_reset" "$title"
    return 0
  fi
  local ans
  printf '%s?%s Run "%s"? [y/N] ' "$c_ylw" "$c_reset" "$title"
  read -r ans </dev/tty || return 1
  [[ "$ans" =~ ^[Yy]$ ]]
}

rm_path() {
  local p="$1"
  if [ ! -e "$p" ]; then skip "not present: $p"; return; fi
  local sz; sz=$(size_of "$p")
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would remove ($sz): $p"; return; fi
  spin compacting "Removing" "$p" rm -rf -- "$p" && ok "removed ($sz): $p"
}

run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] $*"; return 0; fi
  say "  ${c_dim}\$ $*${c_reset}"
  "$@"
}

# run_quiet <command...> — run_cmd for commands that say nothing until they are
# done: a spinner while they run, then their output.
run_quiet() {
  if [ "$DRY_RUN" -eq 1 ] || [ "$LIVE" -eq 0 ]; then run_cmd "$@"; return; fi
  # sudo may have to ask for the password again; leave it the terminal then
  if [ "$1" = sudo ] && ! sudo -n true 2>/dev/null; then run_cmd "$@"; return; fi
  say "  ${c_dim}\$ $*${c_reset}"
  local out rc
  out=$(spin compacting "Running" "$*" "$@" 2>&1); rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  return "$rc"
}

# find over all scan roots, pruning tool-internal/cache dirs first.
# Usage: find_roots <find-expr...>   e.g. find_roots -type d -name target -prune
find_roots() {
  local r
  # Build a prune clause: ( -name X -o -name Y ... ) -prune -o <user-expr> -print
  local prune=( '(' )
  local first=1 n
  for n in "${PRUNE_NAMES[@]}"; do
    [ "$first" -eq 1 ] && first=0 || prune+=( -o )
    prune+=( -name "$n" )
  done
  prune+=( ')' -prune -o )
  for r in "${SCAN_ROOTS[@]}"; do
    [ -d "$r" ] && find "$r" -maxdepth "$FIND_DEPTH" "${prune[@]}" "$@" -print 2>/dev/null
  done
}

# rm_path for everything in FOUND
rm_found() {
  local p
  STEP=0; STEPS=${#FOUND[@]}
  for p in ${FOUND[@]+"${FOUND[@]}"}; do STEP=$(( STEP + 1 )); rm_path "$p"; done
  STEPS=0
}

# exec, so that stopping the job stops cargo itself. Only through spin (subshell).
cargo_clean() { cd "$1" && exec cargo clean >/dev/null 2>&1; }

# ================================================================
say "${c_bold}wsl-cleaner${c_reset} — WSL2 disk reclaimer"
[ "$DRY_RUN" -eq 1 ] && warn "DRY-RUN: nothing will be deleted."
say "Scan roots: ${SCAN_ROOTS[*]}"
START_USED_KB=$(disk_used_kb)
say "Start: $(disk_line)"

# ================================================================
# 1. Build artifacts (Rust target/, JS build output) — usually the biggest win
# ================================================================
hdr "1. Build artifacts (Rust target/, JS build output)"
say "  ${c_dim}Regenerable via 'cargo build' / your JS build. Often the largest reclaim.${c_reset}"
if confirm_category "Remove build artifacts" safe; then
  # Rust: cargo clean where a sibling Cargo.toml exists (skips vendored copies under node_modules)
  mapfile -t FOUND < <(spin searching "Looking for" "Rust target/" find_roots -type d -name target -prune | grep -v node_modules)
  STEP=0; STEPS=${#FOUND[@]}
  for target_dir in ${FOUND[@]+"${FOUND[@]}"}; do
    STEP=$(( STEP + 1 ))
    proj="$(dirname "$target_dir")"
    [ -f "$proj/Cargo.toml" ] || continue
    sz=$(size_of "$target_dir")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] cargo clean ($sz): $proj"
    elif have cargo; then
      say "  ${c_dim}\$ cargo clean @ $proj ($sz)${c_reset}"
      spin compacting "Cleaning" "$proj" cargo_clean "$proj" && ok "clean: $proj ($sz)"
    else
      rm_path "$target_dir"   # no cargo -> just remove the dir
    fi
  done
  STEPS=0

  # JS framework build/cache output dirs (all regenerable by a rebuild)
  mapfile -t FOUND < <(
    spin searching "Looking for" "JS build output" find_roots -type d \( -name .next -o -name .nuxt -o -name .turbo \
      -o -name .parcel-cache -o -name .svelte-kit \) -prune
  )
  rm_found
else
  skip "skipped"
fi

# ================================================================
# 2. node_modules with a lockfile (reproducible via install)
# ================================================================
hdr "2. node_modules (lockfile present = reproducible)"
say "  ${c_dim}Only dirs whose project has a lockfile; restore with npm ci / pnpm i / bun i.${c_reset}"
if confirm_category "Remove reproducible node_modules" safe; then
  mapfile -t FOUND < <(spin searching "Looking for" "node_modules" find_roots -type d -name node_modules -prune)
  STEP=0; STEPS=${#FOUND[@]}
  for nm in ${FOUND[@]+"${FOUND[@]}"}; do
    STEP=$(( STEP + 1 ))
    proj="$(dirname "$nm")"
    if [ -f "$proj/package.json" ] && \
       { [ -f "$proj/package-lock.json" ] || [ -f "$proj/pnpm-lock.yaml" ] || \
         [ -f "$proj/bun.lockb" ] || [ -f "$proj/bun.lock" ] || [ -f "$proj/yarn.lock" ]; }; then
      rm_path "$nm"
    else
      skip "no lockfile, keeping: $nm"
    fi
  done
  STEPS=0
else
  skip "skipped"
fi

# ================================================================
# 3. Language / package-manager caches (all re-downloadable)
# ================================================================
hdr "3. Package-manager & toolchain caches"
say "  ${c_dim}Global download caches; pruned safely and re-fetched on next use.${c_reset}"
if confirm_category "Prune caches" safe; then
  have cargo && run_quiet cargo cache -a 2>/dev/null || {
    rm_path "$HOME/.cargo/registry/src"
    rm_path "$HOME/.cargo/registry/cache"
  }
  have uv    && run_quiet uv cache prune
  have bun   && run_quiet bun pm cache rm
  have pnpm  && run_quiet pnpm store prune
  have npm   && run_quiet npm cache clean --force
  have go    && run_quiet go clean -cache -modcache
  have pip   && run_quiet pip cache purge
  # Terraform provider caches (terraform init restores them)
  mapfile -t FOUND < <(spin searching "Looking for" ".terraform" find_roots -type d -name .terraform -prune)
  rm_found
else
  skip "skipped"
fi

# ================================================================
# 4. IDE / editor server logs (VS Code / Cursor remote servers)
# ================================================================
hdr "4. IDE remote-server logs"
if confirm_category "Trim old IDE server logs (>2 days)" safe; then
  for base in "$HOME"/.vscode-server/data/logs "$HOME"/.cursor-server/data/logs; do
    if [ -d "$base" ]; then
      if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] remove log dirs >2d under: $base"
      else find "$base" -mindepth 1 -maxdepth 1 -type d -mtime +2 -exec rm -rf {} + 2>/dev/null \
             && ok "trimmed: $base"; fi
    else skip "not present: $base"; fi
  done
else
  skip "skipped"
fi

# ================================================================
# 5. Docker (unused images / build cache) — prunes the Docker VHDX
# ================================================================
hdr "5. Docker (unused images / build cache)"
if have docker && docker info >/dev/null 2>&1; then
  docker system df 2>/dev/null | sed 's/^/  /'
  if confirm_category "docker prune (buildx + system, keeps named volumes)" safe; then
    run_quiet docker buildx prune -af
    run_quiet docker system prune -af   # note: no --volumes, so named data volumes survive
  else skip "skipped"; fi
else
  skip "docker not available"
fi

# ================================================================
# 6. Nix store (optimise + GC), if Nix is installed
# ================================================================
hdr "6. Nix store optimise + GC"
if have nix || have nix-collect-garbage; then
  if confirm_category "nix store optimise + collect-garbage" safe; then
    have nix && run_cmd nix store optimise
    have nix-collect-garbage && run_cmd nix-collect-garbage   # add -d yourself to drop old generations
    rm_path "$HOME/.cache/nix"
  else skip "skipped"; fi
else
  skip "nix not installed"
fi

# ================================================================
# 7. Python virtualenvs (needs confirmation: may be active)
# ================================================================
hdr "7. Python virtualenvs (.venv / venv)"
mapfile -t VENVS < <(spin searching "Looking for" "virtualenvs" find_roots -type d \( -name .venv -o -name venv \) -prune)
if [ "${#VENVS[@]}" -eq 0 ]; then
  skip "none found"
else
  say "  ${c_dim}Restore with: uv sync / pip install -r requirements.txt / poetry install${c_reset}"
  STEP=0; STEPS=${#VENVS[@]}
  for v in "${VENVS[@]}"; do
    STEP=$(( STEP + 1 ))
    proj="$(dirname "$v")"
    lock="no-manifest(regeneration NOT guaranteed)"
    { [ -f "$proj/uv.lock" ] || [ -f "$proj/requirements.txt" ] || \
      [ -f "$proj/pyproject.toml" ] || [ -f "$proj/Pipfile.lock" ]; } && lock="manifest present"
    say "  - $(size_of "$v")  $lock  $v"
  done
  STEPS=0
  if confirm_category "Remove ALL listed virtualenvs" ask; then
    FOUND=("${VENVS[@]}"); rm_found
  else
    skip "skipped (remove individually if you prefer)"
  fi
fi

# ================================================================
# 8. Git maintenance (repack big repos)
# ================================================================
hdr "8. Git repack for large repos"
if have git; then
  # find .git dirs and size their packfiles; offer gc on the largest
  mapfile -t FOUND < <(spin searching "Looking for" "Git repositories" find_roots -type d -name .git -prune)
  mapfile -t BIGREPOS < <(
    STEP=0; STEPS=${#FOUND[@]}
    for g in ${FOUND[@]+"${FOUND[@]}"}; do
      STEP=$(( STEP + 1 ))
      sz=$(spin searching "Measuring" "$g" du -sm "$g" 2>/dev/null | cut -f1)
      [ "${sz:-0}" -ge 100 ] && printf '%s\t%s\n' "$sz" "$(dirname "$g")"
    done | sort -rn | head -10 | cut -f2-
  )
  if [ "${#BIGREPOS[@]}" -eq 0 ]; then
    skip "no repo .git >100MB"
  else
    say "  ${c_dim}Repos with .git >100MB (safe 'git gc'; history is NOT rewritten):${c_reset}"
    for r in "${BIGREPOS[@]}"; do say "  - $(size_of "$r/.git")  $r"; done
    warn "Deep history bloat (large blobs committed then deleted) needs a re-clone"
    warn "or 'git filter-repo' — NOT done here (would rewrite shared history)."
    if confirm_category "git gc --aggressive on the repos above" ask; then
      for r in "${BIGREPOS[@]}"; do run_cmd git -C "$r" gc --aggressive --prune=now; done
    else skip "skipped"; fi
  fi
else
  skip "git not installed"
fi

# ================================================================
# 9. System areas (sudo required)
# ================================================================
hdr "9. System areas (sudo)"
if have sudo; then
  # Prime sudo once so the password is entered a single time, from the terminal.
  # (Reading via </dev/tty avoids the "password typed but sudo failed" problem
  #  when the script's stdin is a pipe or process substitution.)
  if [ "$DRY_RUN" -eq 0 ]; then
    say "  ${c_dim}Authenticating sudo (enter your password once)...${c_reset}"
    if sudo -v </dev/tty; then SUDO_OK=1; else warn "sudo auth failed; skipping system areas."; SUDO_OK=0; fi
  else SUDO_OK=1; fi
else
  SUDO_OK=0
fi

if [ "$SUDO_OK" -eq 1 ]; then
  # systemd journal
  if [ -d /var/log/journal ]; then
    say "  journal: $(sudo journalctl --disk-usage 2>/dev/null || echo '?')"
    if confirm_category "Vacuum journal to 200M" ask; then
      run_cmd sudo journalctl --vacuum-size=200M
    else skip "skipped"; fi
  fi

  # distro package cache (Arch pacman / Debian apt)
  if have pacman; then
    if confirm_category "Clean pacman cache (keep 1 version each)" ask; then
      if have paccache; then run_cmd sudo paccache -rk1
      else warn "paccache missing (install pacman-contrib); using 'pacman -Sc'"
           run_cmd sudo pacman -Sc --noconfirm; fi
      orphans=$(pacman -Qtdq 2>/dev/null || true)
      if [ -n "$orphans" ]; then
        say "  orphans:"; echo "$orphans" | sed 's/^/    /'
        if confirm_category "Remove orphan packages" ask; then
          if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] sudo pacman -Rns \$(pacman -Qtdq)"
          else
            # Pass names as args (do NOT pipe stdin, so sudo keeps the terminal).
            # shellcheck disable=SC2086
            run_cmd sudo pacman -Rns --noconfirm $orphans
          fi
        fi
      fi
    else skip "skipped"; fi
  elif have apt-get; then
    if confirm_category "apt-get clean + autoremove" ask; then
      run_cmd sudo apt-get clean
      run_cmd sudo apt-get autoremove -y
    else skip "skipped"; fi
  fi

  # unused locale catalogs
  if [ -d /usr/share/locale ]; then
    say "  /usr/share/locale: $(sudo du -sh /usr/share/locale 2>/dev/null | cut -f1) (keeping: ${KEEP_LOCALES[*]})"
    if confirm_category "Prune unused locales (keep ${KEEP_LOCALES[*]})" ask; then
      keep_expr=()
      for k in "${KEEP_LOCALES[@]}"; do keep_expr+=( ! -name "${k}*" ); done
      if [ "$DRY_RUN" -eq 1 ]; then
        warn "[dry-run] sudo find /usr/share/locale -mindepth 1 -maxdepth 1 -type d ${keep_expr[*]} -exec rm -rf {} +"
      else
        run_quiet sudo find /usr/share/locale -mindepth 1 -maxdepth 1 -type d "${keep_expr[@]}" -exec rm -rf {} +
      fi
    else skip "skipped"; fi
  fi

  # ext4 root reserved blocks 5% -> 1% (one-time; increases usable free space)
  ROOT_DEV=$(findmnt -n -o SOURCE / 2>/dev/null)
  if [ -n "$ROOT_DEV" ] && [ "$(findmnt -n -o FSTYPE / 2>/dev/null)" = ext4 ]; then
    resv=$(sudo tune2fs -l "$ROOT_DEV" 2>/dev/null | awk -F: '/Reserved block count/{gsub(/ /,"",$2);print $2}')
    say "  root $ROOT_DEV reserved blocks: ${resv:-?} (ext4 default 5% is wasteful on a large WSL disk)"
    warn "One-time change; increases FREE space (does NOT shrink the vhdx by itself). Avoid -m 0."
    if confirm_category "Lower ext4 reserved blocks to 1% (tune2fs -m 1)" ask; then
      run_cmd sudo tune2fs -m 1 "$ROOT_DEV"
    else skip "skipped"; fi
  fi

  # optional: system CUDA toolkit (off unless --include-cuda)
  if [ -d /opt/cuda ] || [ -d /usr/local/cuda ]; then
    CUDA_DIR=$([ -d /opt/cuda ] && echo /opt/cuda || echo /usr/local/cuda)
    if [ "$INCLUDE_CUDA" -eq 1 ]; then
      warn "$CUDA_DIR ($(sudo du -sh "$CUDA_DIR" 2>/dev/null | cut -f1)) — removing loses nvcc etc."
      if confirm_category "Remove system CUDA toolkit ($CUDA_DIR)" ask; then
        if have pacman && pacman -Qo "$CUDA_DIR" >/dev/null 2>&1; then run_cmd sudo pacman -R cuda --noconfirm
        else run_cmd sudo rm -rf "$CUDA_DIR"; fi
      else skip "skipped"; fi
    else
      skip "$CUDA_DIR excluded by default (enable with --include-cuda)"
    fi
  fi
else
  warn "sudo unavailable or auth failed; skipping. Run these yourself if needed:"
  say  "    sudo journalctl --vacuum-size=200M"
  say  "    sudo tune2fs -m 1 \$(findmnt -n -o SOURCE /)"
fi

# ================================================================
# 10. Trim freed blocks (prerequisite for host-side vhdx compaction)
# ================================================================
hdr "10. fstrim (return freed blocks to the host)"
say "Now: $(disk_line)"
if have sudo && have fstrim; then
  if confirm_category "Run fstrim -av" ask; then
    run_quiet sudo fstrim -av
  else skip "skipped (run before compacting the vhdx)"; fi
else
  warn "run manually: sudo fstrim -av"
fi

# ================================================================
# 11. Prevention (optional): shared Cargo target dir
# ================================================================
hdr "11. Prevention: shared Cargo target dir"
CARGO_CFG="$HOME/.cargo/config.toml"
SHARED_TARGET="$HOME/.cache/cargo-target"
if grep -q 'target-dir' "$CARGO_CFG" 2>/dev/null; then
  skip "target-dir already set in $CARGO_CFG"
elif confirm_category "Point all Rust builds at a shared target dir ($SHARED_TARGET)" ask; then
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] append [build] target-dir to $CARGO_CFG"
  else
    mkdir -p "$SHARED_TARGET" "$(dirname "$CARGO_CFG")"
    printf '\n[build]\ntarget-dir = "%s"\n' "$SHARED_TARGET" >> "$CARGO_CFG"
    ok "configured $CARGO_CFG (target-dir=$SHARED_TARGET)"
  fi
else
  skip "skipped"
fi

# ================================================================
# Done + host-side steps
# ================================================================
hdr "Done"
END_USED_KB=$(disk_used_kb)
say "Final: $(disk_line)"

# --- Reclaim summary + progress bar (bar hits 100% at GOAL_GB freed) ---
reclaimed_kb=$(( START_USED_KB - END_USED_KB ))
[ "$reclaimed_kb" -lt 0 ] && reclaimed_kb=0     # guard: usage can rise if you built during the run
goal_kb=$(( GOAL_GB * 1024 * 1024 ))
# percent toward goal, integer, capped 0..100 in draw_bar
pct=$(( goal_kb > 0 ? reclaimed_kb * 100 / goal_kb : 0 ))
# human-readable reclaimed amount
reclaimed_h=$(awk -v k="$reclaimed_kb" 'BEGIN{
  if (k>=1048576) printf "%.1f GiB", k/1048576;
  else if (k>=1024) printf "%.0f MiB", k/1024;
  else printf "%d KiB", k;
}')
start_h=$(awk -v k="$START_USED_KB" 'BEGIN{printf "%.1f GiB", k/1048576}')
end_h=$(awk   -v k="$END_USED_KB"   'BEGIN{printf "%.1f GiB", k/1048576}')

say ""
say "  ${c_bold}Reclaimed this run${c_reset}"
say "  used: ${start_h}  ->  ${end_h}   (freed ${c_grn}${reclaimed_h}${c_reset}, goal ${GOAL_GB} GiB)"
if [ "$DRY_RUN" -eq 1 ]; then
  draw_bar 0 "(dry-run: nothing was deleted)"
else
  draw_bar "$pct" "toward ${GOAL_GB} GiB goal"
  [ "$pct" -ge 100 ] && say "  ${c_grn}Goal reached — nice cleanup!${c_reset}"
fi

cat <<'EOF'

-- Host-side steps (actually shrink the Windows .vhdx) --
Freeing space inside the guest only lowers guest "df used". To return space to
Windows, after the fstrim above, run from Windows (Admin PowerShell):

  wsl --shutdown

  # Preferred (modern WSL): mark the disk sparse so it self-compacts on shutdown
  wsl --manage <DistroName> --set-sparse true
  #   find <DistroName> with:  wsl -l -v

  # Or compact directly (Hyper-V available):
  #   Optimize-VHD -Path "C:\path\to\ext4.vhdx" -Mode Full

  # Or, if Optimize-VHD is unavailable (Home edition): diskpart
  #   diskpart -> select vdisk file="...\ext4.vhdx" -> attach vdisk readonly
  #            -> compact vdisk -> detach vdisk -> exit

Find the vhdx path (PowerShell):
  Get-ChildItem -Recurse $env:LOCALAPPDATA\Packages -Filter *.vhdx |
    Select FullName,@{n='GB';e={[math]::Round($_.Length/1GB,1)}}

Auto-compact on every shutdown — in %UserProfile%\.wslconfig:
  [experimental]
  sparseVhd=true

If you use Docker Desktop's WSL integration, its data lives in a SEPARATE vhdx
(docker_data.vhdx) — compact / set-sparse that one too.
EOF
