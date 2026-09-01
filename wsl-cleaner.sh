#!/usr/bin/env bash
#
# wsl-cleaner.sh — Reclaim disk space on a WSL2 Linux distro
#
# Frees regenerable build artifacts, package/tooling caches and system cruft,
# then trims freed blocks so the Windows .vhdx can be compacted.
#
# Design goals:
#   - Handy: `--yes` runs the whole tier unattended. No babysitting.
#   - Tiered: --level safe|deep|max — you choose how much regeneration cost
#     you are willing to pay. Nothing irreplaceable is ever touched.
#   - Honest: --analyze shows exactly where the bytes are before you decide.
#   - Portable: no hardcoded project paths; runs on any WSL2 distro.
#   - Idempotent: re-running is safe; missing targets are skipped.
#   - Transparent: --dry-run shows exactly what would run, deletes nothing.
#
# Usage:
#   ./wsl-cleaner.sh --analyze            # where did my 169 GB go? (read-only)
#   ./wsl-cleaner.sh                      # interactive, safe tier
#   ./wsl-cleaner.sh -y                   # unattended, safe tier
#   ./wsl-cleaner.sh -y --level deep      # unattended, deep tier (recommended)
#   ./wsl-cleaner.sh -y --level max       # everything incl. model caches + CUDA
#   ./wsl-cleaner.sh --dry-run --level max   # preview the most aggressive run
#   ./wsl-cleaner.sh --help
#
# Tiers:
#   safe  Pure caches and regenerable artifacts, age-pruned (--keep-days).
#         Nothing you use daily is evicted. Cheap to regenerate.
#   deep  Full cache wipes regardless of age, Nix GC of old generations,
#         stale toolchains / IDE server versions, docs+man+locales.
#         Next builds/installs will be slower. Nothing is lost permanently.
#   max   deep + large model caches (HuggingFace/torch) and the CUDA toolkit.
#         These are big re-downloads. Opt in deliberately.
#
# Options:
#   -a, --analyze         Report disk consumers and exit. Deletes nothing.
#   -n, --dry-run         Preview every action without deleting.
#   -y, --yes             Never prompt. Run every module in the active tier.
#   -l, --level LEVEL     safe (default) | deep | max
#   -k, --keep-days N     Age threshold for the safe tier (default: 14)
#       --include-cuda    Also remove a system CUDA toolkit (implied by max)
#       --include-models  Also remove HF/torch model caches (implied by max)
#       --no-sudo         Skip everything that needs root
#       --no-trim         Skip the final fstrim
#       --goal-gb N       Progress bar reaches 100% at N GiB freed (default 20)
#   -h, --help
#
# Environment overrides:
#   WSL_CLEANER_ROOTS="/path/a:/path/b"   # extra dirs to scan for projects
#                                         # (default: $HOME)
#   WSL_CLEANER_KEEP_LOCALES="en ja C"    # locale prefixes to keep (default: en C)
#   WSL_CLEANER_EXCLUDE="dir1 dir2"       # basenames never descended into
#
# NOTE: This only increases FREE space inside the guest. To actually shrink the
#       Windows .vhdx you must run the host-side steps printed at the end
#       (fstrim -> wsl --shutdown -> set-sparse / compact).
#
# License: MIT. See LICENSE.
#
set -uo pipefail

# ---------- options ----------
DRY_RUN=0
ASSUME_YES=0
ANALYZE=0
LEVEL=safe
KEEP_DAYS=14
INCLUDE_CUDA=0
INCLUDE_MODELS=0
USE_SUDO=1
DO_TRIM=1
GOAL_GB="${WSL_CLEANER_GOAL_GB:-20}"

usage() { grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    -a|--analyze)     ANALYZE=1 ;;
    -n|--dry-run)     DRY_RUN=1 ;;
    -y|--yes)         ASSUME_YES=1 ;;
    -l|--level)       LEVEL="${2:-}"; shift ;;
    --level=*)        LEVEL="${1#*=}" ;;
    -k|--keep-days)   KEEP_DAYS="${2:-}"; shift ;;
    --keep-days=*)    KEEP_DAYS="${1#*=}" ;;
    --include-cuda)   INCLUDE_CUDA=1 ;;
    --include-models) INCLUDE_MODELS=1 ;;
    --no-sudo)        USE_SUDO=0 ;;
    --no-trim)        DO_TRIM=0 ;;
    --goal-gb)        GOAL_GB="${2:-}"; shift ;;
    --goal-gb=*)      GOAL_GB="${1#*=}" ;;
    -h|--help)        usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; echo "Try --help" >&2; exit 2 ;;
  esac
  shift
done

case "$LEVEL" in
  safe) LEVEL_N=1 ;;
  deep) LEVEL_N=2 ;;
  max)  LEVEL_N=3; INCLUDE_CUDA=1; INCLUDE_MODELS=1 ;;
  *) echo "Invalid --level: $LEVEL (expected safe|deep|max)" >&2; exit 2 ;;
esac
case "$KEEP_DAYS" in ''|*[!0-9]*) echo "--keep-days must be a number" >&2; exit 2 ;; esac
case "$GOAL_GB"  in ''|*[!0-9]*) echo "--goal-gb must be a number"   >&2; exit 2 ;; esac

# ---------- config (overridable via env) ----------
IFS=':' read -r -a SCAN_ROOTS <<< "${WSL_CLEANER_ROOTS:-$HOME}"
read -r -a KEEP_LOCALES <<< "${WSL_CLEANER_KEEP_LOCALES:-en C}"
FIND_DEPTH=8
# Directory basenames never descended into when hunting for project artifacts.
# These hold vendored node_modules / venvs belonging to installed tools, not
# your projects — deleting them breaks the tool. Global caches under .cache are
# handled explicitly by dedicated modules below, not by this scan.
IFS=' ' read -r -a PRUNE_NAMES <<< "${WSL_CLEANER_EXCLUDE:-\
.cache .bun .cargo .rustup .npm .pnpm-store .local .config .vscode-server \
.cursor-server .cursor .vscode .nvm .rye .tenv .m2 .gradle .ollama \
.git-credential-cache Trash snap .steam .wine .nix-profile nix}"

