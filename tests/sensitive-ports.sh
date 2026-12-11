#!/usr/bin/env bash
# shellcheck disable=SC2034
# Tests the warnings about a panel dashboard or a database in EXTRA_PORTS (issue #262): the port list is
# the same in both scripts, extra_ports_sensitive reads entries and ranges, the plan of a --yes run warns
# and adds a to-do but goes on, and the audit's net.sensitive_ports reads the ranks of net.exposure.
# No root, nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREP="$SCRIPT_DIR/server-prep.sh"
AUDIT="$SCRIPT_DIR/server-audit.sh"

fail() { printf 'not ok: %s\n' "$1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" >&2; exit 1; }

# --- the same list and function in both scripts
list_of() { grep -m1 '^SENSITIVE_PORTS=' "$1"; }
func_of() { sed -n '/^sensitive_port_name() {/,/^}/p' "$1"; }
[[ -n "$(list_of "$PREP")" && "$(list_of "$PREP")" == "$(list_of "$AUDIT")" ]] ||
    fail "SENSITIVE_PORTS differs: server-prep.sh has '$(list_of "$PREP")', server-audit.sh has '$(list_of "$AUDIT")'"
[[ -n "$(func_of "$PREP")" && "$(func_of "$PREP")" == "$(func_of "$AUDIT")" ]] ||
    fail "sensitive_port_name differs between server-prep.sh and server-audit.sh" \
        "$(diff <(func_of "$PREP") <(func_of "$AUDIT"))"
printf 'ok: SENSITIVE_PORTS and sensitive_port_name are the same in both scripts\n'

eval "$(list_of "$PREP")"
eval "$(func_of "$PREP")"
for p in $SENSITIVE_PORTS; do
    [[ -n "$(sensitive_port_name "$p")" ]] || fail "port $p of SENSITIVE_PORTS has no name in sensitive_port_name"
done
cases="$(func_of "$PREP" | sed -nE 's/^[[:space:]]*([0-9]+)\).*/\1/p' | sort -n | paste -sd' ')"
[[ "$cases" == "$(tr ' ' '\n' <<<"$SENSITIVE_PORTS" | sort -n | paste -sd' ')" ]] ||
    fail "sensitive_port_name names the ports '$cases', SENSITIVE_PORTS lists '$SENSITIVE_PORTS'"
sensitive_port_name 8080 >/dev/null && fail "sensitive_port_name 8080 succeeds, want 1"
printf 'ok: every port of SENSITIVE_PORTS has a name, and no other port has one\n'

# --- extra_ports_sensitive: entries, ranges, protocols
eval "$(sed -n '/^extra_ports_sensitive() {/,/^}/p' "$PREP")"
expect_hits() {   # expect_hits EXTRA_PORTS WANT_PORTS: the ports extra_ports_sensitive finds, in order
    local got
    got="$(extra_ports_sensitive "$1" | awk '{print $2}' | paste -sd' ')"
    [[ "$got" == "$2" ]] || fail "extra_ports_sensitive '$1' finds '$got', want '$2'"
}
expect_hits '' ''
expect_hits '51820/udp 8080 9443/tcp' ''
expect_hits '8000/tcp' '8000'
expect_hits '8000' '8000'                       # no protocol: the firewall step opens it as tcp
expect_hits '8000/udp 3000/udp' ''              # every port of the list is TCP
expect_hits '5432/tcp,3306 27017' '5432 3306 27017'
expect_hits '7990:8010/tcp' '8000'              # a range that holds one
expect_hits '6000:6010/tcp' '6001 6002'
expect_hits '8001:8085/tcp 9300 BAD/tcp *' ''   # no list port in the range, and entries --validate refuses
line="$(extra_ports_sensitive '8000/tcp')"
[[ "$line" == "8000/tcp 8000 Coolify's dashboard" ]] || fail "extra_ports_sensitive '8000/tcp' prints '$line'"
printf 'ok: extra_ports_sensitive finds the list ports in entries and ranges, never in a /udp entry\n'

