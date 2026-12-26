#!/usr/bin/env bash
# shellcheck disable=SC2034   # WW, R_ARGS, FAKE_FILES and FAKE_DIRS are read by the eval'd code and the fake find
# Tests kern.world_writable (server-audit.sh, issue #211): world-writable files under /etc, and world-writable
# directories without the sticky bit (such as /etc/dokploy at 0777, GHSA-qxjv-6cvh-32c6), are reported as FAIL
# with their fix hint, directories first; a world-writable directory with the sticky bit is not reported. No root needed and
# nothing on the host changes: find and result are shell functions, with canned output, and the real commands
# run on a temp tree where the file system keeps POSIX modes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AUDIT="$SCRIPT_DIR/server-audit.sh"
tmp=$(mktemp -d)
trap 'chmod -R u+rwX "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

fail() { printf 'not ok: %s\n' "$*"; exit 1; }

# server-audit.sh runs its checks on load, so it cannot be sourced: load only the helper and the check block.
# helper_src is kept: section 2 replaces the helper with a fake, and section 3 loads the real one again.
helper_src=$(sed -n '/^etc_world_writable() {/,/^}/p' "$AUDIT")
eval "$helper_src"
declare -F etc_world_writable >/dev/null || fail "etc_world_writable not found in server-audit.sh"
ww_src=$(sed -n '/^    WW=\$(etc_world_writable/,/^    fi$/p' "$AUDIT")
[[ $ww_src == *'result kern.world_writable'* ]] || fail "kern.world_writable block not found in server-audit.sh"
eval "world_writable_check() {
$ww_src
}"
R_ARGS=()
result() { R_ARGS=("$@"); }

# ---------------------------------------------------------------------------
# 1. The helper's find calls: directories that are world-writable without the sticky bit, then files.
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
[[ $out == $'/etc/dokploy\n/etc/foo.conf' ]] || fail "directories then files: got '$out'"
printf 'ok: the helper prints the directories, then the files, one per line\n'

FAKE_FILES=()
FAKE_DIRS=()
for i in 1 2 3 4 5 6 7 8 9 10 11; do FAKE_FILES+=("/etc/f$i"); done
FAKE_DIRS=("/etc/dokploy")
out="$(etc_world_writable "$tmp/root")"
want=$'/etc/dokploy\n/etc/f1\n/etc/f2\n/etc/f3\n/etc/f4\n/etc/f5\n/etc/f6\n/etc/f7\n/etc/f8\n/etc/f9'
[[ $out == "$want" ]] || fail "at most 10 entries, the directory first: got '$out'"
printf 'ok: the helper prints at most 10 entries, and eleven world-writable files do not hide the directory\n'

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
FIX='sudo chmod o-w <path>'

ww_lines=()
world_writable_check
expect_result "no entries gives PASS None" kern.world_writable PASS "$TITLE" None

ww_lines=("/etc/foo.conf")
world_writable_check
expect_result "a world-writable file gives FAIL with it" kern.world_writable FAIL "$TITLE" "/etc/foo.conf" "$FIX"

ww_lines=("/etc/dokploy")
world_writable_check
expect_result "a world-writable directory gives FAIL with it" kern.world_writable FAIL "$TITLE" "/etc/dokploy" "$FIX"

ww_lines=("/etc/dokploy" "/etc/foo.conf")
world_writable_check
expect_result "directories and files are listed together" kern.world_writable FAIL "$TITLE" "/etc/dokploy /etc/foo.conf" "$FIX"

ww_lines=("/etc/f1" "/etc/f2" "/etc/f3" "/etc/f4" "/etc/f5" "/etc/f6" "/etc/f7" "/etc/f8" "/etc/f9" "/etc/f10")
world_writable_check
expect_result "ten entries are joined with spaces" kern.world_writable FAIL "$TITLE" \
    "/etc/f1 /etc/f2 /etc/f3 /etc/f4 /etc/f5 /etc/f6 /etc/f7 /etc/f8 /etc/f9 /etc/f10" "$FIX"

# ---------------------------------------------------------------------------
# 3. The real helper with the real find, where the file system keeps POSIX modes (Linux CI; not Git Bash).
# ---------------------------------------------------------------------------
umask 022   # the plain entries and $d itself must not be world-writable whatever the caller's umask
d="$tmp/real"
mkdir -p "$d/ww-dir" "$d/sticky-dir" "$d/plain-dir"
touch "$d/ww-file" "$d/plain-file"
chmod 777 "$d/ww-dir"; chmod 1777 "$d/sticky-dir"; chmod 777 "$d/ww-file"
if [[ "$(stat -c %a "$d/ww-dir" 2>/dev/null)" == 777 && "$(stat -c %a "$d/sticky-dir" 2>/dev/null)" == 1777 ]]; then
    unset -f find
    eval "$helper_src"   # the real helper again: section 2 replaced it with a fake
    out="$(etc_world_writable "$d")"
    [[ $out == "$d/ww-dir"$'\n'"$d/ww-file" ]] || fail "real find: got '$out', want the world-writable directory, then the file, only"
    printf 'ok: real find reports the world-writable directory and file, not the sticky or plain ones\n'
else
    printf 'skip: real find modes (this file system does not keep chmod 777 and 1777)\n'
fi

printf 'ok: all world-writable /etc cases\n'
