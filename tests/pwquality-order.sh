#!/usr/bin/env bash
# Tests the order in which the audit reads pwquality settings (acc.password_policy, acc.password_dict): like
# libpwquality, pwquality.conf.d/*.conf first and pwquality.conf last, so the main file wins. Runs the audit's
# pwquality_value on sample files. No root needed and nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { printf 'not ok: %s\n' "$*"; exit 1; }

# server-audit.sh runs its checks on load, so it cannot be sourced: load only the function.
eval "$(sed -n '/^pwquality_value() {/,/^}/p' "$SCRIPT_DIR/server-audit.sh")"
declare -F pwquality_value >/dev/null || fail "pwquality_value not found in server-audit.sh"

# expect LABEL KEY WANT MAIN D1 [D2]: MAIN is the content of pwquality.conf ("-" for no file), D1 and D2 the
# content of pwquality.conf.d/50-a.conf and 60-b.conf ("" for no file).
expect() {
    local label=$1 key=$2 want=$3 main=$4 d1=${5:-} d2=${6:-} got root="$tmp/$1"
    mkdir -p "$root/etc/security/pwquality.conf.d"
    [[ $main == - ]] || printf '%s\n' "$main" >"$root/etc/security/pwquality.conf"
    [[ -z $d1 ]] || printf '%s\n' "$d1" >"$root/etc/security/pwquality.conf.d/50-a.conf"
    [[ -z $d2 ]] || printf '%s\n' "$d2" >"$root/etc/security/pwquality.conf.d/60-b.conf"
    got=$(pwquality_value "$key" "$root")
    [[ $got == "$want" ]] || fail "$label: $key is '$got', want '$want'"
    printf 'ok: %s: %s=%s\n' "$label" "$key" "$want"
}

expect main-beats-d      minlen 12 'minlen = 12'  'minlen = 8'
expect main-beats-d-pass minlen 8  'minlen = 8'   'minlen = 14'
expect only-d            minlen 14 '# none'       'minlen = 14'
expect no-main-file      minlen 14 -              'minlen = 14'
expect later-d-wins      minlen 16 '# none'       'minlen = 14' 'minlen = 16'
expect main-last-of-two  minlen 10 $'minlen = 9\nminlen = 10' 'minlen = 14'
expect spaces-and-indent minlen 12 '   minlen   =   12  '
expect commented-out     minlen ''  '# minlen = 20'
expect other-key         minlen 12  $'dictcheck = 0\nminlen = 12'
expect dictcheck-reset   dictcheck 1 'dictcheck = 1' 'dictcheck = 0'
expect dictcheck-off     dictcheck 0 '# none'       'dictcheck = 0'
expect no-files          minlen ''  -

# A key that is only a prefix of another one is not matched (minlen vs minlen2).
expect prefix-key        minlen ''  'minlen2 = 5'

printf 'ok: pwquality-order\n'
