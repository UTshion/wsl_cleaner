#!/usr/bin/env bash
# Checks how run-from-wsl.sh finds and starts powershell.exe when no Windows folder
# is on PATH. Runs anywhere: the drive, the mounts and powershell.exe are fakes.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
t=$(mktemp -d) || exit 1
trap 'rm -rf -- "$t"' EXIT
fails=0
mkdir -p "$t/bin" "$t/binfmt" "$t/win drive/c/Users/Test User/AppData/Local"
ps="$t/win drive/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
mkdir -p "${ps%/*}"
cat > "$ps" <<'SH'
#!/bin/bash
case "$*" in
  *LOCALAPPDATA*) printf 'C:\\Users\\Test User\\AppData\\Local\r\n' ;;
  *EncodedCommand*) printf '%s' "${@: -1}" | base64 -d | iconv -f UTF-16LE -t UTF-8 > "$T/started" ;;
esac
SH
cat > "$t/bin/wslpath" <<'SH'
#!/bin/bash
p=${2#C:}; printf '%s\n' "$T/win drive/c${p//\\//}"
SH
chmod +x "$ps" "$t/bin/wslpath"
echo enabled > "$t/binfmt/WSLInterop"
printf 'C:\\134 %s 9p rw,aname=drvfs;path=C:\\ 0 0\n' "$t/win\\040drive/c" > "$t/mounts"
printf 'tmpfs /tmp tmpfs rw 0 0\n' > "$t/no-mounts"

run() { # run <mounts file> [args]
  local m="$1"; shift; rm -f "$t/started"
  out=$(LC_ALL="${locale:-C.UTF-8}" WSL_CLEANER_LANG="" T="$t" PATH="$t/bin:/usr/bin:/bin" WSL_CLEANER_MOUNTS="$m" WSL_CLEANER_BINFMT="$t/binfmt" "$here/windows/run-from-wsl.sh" "$@" 2>&1); rc=$?
}
check() { # check <what> <expected status> <text in the output>
  if [ "$rc" -eq "$2" ] && [[ "$out" == *"$3"* ]]; then echo "ok    $1"; else echo "FAIL  $1 (status $rc): $out"; fails=$(( fails + 1 )); fi
}

run "$t/mounts" --dry-run --level 3
check "found on the drive, mount root with a space" 0 "is open in a Windows window"
grep -qs -- '-DryRun -Level 3' "$t/started" || { echo "FAIL  arguments were not passed on"; fails=$(( fails + 1 )); }
grep -qs -- '-Lang' "$t/started" && { echo "FAIL  a language was passed on that nobody chose"; fails=$(( fails + 1 )); }
run "$t/mounts" --dry-run --lang ja
check "in Japanese" 0 "Windows のウィンドウで開きました"
grep -qs -- '-Lang ja -DryRun' "$t/started" || { echo "FAIL  the language was not passed on"; fails=$(( fails + 1 )); }
locale=ja_JP.UTF-8 run "$t/no-mounts"; check "Japanese locale" 1 "Windows のドライブもマウントされていません"
run "$t/mounts" --lang fr; check "unknown language" 2 "--lang must be ja, en or auto"
run "$t/mounts" --level 9 --lang=ja; check "wrong level" 2 "0 から 4"
run "$t/no-mounts"; check "no Windows drive mounted" 1 "no Windows drive is mounted"
mv "$ps" "$ps.away"
run "$t/mounts";    check "drive mounted, file missing" 1 "not in Windows/System32"
mv "$ps.away" "$ps"
printf 'MZ\000\001not for linux' > "$t/pe"; cp "$ps" "$t/keep"; cp "$t/pe" "$ps"
run "$t/mounts";    check "interop on, but it does not start" 1 "interop is on, but"
rm "$t/binfmt/WSLInterop"
run "$t/mounts";    check "interop off" 1 "interop is off"
cp "$t/keep" "$ps"
[ "$fails" -eq 0 ] && echo "all passed"
exit "$fails"