# ---------- display helpers ----------
if [ -t 1 ]; then
  c_reset=$'\e[0m'; c_bold=$'\e[1m'; c_grn=$'\e[32m'; c_ylw=$'\e[33m'
  c_cyn=$'\e[36m'; c_dim=$'\e[2m'; c_red=$'\e[31m'; c_mag=$'\e[35m'
else
  c_reset=; c_bold=; c_grn=; c_ylw=; c_cyn=; c_dim=; c_red=; c_mag=
fi
say()  { printf '%s\n' "$*"; }
hdr()  { printf '\n%s== %s ==%s\n' "$c_bold$c_cyn" "$*" "$c_reset"; }
ok()   { printf '  %s[ok]%s %s\n'   "$c_grn" "$c_reset" "$*"; }
skip() { printf '  %s[--]%s %s\n'   "$c_dim" "$c_reset" "$*"; }
warn() { printf '  %s[!]%s %s\n'    "$c_ylw" "$c_reset" "$*"; }
note() { printf '  %s%s%s\n'        "$c_dim" "$*" "$c_reset"; }

have() { command -v "$1" >/dev/null 2>&1; }
disk_line()    { df -h / | awk 'NR==2{printf "used %s / free %s (%s)\n",$3,$4,$5}'; }
disk_used_kb() { df -k / | awk 'NR==2{print $3}'; }
size_of()      { [ -e "$1" ] && du -sh "$1" 2>/dev/null | cut -f1 || echo "-"; }
size_mb()      { [ -e "$1" ] && du -smx "$1" 2>/dev/null | cut -f1 || echo 0; }

human_kb() {
  awk -v k="${1:-0}" 'BEGIN{
    if (k>=1048576) printf "%.1f GiB", k/1048576;
    else if (k>=1024) printf "%.0f MiB", k/1024;
    else printf "%d KiB", k;
  }'
}

draw_bar() {
  local pct="$1" label="${2:-}" width=32 filled i bar=""
  [ "$pct" -lt 0 ] && pct=0
  [ "$pct" -gt 100 ] && pct=100
  filled=$(( pct * width / 100 ))
  for ((i=0; i<width; i++)); do
    if [ "$i" -lt "$filled" ]; then bar+="█"; else bar+="░"; fi
  done
  local col="$c_grn"
  [ "$pct" -lt 67 ] && col="$c_ylw"
  [ "$pct" -lt 34 ] && col="$c_red"
  printf '  %s%s%s %3d%%  %s\n' "$col" "$bar" "$c_reset" "$pct" "$label"
}

# ---------- module bookkeeping ----------
declare -a REPORT_NAMES=() REPORT_KB=()
MODULE_NAME=""; MODULE_START_KB=0; MODULE_ACTIVE=0; SECTION_N=0

# section <title> — print an auto-numbered header. Use when a module needs to
# print findings before asking, then calls ask_run.
section() {
  SECTION_N=$(( SECTION_N + 1 ))
  printf '\n%s== %d. %s ==%s\n' "$c_bold$c_cyn" "$SECTION_N" "$*" "$c_reset"
}

# ask_run <title> — confirm and start measuring. Prints no header.
# Returns 0 if the module should run, 1 to skip it.
ask_run() {
  MODULE_ACTIVE=0
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '  %s[dry-run]%s preview only\n' "$c_ylw" "$c_reset"
  elif [ "$ASSUME_YES" -eq 0 ]; then
    local ans
    printf '  %s?%s Run "%s"? [Y/n] ' "$c_ylw" "$c_reset" "$1"
    read -r ans </dev/tty || return 1
    [[ "$ans" =~ ^[Nn]$ ]] && { skip "skipped"; return 1; }
  fi
  MODULE_NAME="$1"
  MODULE_START_KB=$(disk_used_kb)
  MODULE_ACTIVE=1
  return 0
}

# begin_module <title> <min-level 1|2|3> — section + tier gate + confirm.
begin_module() {
  local title="$1" min_level="${2:-1}"
  section "$title"
  if [ "$LEVEL_N" -lt "$min_level" ]; then
    local need=safe
    [ "$min_level" -eq 2 ] && need=deep
    [ "$min_level" -eq 3 ] && need=max
    skip "requires --level $need (current: $LEVEL)"
    MODULE_ACTIVE=0
    return 1
  fi
  ask_run "$title"
}

end_module() {
  [ "$MODULE_ACTIVE" -eq 1 ] || return 0
  local freed=$(( MODULE_START_KB - $(disk_used_kb) ))
  [ "$freed" -lt 0 ] && freed=0
  REPORT_NAMES+=( "$MODULE_NAME" )
  REPORT_KB+=( "$freed" )
  [ "$freed" -gt 0 ] && ok "freed $(human_kb "$freed")"
  MODULE_ACTIVE=0
}

rm_path() {
  local p="$1"
  [ -e "$p" ] || { skip "not present: $p"; return; }
  local sz; sz=$(size_of "$p")
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would remove ($sz): $p"; return; fi
  rm -rf -- "$p" && ok "removed ($sz): $p"
}

# Remove every direct child of a dir. Cheaper output than one line per child.
rm_contents() {
  local p="$1"
  [ -d "$p" ] || { skip "not present: $p"; return; }
  local sz; sz=$(size_of "$p")
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] would empty ($sz): $p"; return; fi
  find "$p" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null
  ok "emptied ($sz): $p"
}

# Remove entries under a dir not accessed/modified for N days.
# prune_old <dir> <days> [mindepth] [maxdepth]
prune_old() {
  local p="$1" days="$2" mind="${3:-1}" maxd="${4:-1}"
  [ -d "$p" ] || { skip "not present: $p"; return; }
  if [ "$DRY_RUN" -eq 1 ]; then
    local n; n=$(find "$p" -mindepth "$mind" -maxdepth "$maxd" -mtime "+$days" 2>/dev/null | wc -l)
    warn "[dry-run] would remove $n entries older than ${days}d under: $p"
    return
  fi
  find "$p" -mindepth "$mind" -maxdepth "$maxd" -mtime "+$days" \
    -exec rm -rf -- {} + 2>/dev/null
  ok "pruned >${days}d: $p ($(size_of "$p") left)"
}

