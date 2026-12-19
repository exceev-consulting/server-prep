#!/usr/bin/env bash
# shellcheck disable=SC2034   # WW, R_ARGS, FAKE_FILES and FAKE_DIRS are read by the eval'd code and the fake find
# Tests kern.world_writable (server-audit.sh, issue #211): world-writable files under /etc, and world-writable
# directories without the sticky bit (such as /etc/dokploy at 0777, GHSA-qxjv-6cvh-32c6), are reported as FAIL
# with their fix hints; a world-writable directory with the sticky bit is not reported. No root needed and
# nothing on the host changes: find and result are shell functions, with canned output, and the real commands
# run on a temp tree where the file system keeps POSIX modes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AUDIT="$SCRIPT_DIR/server-audit.sh"
tmp=$(mktemp -d)
trap 'chmod -R u+rwX "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

fail() { printf 'not ok: %s\n' "$*"; exit 1; }

# server-audit.sh runs its checks on load, so it cannot be sourced: load only the helper and the check block.
eval "$(sed -n '/^etc_world_writable() {/,/^}/p' "$AUDIT")"
declare -F etc_world_writable >/dev/null || fail "etc_world_writable not found in server-audit.sh"
ww_src=$(sed -n '/^    WW=\$(etc_world_writable/,/^    fi$/p' "$AUDIT")
[[ $ww_src == *'result kern.world_writable'* ]] || fail "kern.world_writable block not found in server-audit.sh"
eval "world_writable_check() {
$ww_src
}"
R_ARGS=()
result() { R_ARGS=("$@"); }

# ---------------------------------------------------------------------------
# 1. The helper's find calls: files, and directories that are world-writable without the sticky bit.
# ---------------------------------------------------------------------------
FIND_CALLS="$tmp/find-calls"
FAKE_FILES=()
FAKE_DIRS=()
find() {   # find ROOT ...: canned entries for the two calls etc_world_writable makes, logged to a file
    printf '%s\n' "$*" >> "$FIND_CALLS"
    case "$*" in
        "$1 -xdev -type f -perm -0002")
            if ((${#FAKE_FILES[@]})); then printf '%s\n' "${FAKE_FILES[@]}"; fi ;;
        "$1 -xdev -type d -perm -0002 ! -perm -1000")
            if ((${#FAKE_DIRS[@]})); then printf '%s\n' "${FAKE_DIRS[@]}"; fi ;;
        *) printf 'unexpected find %s\n' "$*" >&2; return 1 ;;
    esac
}

out="$(etc_world_writable "$tmp/root")"
[[ -z $out ]] || fail "etc_world_writable with no entries gives '$out'"
[[ $(wc -l < "$FIND_CALLS") -eq 2 ]] || fail "make exactly two find calls, got: $(cat "$FIND_CALLS")"
grep -qxF "$tmp/root -xdev -type f -perm -0002" "$FIND_CALLS" || fail "find call for files changed"
grep -qxF "$tmp/root -xdev -type d -perm -0002 ! -perm -1000" "$FIND_CALLS" || fail "find call for directories changed"
printf 'ok: files are found with -type f -perm -0002, directories with -type d -perm -0002 ! -perm -1000\n'

FAKE_FILES=("/etc/foo.conf")
FAKE_DIRS=("/etc/dokploy")
out="$(etc_world_writable "$tmp/root")"
[[ $out == $'/etc/foo.conf\n/etc/dokploy' ]] || fail "files then directories: got '$out'"
printf 'ok: the helper prints the files and the directories, one per line\n'

FAKE_FILES=()
FAKE_DIRS=()
for i in 1 2 3 4 5 6 7 8 9 10 11; do FAKE_FILES+=("/etc/f$i"); done
FAKE_DIRS=("/etc/dokploy")
out="$(etc_world_writable "$tmp/root")"
want=$'/etc/f1\n/etc/f2\n/etc/f3\n/etc/f4\n/etc/f5\n/etc/f6\n/etc/f7\n/etc/f8\n/etc/f9\n/etc/f10'
[[ $out == "$want" ]] || fail "at most 10 entries: got '$out'"
printf 'ok: the helper prints at most 10 entries\n'

# ---------------------------------------------------------------------------
# 2. The kern.world_writable result: PASS with none, FAIL with the list and the fix hint.
# ---------------------------------------------------------------------------
ww_lines=()
etc_world_writable() {
    local l
    for l in "${ww_lines[@]}"; do printf '%s\n' "$l"; done
}
expect_result() {   # expect_result LABEL WANT_ARG...
    local label="$1" i=0 a
    shift
    [[ ${#R_ARGS[@]} -eq $# ]] || fail "$label: got ${#R_ARGS[@]} result arguments, want $# (${R_ARGS[*]})"
    for a in "$@"; do
        [[ ${R_ARGS[$i]} == "$a" ]] || fail "$label: argument $((i + 1)) is '${R_ARGS[$i]}', want '$a'"
        i=$((i + 1))
    done
    printf 'ok: %s\n' "$label"
}
TITLE='World-writable files and directories in /etc'
FIX='sudo chmod 755 <dir>; sudo chmod o-w <file>'

ww_lines=()
world_writable_check
expect_result "no entries gives PASS None" kern.world_writable PASS "$TITLE" None

ww_lines=("/etc/foo.conf")
world_writable_check
expect_result "a world-writable file gives FAIL with it" kern.world_writable FAIL "$TITLE" "/etc/foo.conf" "$FIX"

ww_lines=("/etc/dokploy")
world_writable_check
expect_result "a world-writable directory gives FAIL with it" kern.world_writable FAIL "$TITLE" "/etc/dokploy" "$FIX"

ww_lines=("/etc/foo.conf" "/etc/dokploy")
world_writable_check
expect_result "files and directories are listed together" kern.world_writable FAIL "$TITLE" "/etc/foo.conf /etc/dokploy" "$FIX"

ww_lines=("/etc/f1" "/etc/f2" "/etc/f3" "/etc/f4" "/etc/f5" "/etc/f6" "/etc/f7" "/etc/f8" "/etc/f9" "/etc/f10")
world_writable_check
expect_result "ten entries are joined with spaces" kern.world_writable FAIL "$TITLE" \
    "/etc/f1 /etc/f2 /etc/f3 /etc/f4 /etc/f5 /etc/f6 /etc/f7 /etc/f8 /etc/f9 /etc/f10" "$FIX"

# ---------------------------------------------------------------------------
# 3. The real helper with the real find, where the file system keeps POSIX modes (Linux CI; not Git Bash).
# ---------------------------------------------------------------------------
d="$tmp/real"
mkdir -p "$d/ww-dir" "$d/sticky-dir" "$d/plain-dir"
touch "$d/ww-file" "$d/plain-file"
chmod 777 "$d/ww-dir"; chmod 1777 "$d/sticky-dir"; chmod 777 "$d/ww-file"
if [[ "$(stat -c %a "$d/ww-dir" 2>/dev/null)" == 777 && "$(stat -c %a "$d/sticky-dir" 2>/dev/null)" == 1777 ]]; then
    unset -f find
    out="$(etc_world_writable "$d")"
    [[ $out == "$d/ww-file"$'\n'"$d/ww-dir" ]] || fail "real find: got '$out', want the world-writable file and directory only"
    printf 'ok: real find reports the world-writable file and directory, not the sticky or plain ones\n'
else
    printf 'skip: real find modes (this file system does not keep chmod 777 and 1777)\n'
fi

printf 'ok: all world-writable /etc cases\n'