# --- the plan of a --yes run: a warning and a to-do, and the run goes on
# shellcheck disable=SC1090
. "$PREP" --yes
title() { :; }
ufw_plan_cleanup() { :; }   # the real one reads UFW, which needs root
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
LOG_FILE="$tmp/run.log" CURRENT_SSH_PORTS=822
plan() {   # plan EXTRA_PORTS: the output of the real summary_and_confirm, then one TODO: line per to-do
    EXTRA_PORTS="$1" ADMIN_USER=admin SSH_PORT=822 ADMIN_IPS=192.168.1.50 PANEL_ACCESS=tailscale PANEL_IP=""
    MANUAL_TODO=() DRY_RUN=1 ASSUME_YES=1 FORCE=0 ONLY=firewall SKIP=""
    summary_and_confirm 2>&1 || echo "summary_and_confirm returned $?"
    printf 'TODO:%s\n' "${MANUAL_TODO[@]}"
}
out="$(plan '8000/tcp 51820/udp')"
[[ "$out" == *"EXTRA_PORTS has 8000/tcp, which opens port 8000 (usually Coolify's dashboard) to everyone"* &&
   "$out" == *"ssh -p 822 -L 8000:127.0.0.1:8000 admin@<server>"* && "$out" != *"returned"* &&
   "$out" == *"extra: 8000/tcp 51820/udp"* && "$out" == *"Proceed? yes"* &&
   "$out" == *"TODO:EXTRA_PORTS opens 8000 (Coolify's dashboard) to everyone"*"--only firewall"* ]] ||
    fail "the plan with EXTRA_PORTS='8000/tcp 51820/udp' does not warn, add a to-do and go on" "$out"
[[ "$(grep -c 'EXTRA_PORTS has' <<<"$out")" -eq 1 ]] || fail "the plan warns about another entry than 8000/tcp" "$out"
out="$(plan '51820/udp')"
[[ "$out" != *"EXTRA_PORTS has"* && "$out" != *"TODO:EXTRA_PORTS"* && "$out" != *"returned"* ]] ||
    fail "the plan with EXTRA_PORTS='51820/udp' warns" "$out"
printf 'ok: the plan of a --yes run warns about 8000/tcp, adds a to-do and goes on\n'

# --- the audit's net.sensitive_ports, on the ranks net.exposure leaves (3 exposed, 2 restricted, 1 firewalled)
block="$(sed -n '/^    SENSITIVE=()$/,/^    fi$/p' "$AUDIT")"
[[ "$block" == *'result net.sensitive_ports'* ]] || fail "the net.sensitive_ports block was not found in server-audit.sh"
result() { printf '%s|%s|%s|%s\n' "$1" "$2" "$4" "${5:-}"; }
need_root_note() { :; }
audit_case() {   # audit_case LABEL WANT_STATUS WANT_TEXT: run the block on XPORTS, XRANK and XLABEL
    local got
    got="$(eval "$block")"
    [[ "$got" == "net.sensitive_ports|$2|"* && "$got" == *"$3"* ]] ||
        fail "net.sensitive_ports with $1 gives '$got', want $2 with '$3'"
    printf 'ok: net.sensitive_ports with %s gives %s\n' "$1" "$2"
}
declare -A XRANK=() XLABEL=()
XPORTS=(822 8000 5432 3000 443)
XRANK=([822]=2 [8000]=3 [5432]=1 [3000]=2 [443]=3)
XLABEL=([822]=sshd [8000]=docker [5432]=postgres [3000]=docker [443]=docker)
audit_case "8000 exposed by docker, 5432 firewalled, 3000 restricted" WARN "Internet-exposed: 8000 (usually Coolify's dashboard, docker)|"
XRANK[5432]=3; XLABEL[5432]=""
audit_case "8000 and 5432 exposed" WARN "Internet-exposed: 8000 (usually Coolify's dashboard, docker); 5432 (usually PostgreSQL)|"
XRANK=([822]=2 [8000]=1 [5432]=1 [3000]=2 [443]=3)
audit_case "only 443 exposed" PASS "None of 3000, 3306, 5432, 6001, 6002, 6379, 8000, 8086, 9200, 27017 is internet-exposed"
XPORTS=()
audit_case "no listening port" PASS "is internet-exposed"

printf 'ok: all EXTRA_PORTS and net.sensitive_ports cases\n'