run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] $*"; return 0; fi
  say "  ${c_dim}\$ $*${c_reset}"
  "$@"
}

# find over all scan roots, pruning tool-internal dirs first.
find_roots() {
  local r prune=( '(' ) first=1 n
  for n in "${PRUNE_NAMES[@]}"; do
    [ "$first" -eq 1 ] && first=0 || prune+=( -o )
    prune+=( -name "$n" )
  done
  prune+=( ')' -prune -o )
  for r in "${SCAN_ROOTS[@]}"; do
    [ -d "$r" ] && find "$r" -maxdepth "$FIND_DEPTH" "${prune[@]}" "$@" -print 2>/dev/null
  done
}

# ================================================================
# Analysis — where are the bytes?
# ================================================================
analyze() {
  hdr "Disk map"
  say "  ${c_dim}Scanning (this takes a moment on a large disk)...${c_reset}"

  local tmp; tmp=$(mktemp)
  {
    # Top-level of / (stay on one filesystem: skip /mnt/c etc.)
    du -x -d1 -k / 2>/dev/null | while read -r kb path; do
      [ "$path" = "/" ] && continue
      printf '%s\t%s\n' "$kb" "$path"
    done
    # Second level of $HOME so the real hogs surface
    du -x -d1 -k "$HOME" 2>/dev/null | while read -r kb path; do
      [ "$path" = "$HOME" ] && continue
      printf '%s\t%s\n' "$kb" "$path"
    done
    du -x -d1 -k "$HOME/.cache" 2>/dev/null | while read -r kb path; do
      [ "$path" = "$HOME/.cache" ] && continue
      printf '%s\t%s\n' "$kb" "$path"
    done
  } | sort -rn > "$tmp"

  say ""
  say "  ${c_bold}Largest consumers${c_reset} ${c_dim}(nested paths shown alongside their parent)${c_reset}"
  local kb path shown=0
  while IFS=$'\t' read -r kb path; do
    [ "${kb:-0}" -ge 262144 ] || continue     # >= 256 MiB
    printf '  %10s  %s\n' "$(human_kb "$kb")" "$path"
    shown=$((shown+1))
    [ "$shown" -ge 30 ] && break
  done < "$tmp"
  rm -f "$tmp"

  say ""
  say "  ${c_bold}Reclaimable by this script${c_reset}"
  local total=0 kb2
  reclaim_row() {
    local label="$1" tier="$2"; shift 2
    local sum=0 p
    for p in "$@"; do
      [ -e "$p" ] || continue
      kb2=$(du -sxk "$p" 2>/dev/null | cut -f1)
      sum=$(( sum + ${kb2:-0} ))
    done
    [ "$sum" -gt 0 ] || return
    total=$(( total + sum ))
    printf '  %10s  %s%-5s%s  %s\n' "$(human_kb "$sum")" "$c_mag" "$tier" "$c_reset" "$label"
  }
  reclaim_row "Rust shared target dir"     safe "$HOME/.cache/cargo-target"
  reclaim_row "uv (Python) cache"          safe "$HOME/.cache/uv"
  reclaim_row "Bun install cache"          safe "$HOME/.bun/install/cache"
  reclaim_row "Go build+module cache"      safe "$(go env GOCACHE 2>/dev/null)" "$(go env GOMODCACHE 2>/dev/null)"
  reclaim_row "misc ~/.cache subdirs"      safe "$HOME/.cache/chromium" "$HOME/.cache/google-chrome" \
                                                "$HOME/.cache/typescript" "$HOME/.cache/prisma" \
                                                "$HOME/.cache/ms-playwright" "$HOME/.cache/puppeteer" \
                                                "$HOME/.cache/tldr" "$HOME/.cache/mesa_shader_cache"
  reclaim_row "Nix store*"                 deep "/nix/store"
  reclaim_row "IDE remote servers"         deep "$HOME/.cursor-server" "$HOME/.vscode-server"
  reclaim_row "distro package cache"       deep "/var/cache/pacman/pkg" "/var/cache/apt/archives" "/var/cache/dnf"
  reclaim_row "docs + man pages"           deep "/usr/share/doc" "/usr/share/man"
  reclaim_row "systemd journal"            deep "/var/log/journal"
  reclaim_row "HuggingFace/torch models"   max  "$HOME/.cache/huggingface" "$HOME/.cache/torch"
  reclaim_row "CUDA toolkit"               max  "/opt/cuda" "/usr/local/cuda"
  say "  ${c_dim}------------------------------------------------${c_reset}"
  printf '  %10s  %s\n' "$(human_kb "$total")" "${c_bold}total candidate${c_reset}"
  [ -d /nix/store ] && note "* Nix shows total store size; GC reclaims only unreferenced paths (typically 30-60%)."

  say ""
  say "  ${c_bold}Large data this script will NOT touch${c_reset} ${c_dim}(yours to judge)${c_reset}"
  local d found=0
  for d in "$HOME"/* ; do
    [ -d "$d" ] || continue
    case "$(basename "$d")" in .*) continue ;; esac
    kb2=$(du -sxk "$d" 2>/dev/null | cut -f1)
    [ "${kb2:-0}" -ge 2097152 ] || continue   # >= 2 GiB
    printf '  %10s  %s\n' "$(human_kb "$kb2")" "$d"
    found=1
  done
  [ "$found" -eq 0 ] && note "none over 2 GiB"
}

# ================================================================
# Preflight
# ================================================================
say "${c_bold}wsl-cleaner${c_reset} — WSL2 disk reclaimer  ${c_dim}(level: ${LEVEL}, keep-days: ${KEEP_DAYS})${c_reset}"
[ "$DRY_RUN" -eq 1 ]    && warn "DRY-RUN: nothing will be deleted."
[ "$ASSUME_YES" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] && warn "--yes: every module in this tier runs without asking."
say "Scan roots: ${SCAN_ROOTS[*]}"
say "Start: $(disk_line)"

if [ "$ANALYZE" -eq 1 ]; then
  analyze
  say ""
  note "Read-only run. Re-run without --analyze to reclaim, e.g.:"
  note "  $0 -y --level deep"
  exit 0
fi

START_USED_KB=$(disk_used_kb)

# Prime sudo once, up front, so no module stalls waiting for a password.
SUDO_OK=0
if [ "$USE_SUDO" -eq 1 ] && have sudo; then
  if [ "$DRY_RUN" -eq 1 ]; then
    SUDO_OK=1
  elif sudo -n true 2>/dev/null; then
    SUDO_OK=1
  else
    say ""
    say "  ${c_dim}Authenticating sudo once up front (system modules need it)...${c_reset}"
    if sudo -v </dev/tty 2>/dev/null; then SUDO_OK=1
    else warn "sudo auth failed — system modules will be skipped."; fi
  fi
fi
# Keep the sudo timestamp warm for the whole run.
SUDO_KEEPALIVE_PID=""
if [ "$SUDO_OK" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
  ( while true; do sudo -n true 2>/dev/null; sleep 50; done ) &
  SUDO_KEEPALIVE_PID=$!
  # shellcheck disable=SC2064
  trap "kill $SUDO_KEEPALIVE_PID 2>/dev/null" EXIT INT TERM
fi
sudo_ok() { [ "$SUDO_OK" -eq 1 ]; }

# ================================================================
# 1. Rust shared target dir — usually the single biggest win
# ================================================================
if begin_module "Rust shared target dir (~/.cache/cargo-target)" 1; then
  SHARED_TARGET="${CARGO_TARGET_DIR:-$HOME/.cache/cargo-target}"
  if [ -d "$SHARED_TARGET" ]; then
    note "current size: $(size_of "$SHARED_TARGET") — 100% regenerable by 'cargo build'"
    if [ "$LEVEL_N" -ge 2 ]; then
      note "deep tier: wiping the whole dir (next build is a full rebuild)"
      rm_contents "$SHARED_TARGET"
    else
      # Incremental data is pure cache and by far the cheapest thing to drop.
      for sub in debug release; do
        rm_path "$SHARED_TARGET/$sub/incremental"
      done
      rm_path "$SHARED_TARGET/debug/examples"
      # Stale compilation units: cargo re-creates whatever it still needs.
      for sub in debug/deps debug/build release/deps release/build; do
        [ -d "$SHARED_TARGET/$sub" ] && prune_old "$SHARED_TARGET/$sub" "$KEEP_DAYS" 1 1
      done
      note "safe tier kept artifacts newer than ${KEEP_DAYS}d — use --level deep to wipe all"
    fi
  else
    skip "not present: $SHARED_TARGET"
  fi
  end_module
fi

# ================================================================
# 2. Per-project build artifacts
# ================================================================
if begin_module "Per-project build artifacts (target/, .next, .turbo, ...)" 1; then
  note "Regenerable by a rebuild."
  while IFS= read -r target_dir; do
    proj="$(dirname "$target_dir")"
    [ -f "$proj/Cargo.toml" ] || continue
    sz=$(size_of "$target_dir")
    if [ "$DRY_RUN" -eq 1 ]; then
      warn "[dry-run] cargo clean ($sz): $proj"
    elif have cargo; then
      say "  ${c_dim}\$ cargo clean @ $proj ($sz)${c_reset}"
      ( cd "$proj" && cargo clean >/dev/null 2>&1 ) && ok "clean: $proj ($sz)"
    else
      rm_path "$target_dir"
    fi
  done < <(find_roots -type d -name target -prune | grep -v node_modules)

  while IFS= read -r d; do rm_path "$d"; done < <(
    find_roots -type d \( -name .next -o -name .nuxt -o -name .turbo \
      -o -name .parcel-cache -o -name .svelte-kit -o -name .angular \
      -o -name .vite -o -name dist-ssr -o -name .output \) -prune
  )
  # Python bytecode + test/type-checker caches: trivially regenerated.
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] remove __pycache__/.pytest_cache/.mypy_cache/.ruff_cache under scan roots"
  else
    while IFS= read -r d; do rm -rf -- "$d" 2>/dev/null; done < <(
      find_roots -type d \( -name __pycache__ -o -name .pytest_cache \
        -o -name .mypy_cache -o -name .ruff_cache -o -name .tox \) -prune
    )
    ok "removed Python bytecode & tool caches"
  fi
  # Terraform providers (terraform init restores them)
  while IFS= read -r tf; do rm_path "$tf"; done < <(find_roots -type d -name .terraform -prune)
  end_module
fi

# ================================================================
# 3. node_modules with a lockfile (reproducible via install)
# ================================================================
if begin_module "node_modules with a lockfile" 1; then
  note "Only dirs whose project has a lockfile; restore with npm ci / pnpm i / bun i."
  found=0
  while IFS= read -r nm; do
    proj="$(dirname "$nm")"
    if [ -f "$proj/package.json" ] && \
       { [ -f "$proj/package-lock.json" ] || [ -f "$proj/pnpm-lock.yaml" ] || \
         [ -f "$proj/bun.lockb" ] || [ -f "$proj/bun.lock" ] || [ -f "$proj/yarn.lock" ]; }; then
      rm_path "$nm"; found=1
    else
      skip "no lockfile, keeping: $nm"
    fi
  done < <(find_roots -type d -name node_modules -prune)
  [ "$found" -eq 0 ] && note "nothing reproducible found"
  end_module
fi

# ================================================================
# 4. Package-manager & toolchain caches
# ================================================================
if begin_module "Package-manager & toolchain caches" 1; then
  note "Global download caches; re-fetched on next use."
  if [ "$LEVEL_N" -ge 2 ]; then
    have uv   && run_cmd uv cache clean
    have bun  && run_cmd bun pm cache rm
    have go   && run_cmd go clean -cache -modcache -fuzzcache
    have pnpm && run_cmd pnpm store prune
    have npm  && run_cmd npm cache clean --force
    have pip  && run_cmd pip cache purge
    have poetry && run_cmd poetry cache clear --all -n .
    rm_path "$HOME/.cargo/registry/src"
    rm_path "$HOME/.cargo/registry/cache"
    rm_path "$HOME/.cargo/git/checkouts"
    rm_path "$HOME/.gradle/caches"
    rm_path "$HOME/.m2/repository"
    rm_path "$HOME/.ivy2/cache"
    rm_path "$HOME/.composer/cache"
    rm_path "$HOME/.gem/cache"
    rm_path "$HOME/.deno/gen"
  else
    have uv   && run_cmd uv cache prune
    have bun  && run_cmd bun pm cache rm
    have pnpm && run_cmd pnpm store prune
    have npm  && run_cmd npm cache clean --force
    have pip  && run_cmd pip cache purge
    # Go has no age-based prune; drop only the build cache, keep modules.
    have go   && run_cmd go clean -cache
    rm_path "$HOME/.cargo/registry/src"
    prune_old "$HOME/.cargo/registry/cache" "$KEEP_DAYS" 1 2
    note "safe tier keeps warm entries — use --level deep for a full wipe"
  fi
  end_module
fi

# ================================================================
# 5. Generic ~/.cache sweep
# ================================================================
if begin_module "Generic ~/.cache sweep" 1; then
  # Everything here is a cache by definition; these are the ones that grow.
  SWEEP=( chromium google-chrome chrome ms-playwright puppeteer typescript
          prisma prisma-nodejs tldr mesa_shader_cache fontconfig thumbnails
          zellij tombi nvim vim gstreamer-1.0 mozilla electron
          claude-cli-nodejs checkpoint-nodejs JetBrains Microsoft
          node-gyp yarn deno bazel sccache go-build pre-commit
          matplotlib glycin starship glow direnv )
  for c in "${SWEEP[@]}"; do
    [ -d "$HOME/.cache/$c" ] || continue
    if [ "$LEVEL_N" -ge 2 ]; then rm_path "$HOME/.cache/$c"
    else prune_old "$HOME/.cache/$c" "$KEEP_DAYS" 1 1; fi
  done
  # Trash & stray temp files.
  rm_contents "$HOME/.local/share/Trash"
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] remove /tmp entries older than ${KEEP_DAYS}d"
  else
    find /tmp -mindepth 1 -maxdepth 1 -mtime "+$KEEP_DAYS" -exec rm -rf -- {} + 2>/dev/null
    ok "pruned /tmp (>${KEEP_DAYS}d)"
  fi
  end_module
fi

# ================================================================
# 6. Nix store (optimise + GC)
# ================================================================
if have nix || have nix-collect-garbage; then
  if begin_module "Nix store optimise + garbage collect" 1; then
    note "current: $(size_of /nix/store)"
    # Hardlink-dedup identical files: always safe, no generations lost.
    if have nix; then run_cmd nix store optimise; fi
    if [ "$LEVEL_N" -ge 2 ]; then
      note "deep tier: deleting ALL old generations (you lose rollback targets)"
      have nix-collect-garbage && run_cmd nix-collect-garbage -d
      sudo_ok && have nix-collect-garbage && run_cmd sudo nix-collect-garbage -d
    else
      have nix-collect-garbage && run_cmd nix-collect-garbage --delete-older-than "${KEEP_DAYS}d"
      sudo_ok && have nix-collect-garbage && \
        run_cmd sudo nix-collect-garbage --delete-older-than "${KEEP_DAYS}d"
    fi
    rm_path "$HOME/.cache/nix"
    end_module
  fi
else
  section "Nix store optimise + garbage collect"; skip "nix not installed"
fi

# ================================================================
# 7. Docker
# ================================================================
if have docker && docker info >/dev/null 2>&1; then
  if begin_module "Docker (unused images / build cache)" 1; then
    docker system df 2>/dev/null | sed 's/^/  /'
    run_cmd docker buildx prune -af
    run_cmd docker system prune -af   # no --volumes: named data volumes survive
    end_module
  fi
else
  section "Docker (unused images / build cache)"; skip "docker not available"
fi

# ================================================================
# 8. Python virtualenvs
# ================================================================
section "Python virtualenvs (.venv / venv)"
mapfile -t VENVS < <(find_roots -type d \( -name .venv -o -name venv \) -prune)
if [ "${#VENVS[@]}" -eq 0 ]; then
  skip "none found"
else
  declare -a VENV_OK=()
  for v in "${VENVS[@]}"; do
    proj="$(dirname "$v")"
    if [ -f "$proj/uv.lock" ] || [ -f "$proj/requirements.txt" ] || \
       [ -f "$proj/pyproject.toml" ] || [ -f "$proj/Pipfile.lock" ]; then
      say "  - $(size_of "$v")  ${c_grn}manifest present${c_reset}  $v"
      VENV_OK+=( "$v" )
    else
      say "  - $(size_of "$v")  ${c_ylw}no manifest (NOT auto-removed)${c_reset}  $v"
    fi
  done
  if [ "${#VENV_OK[@]}" -eq 0 ]; then
    skip "none are safely reproducible"
  else
      if ask_run "Remove ${#VENV_OK[@]} reproducible virtualenv(s)"; then
      note "Restore with: uv sync / pip install -r requirements.txt / poetry install"
      for v in "${VENV_OK[@]}"; do rm_path "$v"; done
      end_module
    fi
  fi
fi

# ================================================================
# 9. Stale language runtimes & toolchains (deep)
# ================================================================
if begin_module "Stale runtimes & toolchains" 2; then
  # rustup: drop non-default toolchains and offline docs.
  if have rustup; then
    default_tc=$(rustup toolchain list 2>/dev/null | awk '/\(default\)|\(active/{print $1; exit}')
    while IFS= read -r tc; do
      [ -n "$tc" ] || continue
      [ "$tc" = "$default_tc" ] && continue
      run_cmd rustup toolchain uninstall "$tc"
    done < <(rustup toolchain list 2>/dev/null | awk '{print $1}')
    for d in "$HOME"/.rustup/toolchains/*/share/doc "$HOME"/.rustup/toolchains/*/share/man; do
      [ -d "$d" ] && rm_path "$d"
    done
    rm_path "$HOME/.rustup/downloads"
    rm_path "$HOME/.rustup/tmp"
  fi
  # rye / uv managed CPythons: keep the newest, plus anything a project pins.
  for base in "$HOME/.rye/py" "$HOME/.local/share/uv/python"; do
    [ -d "$base" ] || continue
    mapfile -t PYS < <(ls -1 "$base" 2>/dev/null | sort -V)
    [ "${#PYS[@]}" -le 1 ] && continue
    newest="${PYS[-1]}"
    pinned=$(cat "$HOME"/.python-version 2>/dev/null; find_roots -name .python-version -type f \
             -exec cat {} + 2>/dev/null)
    for p in "${PYS[@]}"; do
      [ "$p" = "$newest" ] && continue
      ver="${p##*@}"
      if printf '%s\n' "$pinned" | grep -qF "${ver%.*}" 2>/dev/null; then
        skip "pinned by a project, keeping: $p"; continue
      fi
      rm_path "$base/$p"
    done
  done
  # node version managers: old versions.
  have n && [ -d /usr/local/n/versions ] && sudo_ok && {
    note "/usr/local/n: $(size_of /usr/local/n)"
    run_cmd sudo n prune
  }
  [ -d "$HOME/.nvm/versions/node" ] && {
    mapfile -t NODES < <(ls -1 "$HOME/.nvm/versions/node" 2>/dev/null | sort -V)
    for ((i=0; i<${#NODES[@]}-1; i++)); do rm_path "$HOME/.nvm/versions/node/${NODES[$i]}"; done
  }
  rm_path "$HOME/.tenv/dist"
  end_module
fi

# ================================================================
# 10. IDE remote servers (VS Code / Cursor / JetBrains)
# ================================================================
if begin_module "IDE remote servers" 1; then
  for base in "$HOME/.vscode-server" "$HOME/.cursor-server" "$HOME/.windsurf-server"; do
    [ -d "$base" ] || { skip "not present: $base"; continue; }
    note "$base: $(size_of "$base")"
    prune_old "$base/data/logs" 2 1 1
    rm_path "$base/data/CachedExtensionVSIXs"
    rm_path "$base/data/CachedProfilesData"
    rm_path "$base/data/logs/exthost"
    rm_contents "$base/.cli"
    if [ "$LEVEL_N" -ge 2 ]; then
      # Keep only the newest server build; the IDE re-downloads on demand.
      if [ -d "$base/bin" ]; then
        mapfile -t BINS < <(ls -1t "$base/bin" 2>/dev/null)
        for ((i=1; i<${#BINS[@]}; i++)); do rm_path "$base/bin/${BINS[$i]}"; done
      fi
      prune_old "$base/data/User/workspaceStorage" 30 1 1
      prune_old "$base/data/User/History" 30 1 1
      rm_path "$base/data/User/globalStorage/state.vscdb.backup"
    fi
  done
  end_module
fi

# ================================================================
# 11. Model caches — big re-downloads (max tier / --include-models)
# ================================================================
section "Model caches (HuggingFace / torch)"
if [ "$INCLUDE_MODELS" -eq 1 ]; then
  for d in "$HOME/.cache/huggingface" "$HOME/.cache/torch" "$HOME/.cache/whisper" \
           "$HOME/.cache/modelscope" "$HOME/.cache/sentence_transformers"; do
    [ -d "$d" ] && note "$(size_of "$d")  $d"
  done
  if ask_run "Remove model caches (re-downloaded on next use — GBs of traffic)"; then
    rm_path "$HOME/.cache/huggingface/hub"
    rm_path "$HOME/.cache/huggingface/datasets"
    rm_path "$HOME/.cache/huggingface/xet"
    rm_path "$HOME/.cache/torch/hub"
    rm_path "$HOME/.cache/whisper"
    rm_path "$HOME/.cache/modelscope"
    rm_path "$HOME/.cache/sentence_transformers"
    end_module
  fi
else
  for d in "$HOME/.cache/huggingface" "$HOME/.cache/torch"; do
    [ -d "$d" ] && note "$(size_of "$d")  $d"
  done
  skip "excluded by default (enable with --include-models or --level max)"
fi

# ================================================================
# 12. System: package cache, journal, docs, locales (sudo)
# ================================================================
if ! sudo_ok; then
  section "System areas (sudo)"
  warn "sudo unavailable — skipping. Equivalent manual steps:"
  say  "    sudo journalctl --vacuum-size=200M"
  say  "    sudo pacman -Sc     # or: sudo apt-get clean && sudo apt-get autoremove -y"
  say  "    sudo tune2fs -m 1 \$(findmnt -n -o SOURCE /)"
else
  if begin_module "System: package cache + journal" 1; then
    if have paccache; then
      run_cmd sudo paccache -rk1
      run_cmd sudo paccache -ruk0        # uninstalled packages: keep none
    elif have pacman; then
      if [ "$LEVEL_N" -ge 2 ]; then run_cmd sudo pacman -Scc --noconfirm
      else run_cmd sudo pacman -Sc --noconfirm; fi
    elif have apt-get; then
      run_cmd sudo apt-get clean
      run_cmd sudo apt-get autoremove --purge -y
    elif have dnf; then
      run_cmd sudo dnf clean all
      run_cmd sudo dnf autoremove -y
    elif have zypper; then
      run_cmd sudo zypper clean --all
    fi
    if have pacman; then
      orphans=$(pacman -Qtdq 2>/dev/null || true)
      if [ -n "$orphans" ]; then
        say "  orphan packages:"; echo "$orphans" | sed 's/^/    /'
        if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] sudo pacman -Rns \$(pacman -Qtdq)"
        else
          # shellcheck disable=SC2086
          run_cmd sudo pacman -Rns --noconfirm $orphans
        fi
      fi
    fi
    if [ -d /var/log/journal ]; then
      note "journal: $(sudo journalctl --disk-usage 2>/dev/null || echo '?')"
      if [ "$LEVEL_N" -ge 2 ]; then run_cmd sudo journalctl --vacuum-size=50M
      else run_cmd sudo journalctl --vacuum-size=200M; fi
    fi
    rm_path_sudo() {
      [ -e "$1" ] || { skip "not present: $1"; return; }
      if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] sudo rm -rf $1 ($(sudo du -sh "$1" 2>/dev/null|cut -f1))"
      else sudo rm -rf -- "$1" && ok "removed: $1"; fi
    }
    rm_path_sudo /var/lib/systemd/coredump
    if [ "$DRY_RUN" -eq 0 ]; then
      sudo find /var/log -type f \( -name '*.gz' -o -name '*.old' -o -name '*.[0-9]' \) \
        -delete 2>/dev/null && ok "removed rotated logs in /var/log"
    else
      warn "[dry-run] delete rotated logs (*.gz/*.old/*.N) in /var/log"
    fi
    end_module
  fi

  if begin_module "System: docs, man pages, locales" 2; then
    note "Removing these only costs you offline 'man'/docs; packages still work."
    for d in /usr/share/doc /usr/share/man /usr/share/info /usr/share/gtk-doc; do
      [ -d "$d" ] || continue
      if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] sudo rm -rf $d/* ($(sudo du -sh "$d" 2>/dev/null|cut -f1))"
      else sudo find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null && ok "emptied: $d"; fi
    done
    if [ -d /usr/share/locale ]; then
      note "/usr/share/locale: $(sudo du -sh /usr/share/locale 2>/dev/null|cut -f1) (keeping: ${KEEP_LOCALES[*]})"
      keep_expr=()
      for k in "${KEEP_LOCALES[@]}"; do keep_expr+=( ! -name "${k}*" ); done
      if [ "$DRY_RUN" -eq 1 ]; then
        warn "[dry-run] sudo find /usr/share/locale -mindepth 1 -maxdepth 1 -type d ${keep_expr[*]} -exec rm -rf {} +"
      else
        run_cmd sudo find /usr/share/locale -mindepth 1 -maxdepth 1 -type d "${keep_expr[@]}" -exec rm -rf {} +
      fi
    fi
    end_module
  fi

  # ext4 reserved blocks: one-time, frees usable space (does not shrink the vhdx).
  section "ext4 reserved blocks"
  ROOT_DEV=$(findmnt -n -o SOURCE / 2>/dev/null)
  if [ -n "$ROOT_DEV" ] && [ "$(findmnt -n -o FSTYPE / 2>/dev/null)" = ext4 ]; then
    resv=$(sudo tune2fs -l "$ROOT_DEV" 2>/dev/null | awk -F: '/Reserved block count/{gsub(/ /,"",$2);print $2}')
    tot=$(sudo tune2fs -l "$ROOT_DEV" 2>/dev/null | awk -F: '/Block count/{gsub(/ /,"",$2);print $2; exit}')
    pctr=$(awk -v r="${resv:-0}" -v t="${tot:-1}" 'BEGIN{printf "%.1f", r*100/t}')
    note "$ROOT_DEV reserved: ${resv:-?} blocks (${pctr}%) — ext4's 5% default is wasteful here"
    if [ "$(printf '%.0f' "$pctr")" -le 1 ]; then
      skip "already at 1% or lower"
    elif ask_run "Lower ext4 reserved blocks to 1% (tune2fs -m 1)"; then
      run_cmd sudo tune2fs -m 1 "$ROOT_DEV"
      end_module
    fi
  else
    skip "root filesystem is not ext4"
  fi
fi

# ================================================================
# 15. CUDA toolkit (max tier / --include-cuda)
# ================================================================
section "System CUDA toolkit"
CUDA_DIR=""
for c in /opt/cuda /usr/local/cuda; do [ -d "$c" ] && CUDA_DIR="$c" && break; done
if [ -z "$CUDA_DIR" ]; then
  skip "no system CUDA toolkit found"
elif [ "$INCLUDE_CUDA" -eq 0 ]; then
  note "$CUDA_DIR: $(size_of "$CUDA_DIR")"
  skip "excluded by default (enable with --include-cuda or --level max)"
elif ! sudo_ok; then
  skip "needs sudo"
else
  warn "$CUDA_DIR ($(sudo du -sh "$CUDA_DIR" 2>/dev/null|cut -f1)) — removing loses nvcc and CUDA headers."
  warn "GPU *runtime* (drivers via /usr/lib/wsl) is unaffected; only local compilation breaks."
  if ask_run "Remove system CUDA toolkit ($CUDA_DIR)"; then
    if have pacman && pacman -Qo "$CUDA_DIR" >/dev/null 2>&1; then
      run_cmd sudo pacman -Rns --noconfirm cuda
    elif have apt-get && dpkg -l 2>/dev/null | grep -q cuda-toolkit; then
      run_cmd sudo apt-get purge -y 'cuda-*' 'nvidia-cuda-*'
    else
      if [ "$DRY_RUN" -eq 1 ]; then warn "[dry-run] sudo rm -rf $CUDA_DIR"
      else sudo rm -rf -- "$CUDA_DIR" && ok "removed: $CUDA_DIR"; fi
    fi
    end_module
  fi
fi

# ================================================================
# 16. Git maintenance
# ================================================================
section "Git repack for large repos"
if have git; then
  mapfile -t BIGREPOS < <(
    find_roots -type d -name .git -prune | while read -r g; do
      sz=$(du -sm "$g" 2>/dev/null | cut -f1)
      [ "${sz:-0}" -ge 100 ] && printf '%s\t%s\n' "$sz" "$(dirname "$g")"
    done | sort -rn | head -10 | cut -f2-
  )
  if [ "${#BIGREPOS[@]}" -eq 0 ]; then
    skip "no repo .git >100MB"
  else
    for r in "${BIGREPOS[@]}"; do say "  - $(size_of "$r/.git")  $r"; done
    warn "Deep history bloat (large blobs committed then deleted) needs a re-clone or"
    warn "'git filter-repo' — NOT done here (it would rewrite shared history)."
      if ask_run "git gc --aggressive on the repos above"; then
      for r in "${BIGREPOS[@]}"; do run_cmd git -C "$r" gc --aggressive --prune=now; done
      end_module
    fi
  fi
else
  skip "git not installed"
fi

# ================================================================
# 17. Prevention: shared Cargo target dir
# ================================================================
section "Prevention: shared Cargo target dir"
CARGO_CFG="$HOME/.cargo/config.toml"
SHARED_TARGET="$HOME/.cache/cargo-target"
if grep -q 'target-dir' "$CARGO_CFG" 2>/dev/null; then
  skip "target-dir already set in $CARGO_CFG"
  note "Reminder: this dir is NOT self-limiting — module 1 above is what keeps it in check."
elif ask_run "Point all Rust builds at a shared target dir ($SHARED_TARGET)"; then
  if [ "$DRY_RUN" -eq 1 ]; then
    warn "[dry-run] append [build] target-dir to $CARGO_CFG"
  else
    mkdir -p "$SHARED_TARGET" "$(dirname "$CARGO_CFG")"
    printf '\n[build]\ntarget-dir = "%s"\n' "$SHARED_TARGET" >> "$CARGO_CFG"
    ok "configured $CARGO_CFG (target-dir=$SHARED_TARGET)"
    note "It will grow without bound — re-run this script periodically."
  fi
  end_module
fi

# ================================================================
# 18. fstrim
# ================================================================
section "fstrim (return freed blocks to the host)"
say "Now: $(disk_line)"
if [ "$DO_TRIM" -eq 0 ]; then
  skip "--no-trim"
elif sudo_ok && have fstrim; then
  note "Required before the host can shrink the .vhdx. Can take a minute."
  run_cmd sudo fstrim -av
else
  warn "run manually: sudo fstrim -av"
fi

# ================================================================
# Summary
# ================================================================
hdr "Done"
END_USED_KB=$(disk_used_kb)
say "Final: $(disk_line)"

if [ "${#REPORT_NAMES[@]}" -gt 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  say ""
  say "  ${c_bold}Reclaimed per module${c_reset}"
  for i in "${!REPORT_NAMES[@]}"; do
    [ "${REPORT_KB[$i]}" -gt 0 ] || continue
    printf '  %10s  %s\n' "$(human_kb "${REPORT_KB[$i]}")" "${REPORT_NAMES[$i]}"
  done
fi

reclaimed_kb=$(( START_USED_KB - END_USED_KB ))
[ "$reclaimed_kb" -lt 0 ] && reclaimed_kb=0
goal_kb=$(( GOAL_GB * 1024 * 1024 ))
pct=$(( goal_kb > 0 ? reclaimed_kb * 100 / goal_kb : 0 ))

say ""
say "  ${c_bold}Total${c_reset}"
say "  used: $(human_kb "$START_USED_KB")  ->  $(human_kb "$END_USED_KB")   (freed ${c_grn}$(human_kb "$reclaimed_kb")${c_reset}, goal ${GOAL_GB} GiB)"
if [ "$DRY_RUN" -eq 1 ]; then
  draw_bar 0 "(dry-run: nothing was deleted)"
else
  draw_bar "$pct" "toward ${GOAL_GB} GiB goal"
  [ "$pct" -ge 100 ] && say "  ${c_grn}Goal reached — nice cleanup!${c_reset}"
fi

if [ "$LEVEL_N" -lt 3 ]; then
  say ""
  note "More available: --level deep (full cache wipes, Nix GC, docs/locales)"
  [ "$LEVEL_N" -ge 2 ] && note "More available: --level max (model caches + CUDA toolkit)"
fi

# --- Is the host set up to actually give the space back? ---
DISTRO="${WSL_DISTRO_NAME:-<DistroName>}"
WSLCONFIG=""
for f in /mnt/c/Users/*/.wslconfig; do [ -f "$f" ] && WSLCONFIG="$f" && break; done
say ""
say "  ${c_bold}Host reclaim readiness${c_reset}"
if [ -z "$WSLCONFIG" ]; then
  warn "no .wslconfig found — the .vhdx will keep its high-water mark until you"
  warn "compact it manually (see below)."
elif grep -qiE '^[[:space:]]*sparseVhd[[:space:]]*=[[:space:]]*true' "$WSLCONFIG"; then
  ok "sparseVhd=true in $WSLCONFIG — the .vhdx self-compacts on 'wsl --shutdown'."
else
  warn "sparseVhd is NOT enabled in $WSLCONFIG"
  warn "This is why the .vhdx stays large even after cleaning: freed blocks are"
  warn "never returned to Windows. Add these two lines to that file:"
  say  "      [experimental]"
  say  "      sparseVhd=true"
  note "(or run once: wsl --manage ${DISTRO} --set-sparse true)"
fi

cat <<EOF

${c_bold}-- Host-side steps (actually shrink the Windows .vhdx) --${c_reset}
Guest "df used" is now lower, but the .vhdx keeps its high-water mark until
Windows reclaims the freed blocks. After the fstrim above:

  wsl --shutdown

  # Preferred (modern WSL): mark the disk sparse so it self-compacts
  wsl --manage ${DISTRO} --set-sparse true

  # Or compact directly (Hyper-V available):
  #   Optimize-VHD -Path "C:\\path\\to\\ext4.vhdx" -Mode Full

  # Or, on Windows Home (no Hyper-V): diskpart
  #   diskpart -> select vdisk file="...\\ext4.vhdx" -> attach vdisk readonly
  #            -> compact vdisk -> detach vdisk -> exit

Find the vhdx path (PowerShell):
  Get-ChildItem -Recurse \$env:LOCALAPPDATA\\Packages -Filter *.vhdx |
    Select FullName,@{n='GB';e={[math]::Round(\$_.Length/1GB,1)}}

Make it automatic — add to %UserProfile%\\.wslconfig:
  [experimental]
  sparseVhd=true

If you use Docker Desktop's WSL integration, its data lives in a SEPARATE vhdx
(docker_data.vhdx) — set-sparse / compact that one too.
EOF
