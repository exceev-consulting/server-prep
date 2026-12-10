#!/usr/bin/env bash
# Tests the audit's "Docker vs firewall" matcher (docker_user_filtered in server-audit.sh) on
# sample `iptables -S DOCKER-USER` and `ip6tables -S DOCKER-USER` output. No root needed and
# nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# server-audit.sh runs its checks on load, so it cannot be sourced: load only the matcher.
eval "$(sed -n '/^docker_user_filtered() {/,/^}/p' "$SCRIPT_DIR/server-audit.sh")"
if ! declare -F docker_user_filtered >/dev/null; then
    printf 'not ok: docker_user_filtered not found in server-audit.sh\n'
    exit 1
fi

expect() {   # expect PASS|no LABEL INPUT [4|6] ("" = missing chain, no output at all; 6 = ip6tables)
    local want="$1" label="$2" input="$3" family="${4:-4}" got=no
    if [[ -z "$input" ]]; then
        printf '' | docker_user_filtered "$family" && got=PASS
    else
        printf '%s\n' "$input" | docker_user_filtered "$family" && got=PASS
    fi
    if [[ "$got" != "$want" ]]; then
        printf 'not ok: IPv%s %s gives %s, want %s\n' "$family" "$label" "$got" "$want"
        exit 1
    fi
    printf 'ok: IPv%s %s gives %s\n' "$family" "$label" "$got"
}

# What ufw-docker 251123 loads into DOCKER-USER, as `iptables -S` prints it.
UFW_DOCKER='-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -m conntrack --ctstate INVALID -j DROP
-A DOCKER-USER -i docker0 -o docker0 -j ACCEPT
-A DOCKER-USER -s 10.0.0.0/8 -j RETURN
-A DOCKER-USER -s 172.16.0.0/12 -j RETURN
-A DOCKER-USER -s 192.168.0.0/16 -j RETURN
-A DOCKER-USER -d 10.0.0.0/8 -m conntrack --ctstate NEW -j ufw-docker-logging-deny
-A DOCKER-USER -d 172.16.0.0/12 -m conntrack --ctstate NEW -j ufw-docker-logging-deny
-A DOCKER-USER -d 192.168.0.0/16 -m conntrack --ctstate NEW -j ufw-docker-logging-deny
-A DOCKER-USER -j RETURN'
CROWDSEC_OLD='-A DOCKER-USER -m set --match-set crowdsec-blacklists src -j DROP'
CROWDSEC_NEW='-A DOCKER-USER -j CROWDSEC_CHAIN'

# PASS: the ufw-docker rules are loaded, with or without CrowdSec rules next to them.
expect PASS "ufw-docker rules" "-N DOCKER-USER
$UFW_DOCKER"
expect PASS "CrowdSec (old style) + ufw-docker rules" "-N DOCKER-USER
$CROWDSEC_OLD
$UFW_DOCKER"
expect PASS "CrowdSec (new style) + ufw-docker rules" "-N DOCKER-USER
$CROWDSEC_NEW
$UFW_DOCKER"

# Not PASS: only part of the ufw-docker block. ufw-docker loads both jumps together, and with one
# of them alone the ports that UFW does not allow still reach the containers.
expect no "only a jump to ufw-docker-logging-deny" "-N DOCKER-USER
-A DOCKER-USER -d 172.16.0.0/12 -m conntrack --ctstate NEW -j ufw-docker-logging-deny
-A DOCKER-USER -j RETURN"
expect no "only a jump to ufw-user-forward" "-N DOCKER-USER
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -j RETURN"

# Not PASS: published container ports still bypass UFW.
expect no "CrowdSec only (old style)" "-N DOCKER-USER
$CROWDSEC_OLD
-A DOCKER-USER -j RETURN"
expect no "CrowdSec only (new style)" "-N DOCKER-USER
$CROWDSEC_NEW
-A DOCKER-USER -j RETURN"
expect no "manual DROP ban only" "-N DOCKER-USER
-A DOCKER-USER -s 203.0.113.7/32 -j DROP
-A DOCKER-USER -j RETURN"
expect no "empty chain" "-N DOCKER-USER
-A DOCKER-USER -j RETURN"
expect no "missing chain" ""

# Not PASS: the names must be jump targets, not substrings. Each case has one real jump, so only
# the fake one decides the result.
DENY_JUMP='-A DOCKER-USER -d 10.0.0.0/8 -m conntrack --ctstate NEW -j ufw-docker-logging-deny'
expect no "ipset named ufw-user-forward with -j DROP" "-N DOCKER-USER
-A DOCKER-USER -m set --match-set ufw-user-forward src -j DROP
$DENY_JUMP"
expect no "jump to ufw-user-forward-custom" "-N DOCKER-USER
-A DOCKER-USER -j ufw-user-forward-custom
$DENY_JUMP"
expect no "jump to ufw-docker-logging-deny-custom" "-N DOCKER-USER
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -d 10.0.0.0/8 -j ufw-docker-logging-deny-custom"
expect no "comment that looks like a jump" "-N DOCKER-USER
-A DOCKER-USER -s 203.0.113.7/32 -m comment --comment \"-j ufw-user-forward\" -j DROP
$DENY_JUMP"

# IPv6 (issue #255): ufw-docker writes its IPv6 block to after6.rules with other chain names. Docker
# forwards ports published on a network with IPv6 (Coolify 4.7.7+ creates them) through ip6tables.
# What ufw-docker 251123 loads into the ip6tables DOCKER-USER chain, as `ip6tables -S` prints it.
UFW_DOCKER6='-A DOCKER-USER -j ufw6-user-forward
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -m conntrack --ctstate INVALID -j DROP
-A DOCKER-USER -i docker0 -o docker0 -j ACCEPT
-A DOCKER-USER -s fd00::/8 -j RETURN
-A DOCKER-USER -d fd00::/8 -m conntrack --ctstate NEW -j ufw6-docker-logging-deny
-A DOCKER-USER -j RETURN'
expect PASS "ufw-docker rules" "-N DOCKER-USER
$UFW_DOCKER6" 6
expect PASS "CrowdSec (new style) + ufw-docker rules" "-N DOCKER-USER
$CROWDSEC_NEW
$UFW_DOCKER6" 6
expect no "only a jump to ufw6-user-forward" "-N DOCKER-USER
-A DOCKER-USER -j ufw6-user-forward
-A DOCKER-USER -j RETURN" 6
expect no "only a jump to ufw6-docker-logging-deny" "-N DOCKER-USER
-A DOCKER-USER -d fd00::/8 -m conntrack --ctstate NEW -j ufw6-docker-logging-deny
-A DOCKER-USER -j RETURN" 6
expect no "CrowdSec only (new style)" "-N DOCKER-USER
$CROWDSEC_NEW
-A DOCKER-USER -j RETURN" 6
expect no "manual DROP ban only" "-N DOCKER-USER
-A DOCKER-USER -s 2001:db8::7/128 -j DROP
-A DOCKER-USER -j RETURN" 6
expect no "empty chain (UFW with IPV6=no loads no after6.rules)" "-N DOCKER-USER
-A DOCKER-USER -j RETURN" 6
expect no "missing chain" "" 6
# Each family needs its own names: the IPv4 jumps in the IPv6 chain do not count, nor the reverse.
expect no "IPv4 jump names" "-N DOCKER-USER
$UFW_DOCKER" 6
expect no "IPv6 jump names" "-N DOCKER-USER
$UFW_DOCKER6" 4
expect no "jump to ufw6-user-forward-custom" "-N DOCKER-USER
-A DOCKER-USER -j ufw6-user-forward-custom
-A DOCKER-USER -d fd00::/8 -m conntrack --ctstate NEW -j ufw6-docker-logging-deny" 6

printf 'ok: all docker_user_filtered cases\n'

# The "Docker vs firewall" check itself (fw.docker_bypass), on fake chains, networks and files:
# loaded from server-audit.sh with /etc/docker/daemon.json and /etc/default/ufw moved to a temp dir,
# so the host's own files are never read.
fake=$(mktemp -d); trap 'rm -rf "$fake"' EXIT
block=$(sed -n '/^# Is Docker prevented from bypassing the firewall?/,/^# ufw_rule_fields LINE/p' "$SCRIPT_DIR/server-audit.sh" \
    | sed -e '$d' -e "s#/etc/docker/daemon.json#$fake/daemon.json#g" -e "s#/etc/default/ufw#$fake/ufw#g")
eval "$(sed -n '/^docker_ipv6_networks() {/,/^}/p' "$SCRIPT_DIR/server-audit.sh")"
eval "docker_bypass_check() {
$block
}"
have() { return 0; }
systemctl() { return 0; }
iptables() { printf '%s\n' "$R4"; }
ip6tables() { [[ -n $R6 ]] || return 1; printf '%s\n' "$R6"; }   # R6 empty: no IPv6 DOCKER-USER chain
docker() {   # two networks; the second one has IPv6 when V6NET names it
    case "$1 $2" in
        "network ls") printf '%s\n' 1a2b 3c4d ;;
        "network inspect") printf '\n%s\n' "$V6NET" ;;
    esac
}
result() { GOT="$2"; GOT_MSG="$4"; GOT_FIX="${5:-}"; }
# shellcheck disable=SC2034  # IS_ROOT and UFW_ACTIVE are read by the check loaded with eval
IS_ROOT=1

check() {   # check STATUS MSG_PART LABEL: run the check with R4, R6, V6NET, UFW_ACTIVE and the fake files
    GOT="" GOT_MSG="" GOT_FIX=""
    docker_bypass_check
    if [[ "$GOT" != "$1" || "$GOT_MSG" != *"$2"* ]]; then
        printf 'not ok: fw.docker_bypass %s gave %s "%s", want %s with "%s"\n' "$3" "$GOT" "$GOT_MSG" "$1" "$2"
        exit 1
    fi
    printf 'ok: fw.docker_bypass %s gives %s\n' "$3" "$GOT"
}
UFW_ACTIVE=1 V6NET="" R4="-N DOCKER-USER
$UFW_DOCKER" R6=""
printf 'IPV6=yes\n' > "$fake/ufw"
check PASS "IPv4 only" "IPv4 rules, no IPv6 chain (Docker without ip6tables)"
R6="-N DOCKER-USER
$UFW_DOCKER6"
check PASS "over IPv4 and IPv6" "IPv4 and IPv6 rules"
V6NET=coolify
check PASS "over IPv4 and IPv6" "IPv4 and IPv6 rules, a network with IPv6"
R6="-N DOCKER-USER
-A DOCKER-USER -j RETURN"
V6NET=""
check WARN "no Docker network has IPv6 yet" "IPv6 rules missing, no network with IPv6"
V6NET=coolify
check FAIL "bypass UFW over IPv6" "IPv6 rules missing, a network with IPv6"
[[ "$GOT_MSG" == *"Docker networks with IPv6: coolify"* && "$GOT_FIX" == *"--only firewall"* ]] \
    || { printf 'not ok: the IPv6 FAIL names the network and the firewall step: "%s" / "%s"\n' "$GOT_MSG" "$GOT_FIX"; exit 1; }
printf 'IPV6=no\n' > "$fake/ufw"
check FAIL "bypass UFW over IPv6" "IPv6 rules missing with IPV6=no"
[[ "$GOT_FIX" == *"set IPV6=yes"* ]] || { printf 'not ok: with IPV6=no the fix says to set IPV6=yes: "%s"\n' "$GOT_FIX"; exit 1; }
printf 'ok: with IPV6=no the fix says to set IPV6=yes\n'
printf 'IPV6=yes\n' > "$fake/ufw"
printf '{ "ip6tables": false }\n' > "$fake/daemon.json"
check PASS "IPv4 only" "IPv6 rules missing, daemon.json sets ip6tables false"
rm -f "$fake/daemon.json"
R4="-N DOCKER-USER
-A DOCKER-USER -j RETURN"
check FAIL "bypass UFW over IPv4 and IPv6" "both families missing"
R6="-N DOCKER-USER
$UFW_DOCKER6"
V6NET=""
check FAIL "bypass UFW over IPv4 (" "IPv4 rules missing"
# shellcheck disable=SC2034  # read by the check
UFW_ACTIVE=0
check WARN "for IPv4 (and no active firewall)" "IPv4 rules missing, UFW off"
printf '{ "iptables": false }\n' > "$fake/daemon.json"
check PASS "iptables management disabled" "daemon.json sets iptables false"
printf 'ok: all fw.docker_bypass cases\n'
