#!/usr/bin/env bash
# shellcheck disable=SC2034   # LOG_FILE, DRY_RUN, ADMIN_IPS... are read by the sourced functions
# Tests how the firewall step tells its own UFW rules from the others and deletes those of earlier
# answers (issue #67), on sample "ufw show added" output: the tag, the comments and shapes of the
# versions before it, ufw's way of writing addresses, the wanted rules of a set of answers, the stale
# ones (the temporary SSH rules stay while a move of the SSH port is pending), then step_firewall and
# the plan with a fake ufw that keeps its rules in memory: failed or silent deletes, a rule of the
# operator in the place of a wanted one, and the state a failed automatic login check of --yes leaves
# (issue #65). Then the rule files, user.rules and user6.rules, on samples: how ufw_tuples reads them, a
# rule of the operator for one IP version or both (or that the files do not show), and step_firewall with
# a fake ufw that keeps its rules per IP version (issue #248). Last, the order of the rules (issue #247): a
# deny or reject rule of the operator that comes before a wanted SSH rule and refuses it (or several that
# do together), and the to-do whose commands put the SSH rule above it; an old rule of server-prep's that
# is the exception of such a rule (kept, with the to-do that keeps its sources in or refuses them); the
# warning once the delete of an old tailnet rule leaves what came in with it to such a rule; and UFW left
# off while such a rule, or one in the place of a wanted SSH rule, would refuse SSH. Throughout, an answer
# that is not applied, or such an exception, holds back only the rules of earlier answers on the SSH ports,
# decided by port (issue #249), with a last section on the rule files. No root needed, nothing on the host
# is touched.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! tmp="$(mktemp -d)" || [[ -z $tmp || ! -d $tmp ]]; then
    printf 'not ok: mktemp -d failed, no temporary directory for the UFW rule tests\n'
    exit 1
fi
trap 'rm -rf "$tmp"' EXIT

# Load the real functions without starting a run (see tests/exit-status.sh).
# shellcheck disable=SC1091
. "$SCRIPT_DIR/server-prep.sh" --yes
# Never the host's UFW files. Until the section on them, they are missing: the step goes by "ufw show
# added" alone, as in a dry run without root, which cannot read them.
UFW_DIR="$tmp/no-ufw"; UFW_DEFAULTS="$tmp/no-ufw/default-ufw"; UFW_PROC_IPV6="$tmp"
# Never the host's addresses either: the server's own addresses (ufw_read_own_addrs) are web-01's,
# 192.168.1.10 and 2001:db8::10, plus loopback and a link-local address, as `ip -o addr show` lists them.
FAKE_ADDRS=('1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever'
    '1: lo    inet6 ::1/128 scope host noprefixroute \       valid_lft forever preferred_lft forever'
    '2: eth0    inet 192.168.1.10/24 brd 192.168.1.255 scope global eth0\       valid_lft forever preferred_lft forever'
    '2: eth0    inet6 2001:db8::10/64 scope global \       valid_lft forever preferred_lft forever'
    '2: eth0    inet6 fe80::10/64 scope link \       valid_lft forever preferred_lft forever')
ip() { [[ $* == '-o addr show' && ${#FAKE_ADDRS[@]} -gt 0 ]] && printf '%s\n' "${FAKE_ADDRS[@]}"; return 0; }

fail() { printf 'not ok: %s\n' "$*"; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

# --- ufw_rule_split: one line of "ufw show added" ------------------------------------------------------
ufw_rule_split "ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'" ||
    fail 'ufw_rule_split: refused a rule with a comment'
[[ $UFW_R_SPEC == 'allow from 192.168.1.50 to any port 822 proto tcp' && $UFW_R_COMMENT == 'server-prep: ssh admin' ]] ||
    fail "ufw_rule_split: got '$UFW_R_SPEC' and '$UFW_R_COMMENT'"
ufw_rule_split 'ufw route allow 80/tcp' || fail 'ufw_rule_split: refused a rule without a comment'
[[ $UFW_R_SPEC == 'route allow 80/tcp' && -z $UFW_R_COMMENT ]] ||
    fail "ufw_rule_split: a rule without a comment gave '$UFW_R_SPEC' and '$UFW_R_COMMENT'"
for line in "Added user rules (see 'ufw status' for running firewall):" '(None)' ''; do
    ufw_rule_split "$line" && fail "ufw_rule_split: took '$line' for a rule"
done
pass 'ufw_rule_split reads the rule and its comment, and skips the header and "(None)"'

# --- ufw_rule_key: ufw keeps one rule per key ----------------------------------------------------------
check_key() {   # check_key SPEC WANT
    local got
    got="$(ufw_rule_key "$1")"
    [[ $got == "$2" ]] || fail "ufw_rule_key '$1': got '$got', want '$2'"
}
check_key 'limit 822/tcp' '822/tcp'
check_key 'allow 822/tcp' '822/tcp'
check_key 'allow log 80/tcp' '80/tcp'
check_key 'deny log-all 80/tcp' '80/tcp'
check_key 'route allow 80/tcp' 'route 80/tcp'
check_key 'allow from 192.168.1.50 to any port 822 proto tcp' 'from 192.168.1.50 to any port 822 proto tcp'
check_key 'allow in on tailscale0 to any port 822 proto tcp' 'in on tailscale0 to any port 822 proto tcp'
# ufw writes the log option after the direction and the interfaces (get_command in ufw's parser.py)
check_key 'allow in on tailscale0 log to any port 822 proto tcp' 'in on tailscale0 to any port 822 proto tcp'
check_key 'allow out log 80/tcp' 'out 80/tcp'
check_key 'deny out log-all to 192.0.2.10 port 25 proto tcp' 'out to 192.0.2.10 port 25 proto tcp'
check_key 'route allow in on eth0 out on docker0 log to any port 80 proto tcp' 'route in on eth0 out on docker0 to any port 80 proto tcp'
check_key 'allow in on log to any port 822 proto tcp' 'in on log to any port 822 proto tcp'
check_key 'allow in on eth0' 'in on eth0'
pass 'ufw_rule_key drops the action and the log option (after the direction and interfaces too), and keeps route apart'

# --- ufw_fw_owned: the tag, or a comment of a version before it on the shape it added -------------------
owned() {   # owned yes|no SPEC COMMENT
    local got=no
    ufw_fw_owned "$2" "$3" && got=yes
    [[ $got == "$1" ]] || fail "ufw_fw_owned '$2' # '$3': got $got, want $1"
}
# tagged: every comment the firewall step writes, whatever the shape
for c in ssh 'ssh admin' 'ssh panel' 'ssh tailscale' server-prep-temp 'server-prep-temp admin' \
    'server-prep-temp panel' 'server-prep-temp tailscale' http https http3 'docker http' 'docker https' \
    'docker http3' extra 'docker extra'; do
    owned yes 'allow 9999/tcp' "server-prep: $c"
done
# tagged, but not the firewall step's: Endlessh's rule, an unknown comment, an app profile, no space
owned no 'allow 22/tcp' 'server-prep: endlessh tarpit'
owned no 'allow 22/tcp' 'server-prep: something else'
owned no "allow from any to any app 'Nginx Full'" 'server-prep: http'
owned no 'allow 80/tcp' 'server-prep:http'
# without the tag: each comment of a version before it, on the shape it added
owned yes 'limit 822/tcp' ssh
owned yes 'limit 22/tcp' server-prep-temp
owned yes 'allow from 192.168.1.50 to any port 822 proto tcp' 'ssh admin'
owned yes 'allow from 198.51.100.0/24 to any port 22 proto tcp' 'server-prep-temp admin'
owned yes 'allow from 2001:db8::7 to any port 822 proto tcp' 'ssh admin'
owned yes 'allow from 203.0.113.10 to any port 822 proto tcp' 'ssh panel'
owned yes 'allow from 203.0.113.10 to any port 822 proto tcp' 'ssh coolify'
owned yes 'allow from 203.0.113.10 to any port 22 proto tcp' 'server-prep-temp coolify'
owned yes 'allow in on tailscale0 to any port 822 proto tcp' 'ssh tailscale'
owned yes 'allow in on tailscale0 to any port 22 proto tcp' 'server-prep-temp tailscale'
owned yes 'allow 80/tcp' http
owned yes 'allow 443/tcp' https
owned yes 'allow 443/udp' http3
owned yes 'route allow 80/tcp' 'docker http'
owned yes 'route allow 443/tcp' 'docker https'
owned yes 'route allow 443/udp' 'docker http3'
owned yes 'allow 8080/tcp' extra
owned yes 'allow 6000:6007/udp' extra
owned yes 'route allow 8080/tcp' 'docker extra'
# without the tag, a look-alike: a comment of the step on another shape, or another comment
owned no 'allow 8443/tcp' http
owned no 'allow 80/udp' http
owned no 'allow log 80/tcp' http
owned no 'allow out 80/tcp' http
owned no 'deny 80/tcp' http
owned no 'allow 80/tcp' 'docker http'
owned no 'route allow 80/tcp' http
owned no 'allow 822/tcp' ssh
owned no 'limit 822/udp' ssh
owned no 'allow from 192.168.1.50 to any port 822 proto tcp' ssh
owned no 'allow from 192.168.1.50 to any port 822' 'ssh admin'
owned no 'allow from 192.168.1.50 to any port 822:830 proto tcp' 'ssh admin'
owned no 'allow from 192.168.1.50 port 5000 to any port 822 proto tcp' 'ssh admin'
owned no 'allow in on eth0 to any port 822 proto tcp' 'ssh tailscale'
owned no 'allow 822/tcp' 'ssh admin'
owned no 'allow 8080' extra
owned no 'allow 8080/tcp' 'my app'
owned no 'allow 22/tcp' 'endlessh tarpit'
owned no 'allow 80/tcp' ''
owned no 'allow 80/tcp' 'HTTP'
pass 'ufw_fw_owned takes the tag with a comment of the firewall step, or such a comment on its own shape only'

# --- ufw_addr: addresses as ufw writes them --------------------------------------------------------------
check_addr() {   # check_addr ADDR WANT (empty: refused)
    local got status=0
    got="$(ufw_addr "$1")" || status=1
    if [[ -z $2 ]]; then
        [[ $status -eq 1 ]] || fail "ufw_addr '$1': got '$got', want a refusal"
    else
        [[ $status -eq 0 && $got == "$2" ]] || fail "ufw_addr '$1': got '$got' (status $status), want '$2'"
    fi
}
check_addr 192.168.1.50 192.168.1.50
check_addr 192.168.1.50/32 192.168.1.50
check_addr 192.168.1.50/255.255.255.255 192.168.1.50
check_addr 10.1.7.9/22 10.1.4.0/22
check_addr 198.51.100.0/24 198.51.100.0/24
check_addr 10.0.0.1/255.255.0.0 10.0.0.0/16
check_addr 10.0.0.1/255.0.255.0 ''
check_addr 0.0.0.0/0 ''
check_addr 192.168.001.050 ''
check_addr 192.0.2.256 ''
check_addr 192.0.2.1/33 ''
check_addr 192.0.2.1/024 ''
check_addr web-01.example.com ''
check_addr '' ''
if command -v python3 >/dev/null 2>&1; then
    check_addr 2001:DB8:0:0::7 2001:db8::7
    check_addr 2001:db8:0:0:0:0:0:7/128 2001:db8::7
    check_addr 2001:db8::1/64 2001:db8::1/64
    check_addr 2001:db8::/32 2001:db8::/32
    check_addr ::/0 ''
    check_addr 2001:db8::/129 ''
    check_addr 2001:db8:::1 ''
    pass 'ufw_addr writes IPv4 and IPv6 addresses and networks as ufw does, and refuses the rest'
else
    pass 'ufw_addr writes IPv4 addresses and networks as ufw does, and refuses the rest (no python3: IPv6 not checked)'
fi

# --- ufw_wanted_rules: the rules a set of answers asks for ------------------------------------------------
wanted() { printf '%s\n' "${UFW_WANT[@]}" | tr '\t' '#'; }
SSH_PORT=822; CURRENT_SSH_PORTS='822 '
ADMIN_IPS='192.168.1.50, 198.51.100.7/32'; PANEL_ACCESS=tailscale,public; PANEL_IP=192.168.1.50
EXPOSE_WEB=yes; EXTRA_PORTS='8080 51820/udp'
ufw_wanted_rules
want='allow from 192.168.1.50 to any port 822 proto tcp#server-prep: ssh admin
allow from 198.51.100.7 to any port 822 proto tcp#server-prep: ssh admin
allow in on tailscale0 to any port 822 proto tcp#server-prep: ssh tailscale
allow 80/tcp#server-prep: http
allow 443/tcp#server-prep: https
allow 443/udp#server-prep: http3
route allow 80/tcp#server-prep: docker http
route allow 443/tcp#server-prep: docker https
route allow 443/udp#server-prep: docker http3
allow 8080/tcp#server-prep: extra
route allow 8080/tcp#server-prep: docker extra
allow 51820/udp#server-prep: extra
route allow 51820/udp#server-prep: docker extra'
[[ $(wanted) == "$want" && $UFW_WANT_EXACT -eq 1 ]] ||
    fail "ufw_wanted_rules: got (exact $UFW_WANT_EXACT):"$'\n'"$(wanted)"$'\n'"want:"$'\n'"$want"
pass 'ufw_wanted_rules: tagged rules as ufw writes them, the panel IP once when it is an admin IP too'
# a move to 2222 keeps 22 open, rate-limited from anywhere without sources; the tunnel needs no rule
SSH_PORT=2222; CURRENT_SSH_PORTS='22 '; ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''
ufw_wanted_rules
[[ $(wanted) == $'limit 2222/tcp#server-prep: ssh\nlimit 22/tcp#server-prep: server-prep-temp' ]] ||
    fail "ufw_wanted_rules: a move without sources gave:"$'\n'"$(wanted)"
PANEL_ACCESS=cloudflared
ufw_wanted_rules
[[ ${#UFW_WANT[@]} -eq 0 ]] || fail "ufw_wanted_rules: the tunnel alone gave:"$'\n'"$(wanted)"
# an old SSH port that the answers open too (443 with EXPOSE_WEB, an EXTRA_PORTS entry), without SSH
# sources: the temporary rule has the key of the permanent one, and the permanent one takes its place,
# comment included. Phase B of the SSH step deletes the temporary rules: the port stays open.
CURRENT_SSH_PORTS='443 2222 '; SSH_PORT=822; PANEL_ACCESS=''; EXPOSE_WEB=yes; EXTRA_PORTS=2222
ufw_wanted_rules
want='limit 822/tcp#server-prep: ssh
allow 443/tcp#server-prep: https
allow 2222/tcp#server-prep: extra
allow 80/tcp#server-prep: http
allow 443/udp#server-prep: http3
route allow 80/tcp#server-prep: docker http
route allow 443/tcp#server-prep: docker https
route allow 443/udp#server-prep: docker http3
route allow 2222/tcp#server-prep: docker extra'
[[ $(wanted) == "$want" ]] ||
    fail "ufw_wanted_rules: an old SSH port the answers open gave:"$'\n'"$(wanted)"$'\n'"want:"$'\n'"$want"
# the rule in the place of a temporary one is that old port's SSH opening (ufw_ssh_opening), whatever its comment
[[ $(printf '%s\n' "${!UFW_WANT_SWAP[@]}" | sort) == $'allow 2222/tcp\nallow 443/tcp' ]] ||
    fail "ufw_want: the rules in the place of a temporary one are marked: ${!UFW_WANT_SWAP[*]}"
for c in 'yes|allow 443/tcp|server-prep: https' 'yes|allow 2222/tcp|server-prep: extra' 'yes|limit 822/tcp|server-prep: ssh' \
    'no|allow 80/tcp|server-prep: http' 'no|route allow 2222/tcp|server-prep: docker extra' 'no|route allow 443/tcp|server-prep: docker https'; do
    IFS='|' read -r w spec com <<<"$c"
    got=no; ufw_ssh_opening "$spec" "$com" && got=yes
    [[ $got == "$w" ]] || fail "ufw_ssh_opening '$spec' # '$com': got $got, want $w"
done
# answers that take no temporary rule's place (no move of the SSH port) drop the marks of the last ones
CURRENT_SSH_PORTS='822 '
ufw_wanted_rules
[[ ${#UFW_WANT_SWAP[@]} -eq 0 ]] || fail "ufw_wanted_rules: a new set of answers kept the marks of the last one: ${!UFW_WANT_SWAP[*]}"
CURRENT_SSH_PORTS='443 2222 '
# in either order: a temporary rule never takes the place of a permanent one
UFW_WANT=(); UFW_WANT_KEYS=(); UFW_WANT_SWAP=()
ufw_want ufw allow 2222/tcp comment 'server-prep: extra'
ufw_want ufw limit 2222/tcp comment 'server-prep: server-prep-temp'
[[ $(wanted) == 'allow 2222/tcp#server-prep: extra' && ${#UFW_WANT_SWAP[@]} -eq 0 ]] ||
    fail "ufw_want: a temporary rule after a permanent one with its key gave (${#UFW_WANT_SWAP[@]} marked):"$'\n'"$(wanted)"
# and between two permanent rules (SSH_PORT in EXTRA_PORTS), the first one stays
ufw_want ufw limit 2222/tcp comment 'server-prep: ssh'
[[ $(wanted) == 'allow 2222/tcp#server-prep: extra' ]] ||
    fail "ufw_want: a second permanent rule with the key of the first gave:"$'\n'"$(wanted)"
CURRENT_SSH_PORTS='22 '; SSH_PORT=2222; EXPOSE_WEB=no; EXTRA_PORTS=''; PANEL_ACCESS=cloudflared
ADMIN_IPS='192.168.1.50 office'
ufw_wanted_rules
[[ $UFW_WANT_EXACT -eq 0 && $UFW_WANT_BAD == 'office is not an IP address or network' ]] ||
    fail "ufw_wanted_rules: an ADMIN_IPS entry that is not an address gave exact $UFW_WANT_EXACT, '$UFW_WANT_BAD'"
# every address: ufw writes it "allow 822/tcp", for one IP version only, so it cannot be compared
ADMIN_IPS='0.0.0.0/0, ::/0'; PANEL_ACCESS=public; PANEL_IP=10.0.0.0/0.0.0.0
ufw_wanted_rules
want='0.0.0.0/0 is every address (leave ADMIN_IPS empty to open SSH to everyone, rate-limited); ::/0 is every address (leave ADMIN_IPS empty to open SSH to everyone, rate-limited); 10.0.0.0/0.0.0.0 is every address (leave ADMIN_IPS empty to open SSH to everyone, rate-limited)'
[[ $UFW_WANT_EXACT -eq 0 && $UFW_WANT_BAD == "$want" ]] ||
    fail "ufw_wanted_rules: /0 entries gave exact $UFW_WANT_EXACT, '$UFW_WANT_BAD'"
# an entry with a glob character goes to ufw as it is (the old loops let the shell expand it)
mkdir -p "$tmp/glob/web-01/tcp"
cd "$tmp/glob" || fail "cannot enter $tmp/glob"
ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; EXTRA_PORTS='*'
ufw_wanted_rules
cd "$SCRIPT_DIR" || fail "cannot enter $SCRIPT_DIR"
[[ $(wanted) == *$'\nallow */tcp#server-prep: extra\nroute allow */tcp#server-prep: docker extra' ]] ||
    fail "ufw_wanted_rules: EXTRA_PORTS='*' gave:"$'\n'"$(wanted)"
EXTRA_PORTS=''
pass 'ufw_wanted_rules: the temporary rules of the old port unless the answers open it (that rule is then its SSH opening), the limit rule without sources, nothing for the tunnel, no compare for a name or /0, no globbing'

# --- ufw_stale_rules: the rules of earlier answers ---------------------------------------------------------
# A server prepared by a version before the tag, then by this one, with rules of the operator
ADDED="Added user rules (see 'ufw status' for running firewall):
ufw limit 822/tcp comment 'ssh'
ufw allow from 203.0.113.4 to any port 822 proto tcp comment 'ssh admin'
ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'
ufw allow from 192.168.1.50 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'
ufw allow in on tailscale0 to any port 22 proto tcp comment 'server-prep-temp tailscale'
ufw allow 80/tcp comment 'http'
ufw route allow 80/tcp comment 'server-prep: docker http'
ufw allow 8443/tcp comment 'http'
ufw allow from 192.0.2.10 to any port 9100 proto tcp comment 'node exporter'
ufw allow 9000/tcp
ufw allow 22/tcp comment 'server-prep: endlessh tarpit'
ufw allow 8080/tcp comment 'server-prep: extra'"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''
EXPOSE_WEB=no; EXTRA_PORTS=8080/tcp
ufw_wanted_rules
got="$(ufw_stale_rules 0 <<<"$ADDED" | tr '\t' '#')"
want='limit 822/tcp#ssh
allow from 203.0.113.4 to any port 822 proto tcp#ssh admin
allow from 192.168.1.50 to any port 22 proto tcp#server-prep: server-prep-temp admin
allow in on tailscale0 to any port 22 proto tcp#server-prep-temp tailscale
allow 80/tcp#http
route allow 80/tcp#server-prep: docker http'
[[ $got == "$want" ]] || fail "ufw_stale_rules: got:"$'\n'"$got"$'\n'"want:"$'\n'"$want"
pass 'ufw_stale_rules: the old limit and admin rules, 80 and its route rule, the leftover temporary rules; never the operator, the look-alike or Endlessh'
got="$(ufw_stale_rules 1 <<<"$ADDED" | tr '\t' '#')"
want='limit 822/tcp#ssh
allow from 203.0.113.4 to any port 822 proto tcp#ssh admin
allow 80/tcp#http
route allow 80/tcp#server-prep: docker http'
[[ $got == "$want" ]] || fail "ufw_stale_rules: with a move pending, got:"$'\n'"$got"$'\n'"want:"$'\n'"$want"
pass 'ufw_stale_rules: while a move is pending, the temporary SSH rules stay, tagged or not'
# the same rule with another action (limit -> allow): the add replaces it, so it is not deleted
ADMIN_IPS=''; EXTRA_PORTS=''
ufw_wanted_rules
got="$(ufw_stale_rules 0 <<<"ufw allow 822/tcp comment 'server-prep: ssh'" | tr '\t' '#')"
[[ -z $got ]] || fail "ufw_stale_rules: a rule the add replaces (same key) was listed: $got"
got="$(ufw_stale_rules 0 <<<'(None)')"
[[ -z $got ]] || fail "ufw_stale_rules: no rule gave '$got'"
pass 'ufw_stale_rules: a rule with the key of a wanted one is replaced by the add, not deleted'

# --- ssh_move_pending: when the SSH step still needs the temporary rules -------------------------------------
ssh_listen_ports() { printf '%s' "$LISTEN"; }
systemctl() { [[ $* == *server-prep-ssh-rollback-* ]] && printf '%s' "$TIMERS"; return 0; }
pending() {   # pending yes|no LABEL
    local got=no
    ssh_move_pending && got=yes
    [[ $got == "$1" ]] || fail "ssh_move_pending $2: got $got, want $1"
}
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN='822 '; TIMERS=''
pending no 'with SSH on 822 only'
CURRENT_SSH_PORTS='22 '; pending yes 'when sshd is still set to 22 (a move this run starts)'
CURRENT_SSH_PORTS='22 822 '; pending yes 'in phase A (both ports)'
CURRENT_SSH_PORTS='822 '; LISTEN='822 22 '; pending yes 'when sshd still listens on 22 (an unfinished move)'
LISTEN='822 '; TIMERS='server-prep-ssh-rollback-20260101_000000.timer loaded active waiting'
pending yes 'while the SSH rollback timer is armed'
unset -f ssh_listen_ports systemctl
pass 'ssh_move_pending: an old port in the config or the listeners, or an armed rollback timer'

# --- step_firewall with a fake ufw that keeps its rules in memory ------------------------------------------
# FAKE_RULES holds the rules as "ufw show added" writes them (without "ufw "). An add replaces the rule
# with the same key, as ufw does; a delete needs the same words and comment; "BAD" in a rule fails it.
LOG_FILE="$tmp/run.log"
HAS_DOCKER=0
pkg_install() { :; }
backup_file() { :; }
crowdsec_in_docker_user() { return 0; }
ufw_state() { printf '%s\n' "${FAKE_RULES[@]}" | sha256sum; }
PENDING=1
real_move_pending="$(declare -f ssh_move_pending)"   # for the state a failed login check of --yes leaves
ssh_move_pending() { [[ $PENDING -eq 1 ]]; }
# ufw_ssh_ports (the SSH ports, whose rules of earlier answers the cleanup keeps while an answer that may let
# SSH in is not applied) reads the ports SSH listens on too: the ones in LISTEN, none unless a test sets it
LISTEN=''
ssh_listen_ports() { printf '%s' "$LISTEN"; }
fake_words() {   # fake_words WORDS...: FAKE_SPEC and FAKE_COMMENT from ufw's arguments
    FAKE_SPEC=""; FAKE_COMMENT=""
    while [[ $# -gt 0 ]]; do
        if [[ $1 == comment ]]; then FAKE_COMMENT="$2"; break; fi
        FAKE_SPEC+="${FAKE_SPEC:+ }$1"; shift
    done
}
fake_line() { printf '%s%s' "$FAKE_SPEC" "${FAKE_COMMENT:+ comment '$FAKE_COMMENT'}"; }
ufw() {
    local i key
    [[ $1 == --force ]] && shift
    CALLS+=("$*")
    case $1 in
        status)
            echo "Status: active"
            [[ ${2:-} == verbose ]] && echo "Default: deny (incoming), allow (outgoing), disabled (routed)"
            if [[ ${2:-} == numbered ]]; then
                for i in "${!FAKE_RULES[@]}"; do printf '[%2d] %s\n' $((i + 1)) "${FAKE_RULES[$i]}"; done
            fi
            return 0 ;;
        show)
            echo "Added user rules (see 'ufw status' for running firewall):"
            [[ ${#FAKE_RULES[@]} -gt 0 ]] && printf 'ufw %s\n' "${FAKE_RULES[@]}" || echo '(None)'
            return 0 ;;
        reload|enable|default) return 0 ;;
        delete|route)
            if [[ $1 == delete && $2 =~ ^[1-9][0-9]*$ ]]; then   # by number, as in ufw status numbered
                [[ $2 -le ${#FAKE_RULES[@]} ]] || { echo 'ERROR: Could not find rule'; return 1; }
                i=$(($2 - 1)); unset 'FAKE_RULES[i]'; FAKE_RULES=("${FAKE_RULES[@]}"); return 0
            elif [[ $1 == route && $2 == delete ]]; then fake_words route "${@:3}"
            elif [[ $1 == delete ]]; then fake_words "${@:2}"
            else fake_add "$@"; return; fi
            for i in "${!FAKE_RULES[@]}"; do
                [[ ${FAKE_RULES[$i]} == "$(fake_line)" ]] || continue
                unset 'FAKE_RULES[i]'; FAKE_RULES=("${FAKE_RULES[@]}"); return 0
            done
            echo 'Could not delete non-existent rule'; return 0 ;;
        *) fake_add "$@" ;;
    esac
}
fake_add() {
    local i
    fake_words "$@"
    [[ $FAKE_SPEC == *BAD* ]] && { echo 'ERROR: Bad port'; return 1; }
    key="$(ufw_rule_key "$FAKE_SPEC")"
    for i in "${!FAKE_RULES[@]}"; do
        ufw_rule_split "ufw ${FAKE_RULES[$i]}"
        [[ $(ufw_rule_key "$UFW_R_SPEC") == "$key" ]] || continue
        FAKE_RULES[i]="$(fake_line)"; return 0
    done
    FAKE_RULES+=("$(fake_line)")
}
rules() { printf '%s\n' "${FAKE_RULES[@]}"; }
fw() {   # fw LABEL WANT_STATUS: run step_firewall on FAKE_RULES
    local status=0
    STEP_CHANGED=0; STEP_NOTES=""; MANUAL_TODO=(); CALLS=(); UFW_RULES_RESTORE=0
    step_firewall > "$tmp/out" 2>&1 || status=$?
    [[ $status -eq $2 ]] || fail "step_firewall $1: status $status, want $2; notes: $STEP_NOTES"$'\n'"$(cat "$tmp/out")"
}
# The server of ufw_stale_rules, plus an operator rule with the key of a wanted one (8080/tcp)
mapfile -t FAKE_RULES < <(sed -n 's/^ufw //p' <<<"$ADDED" | grep -v '8080/tcp')
FAKE_RULES+=("allow 8080/tcp comment 'my app'")
DRY_RUN=0; PENDING=0
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; ADMIN_IPS='192.168.1.50 198.51.100.7'; PANEL_ACCESS=tailscale; PANEL_IP=''
EXPOSE_WEB=no; EXTRA_PORTS=8080/tcp

DRY_RUN=1
before="$(rules)"
fw 'dry run' 0
[[ $(rules) == "$before" ]] || fail "step_firewall: the dry run changed the rules:"$'\n'"$(rules)"
for want in '[dry-run] ufw --force delete limit 822/tcp comment ssh' \
    '[dry-run] ufw --force route delete allow 80/tcp comment server-prep: docker http' \
    '[dry-run] ufw --force delete allow from 203.0.113.4 to any port 822 proto tcp comment ssh admin'; do
    grep -qxF -- "  $want" "$tmp/out" || fail "step_firewall: the dry run does not print '$want':"$'\n'"$(cat "$tmp/out")"
done
[[ $STEP_NOTES == *'would delete 6 UFW rule(s) of earlier answers: limit 822/tcp (ssh);'* ]] ||
    fail "step_firewall: the dry run notes do not list what it would delete: $STEP_NOTES"
pass 'step_firewall: a dry run prints the deletes and lists them in its notes, and changes no rule'

DRY_RUN=0
fw 'real run' 0
want="allow from 192.0.2.10 to any port 9100 proto tcp comment 'node exporter'
allow 8443/tcp comment 'http'
allow 9000/tcp
allow 22/tcp comment 'server-prep: endlessh tarpit'
allow 8080/tcp comment 'my app'
allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'
allow from 198.51.100.7 to any port 822 proto tcp comment 'server-prep: ssh admin'
allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'
route allow 8080/tcp comment 'server-prep: docker extra'"
[[ $(sort <<<"$(rules)") == "$(sort <<<"$want")" ]] ||
    fail "step_firewall: after the run, the rules are:"$'\n'"$(rules)"$'\n'"want:"$'\n'"$want"
[[ $STEP_CHANGED -eq 1 ]] || fail 'step_firewall: a run that deleted rules is not CHANGED'
# every add comes before the first delete
first_delete=-1; last_add=-1
for i in "${!CALLS[@]}"; do
    case ${CALLS[$i]} in
        delete*|'route delete'*) [[ $first_delete -lt 0 ]] && first_delete=$i ;;
        allow*|limit*|'route allow'*) last_add=$i ;;
    esac
done
[[ $first_delete -gt $last_add ]] || fail "step_firewall: a delete came before an add: $(printf '%s; ' "${CALLS[@]}")"
for c in "${CALLS[@]}"; do
    [[ $c != 'allow 8080/tcp comment '* ]] || fail "step_firewall: replaced the operator's own 8080/tcp rule: $c"
done
[[ $STEP_NOTES == *"left as it is: allow 8080/tcp # my app"* ]] ||
    fail "step_firewall: the notes do not say the operator's 8080/tcp rule was left: $STEP_NOTES"
[[ $UFW_RULES_RESTORE -eq 1 ]] || fail 'step_firewall: UFW was on, but rollback.sh would not restore its rule files'
pass "step_firewall: adds first, then deletes only server-prep's rules of earlier answers; the operator's rules stay"

fw 're-run' 0
[[ $STEP_CHANGED -eq 0 ]] || fail "step_firewall: a re-run with the same answers is CHANGED: $STEP_NOTES"
[[ " ${CALLS[*]} " != *' delete '* ]] || fail "step_firewall: a re-run deleted rules: $(printf '%s; ' "${CALLS[@]}")"
pass 'step_firewall: a re-run with the same answers deletes nothing and is OK (already)'

# A move of the SSH port pending: the temporary rules of a later answer stay too
FAKE_RULES+=("allow from 203.0.113.9 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'")
PENDING=1
fw 'with a move pending' 0
rules | grep -qF '203.0.113.9 to any port 22' || fail 'step_firewall: deleted a temporary SSH rule while a move is pending'
PENDING=0
fw 'once the move is done' 0
! rules | grep -qF '203.0.113.9' || fail 'step_firewall: kept a temporary SSH rule once the move is done'
pass 'step_firewall: the temporary SSH rules stay while the move is pending, and go once it is done'

# An add that fails: nothing is deleted, the step fails and says why
FAKE_RULES+=("allow 9443/tcp comment 'server-prep: extra'")
EXTRA_PORTS='8080/tcp BAD/tcp'
fw 'with an add that fails' 1
rules | grep -qF '9443/tcp' || fail 'step_firewall: deleted rules although an add failed'
[[ $STEP_NOTES == *'rules of earlier answers kept: no new rule for BAD/tcp, route BAD/tcp'* && ${#MANUAL_TODO[@]} -gt 0 ]] ||
    fail "step_firewall: a failed add gave notes '$STEP_NOTES' and no todo"
# An ADMIN_IPS entry that is not an address: the comparison cannot hold, nothing is deleted
EXTRA_PORTS=8080/tcp; ADMIN_IPS='192.168.1.50 office'
fw 'with a name in ADMIN_IPS' 1
rules | grep -qF '9443/tcp' || fail 'step_firewall: deleted rules although an ADMIN_IPS entry is not an address'
[[ $STEP_NOTES == *'not an IP address or network'* ]] || fail "step_firewall: notes '$STEP_NOTES'"
pass 'step_firewall: when an add fails or an address cannot be compared, it deletes nothing and fails'

# A delete that fails: the step fails and the todo names the rule
ADMIN_IPS=192.168.1.50
real_run="$(declare -f run)"
run() { [[ $* == *' delete '* ]] && return 1; "$@" >> "$LOG_FILE" 2>&1; }
fw 'with a delete that fails' 1
[[ ${MANUAL_TODO[*]} == *'allow 9443/tcp'* ]] || fail "step_firewall: the todo of a failed delete is '${MANUAL_TODO[*]}'"
# ufw exits 0 on a delete that matches no rule ("Could not delete non-existent rule"): the rule is still
# there when the step reads the rules again
run() { [[ $* == *' delete '* ]] && return 0; "$@" >> "$LOG_FILE" 2>&1; }
fw 'with a delete that removes nothing' 1
[[ ${MANUAL_TODO[*]} == *'allow 9443/tcp'* && $STEP_NOTES != *'deleted '* ]] ||
    fail "step_firewall: a delete that removed nothing gave notes '$STEP_NOTES' and todo '${MANUAL_TODO[*]}'"
eval "$real_run"
pass 'step_firewall: a failed delete, or one that removes nothing, fails the step, and the todo names the rule'

# UFW off before the run: rollback.sh keeps the run's rules (old files restored on a UFW that stays
# on could block SSH)
real_status="$(declare -f ufw_status)"
ufw_status() { echo 'Status: inactive'; }
fw 'with UFW off' 0
[[ $UFW_RULES_RESTORE -eq 0 ]] || fail 'step_firewall: UFW was off, but rollback.sh would restore its rule files'
eval "$real_status"
pass 'step_firewall: with UFW off before the run, rollback.sh does not restore the rule files'

# A rule that is not the firewall step's holds the place of a wanted one: it stays. With the same action
# the answer holds (a note that says whose rule it is); with another one (the operator's deny where the
# answers open 80), a warning and a to-do with the command that applies the answers.
FAKE_RULES=("allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'" 'deny 80/tcp'
    "allow 22/tcp comment 'server-prep: endlessh tarpit'")
ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=yes; EXTRA_PORTS=22/tcp; PENDING=0
fw 'with the operator deny rule on 80/tcp' 0
rules | grep -qx 'deny 80/tcp' || fail "step_firewall: changed the operator's deny 80/tcp:"$'\n'"$(rules)"
rules | grep -qx "allow 22/tcp comment 'server-prep: endlessh tarpit'" || fail "step_firewall: changed the Endlessh rule:"$'\n'"$(rules)"
for c in "${CALLS[@]}"; do
    [[ $c != 'allow 80/tcp '* && $c != 'allow 22/tcp '* ]] || fail "step_firewall: replaced a rule that is not its own: $c"
done
grep -qF "the answers ask for 'allow 80/tcp', but a UFW rule without the server-prep tag is in its place and stays: deny 80/tcp" "$tmp/out" ||
    fail "step_firewall: no warning for the deny rule on 80/tcp:"$'\n'"$(cat "$tmp/out")"
[[ ${MANUAL_TODO[*]} == *"sudo ufw allow 80/tcp comment 'server-prep: http'"* ]] ||
    fail "step_firewall: the todo does not give the command that applies the answers: ${MANUAL_TODO[*]}"
[[ $STEP_NOTES == *'not applied: allow 80/tcp'* && $STEP_NOTES != *'80/443 open'* ]] ||
    fail "step_firewall: the notes of a 80/tcp held by a deny rule are '$STEP_NOTES'"
[[ $STEP_NOTES == *"the endlessh step's UFW rule left as it is: allow 22/tcp # server-prep: endlessh tarpit"* &&
    $STEP_NOTES == *'extra port 22/tcp'* && $STEP_NOTES != *'without the server-prep tag left as it is: allow 22/tcp'* ]] ||
    fail "step_firewall: the notes of the Endlessh rule on an extra port are '$STEP_NOTES'"
[[ ${#MANUAL_TODO[@]} -eq 2 ]] || fail "step_firewall: want the deny rule's todo and Docker's, got: $(printf '%s | ' "${MANUAL_TODO[@]}")"
EXPOSE_WEB=no
pass "step_firewall: a rule in the place of a wanted one stays; one that contradicts the answers gets a warning and a to-do"

# Issue #249: a wanted rule that is not applied holds back only the deletes that may close SSH, decided
# by port. ufw_ssh_ports: SSH_PORT, the ports sshd is set to and those SSH listens on. ufw_ssh_rule: tcp
# or every protocol, on every port, an SSH port, or a range or list that holds one; never a route rule
# (they filter the traffic the host forwards, not SSH to the host); a rule it cannot read (an app
# profile) counts.
SSH_PORT=822; CURRENT_SSH_PORTS='22 822 '; LISTEN='822 2222 '
[[ $(ufw_ssh_ports) == '822 22 2222 ' ]] || fail "ufw_ssh_ports: got '$(ufw_ssh_ports)', want '822 22 2222 '"
ssh_rule() {   # ssh_rule yes|no SPEC: SPEC may let SSH in on 822 or 2222
    local got=no
    ufw_ssh_rule "$2" '822 2222 ' && got=yes
    [[ $got == "$1" ]] || fail "ufw_ssh_rule '$2' on the SSH ports 822 and 2222: got $got, want $1"
}
for spec in 'limit 822/tcp' 'allow log 822/tcp' 'allow 822' 'allow 2000:2300/tcp' 'allow 80,443,2222/tcp' \
    'allow from 192.168.1.50 to any port 822 proto tcp' 'allow from 2001:db8::50 to any port 2222 proto tcp' \
    'allow in on tailscale0 to any port 822 proto tcp' 'allow to 192.168.1.50 port 800:900' 'allow from 192.168.1.0/24' \
    'allow from 203.0.113.10 port 4000 proto tcp' 'allow in on eth0' 'allow OpenSSH'; do
    ssh_rule yes "$spec"
done
for spec in 'allow 80/tcp' 'allow 822/udp' 'allow 2223:2300/tcp' 'allow 80,443/tcp' 'route allow 822/tcp' \
    'route allow 2000:2300/tcp' 'allow from 192.168.1.50 to any port 8220 proto tcp' \
    'allow from 192.168.1.50 port 822 to any port 9100 proto tcp' 'allow from 192.168.1.50 to any port 822 proto udp'; do
    ssh_rule no "$spec"
done
pass 'ufw_ssh_rule: by port (ranges and lists too) and protocol, never a route rule; ufw_ssh_ports: the SSH ports of the run'
# ufw_ssh_opening, for a wanted rule that is not applied: an SSH rule (its comment), or the rule that took the
# place of an old SSH port's temporary rule (ufw_want: "allow 443/tcp" and "allow 2222/tcp" while SSH moves from
# 443 and 2222 without SSH sources). With SSH sources, the temporary rules have a source, so nothing takes their
# place, and an extra port on an SSH port is no SSH opening: the SSH rules of the answers say whether SSH is open
# there. Never a range or list that holds an SSH port, another protocol or a route rule.
ssh_opening() {   # ssh_opening yes|no SPEC COMMENT: with the wanted rules of the answers as they are now
    local got=no
    ufw_ssh_opening "$2" "$3" && got=yes
    [[ $got == "$1" ]] || fail "ufw_ssh_opening '$2' # $3 (ADMIN_IPS='$ADMIN_IPS', SSH from '$CURRENT_SSH_PORTS'): got $got, want $1"
}
SSH_PORT=822; CURRENT_SSH_PORTS='443 2222 '; ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=yes
EXTRA_PORTS='2222 2000:2300/tcp'
ufw_wanted_rules
ssh_opening yes 'limit 822/tcp' 'server-prep: ssh'
ssh_opening yes 'allow 443/tcp' 'server-prep: https'
ssh_opening yes 'allow 2222/tcp' 'server-prep: extra'
ssh_opening no 'allow 2000:2300/tcp' 'server-prep: extra'
ssh_opening no 'allow 443/udp' 'server-prep: http3'
ssh_opening no 'route allow 2222/tcp' 'server-prep: docker extra'
ssh_opening no 'allow 80/tcp' 'server-prep: http'
ADMIN_IPS=192.168.1.50
ufw_wanted_rules
ssh_opening yes 'allow from 192.168.1.50 to any port 822 proto tcp' 'server-prep: ssh admin'
ssh_opening yes 'allow from 192.168.1.50 to any port 2222 proto tcp' 'server-prep: server-prep-temp admin'
ssh_opening no 'allow 443/tcp' 'server-prep: https'
ssh_opening no 'allow 2222/tcp' 'server-prep: extra'
CURRENT_SSH_PORTS='822 '; EXTRA_PORTS=822
ufw_wanted_rules
ssh_opening no 'allow 822/tcp' 'server-prep: extra'
ADMIN_IPS=''; EXPOSE_WEB=no; EXTRA_PORTS=''
pass "ufw_ssh_opening: an SSH rule, or the rule in the place of an old SSH port's temporary one (no SSH sources); never an extra port beside the SSH rules, a range, another protocol or a route rule"

# The operator's deny 80/tcp where the answers open 80 (EXPOSE_WEB=yes), and an admin address removed from
# ADMIN_IPS: deleting the rules of earlier answers cannot close SSH, so the SSH rule of that address goes,
# in the plan, the dry run and the run. The warning and to-do about 80 stay, and the step result follows
# the deletes.
FAKE_RULES=("allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    "allow from 203.0.113.10 to any port 822 proto tcp comment 'server-prep: ssh admin'" 'deny 80/tcp')
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN='822 '; ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''
EXPOSE_WEB=yes; EXTRA_PORTS=''; PENDING=0
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'                        allow from 203.0.113.10 to any port 822 proto tcp  # server-prep: ssh admin'* &&
    $out != *'earlier answers stay'* && $out != *'keeps'* ]] ||
    fail "ufw_plan_cleanup with the operator's deny 80/tcp and a removed admin address: the plan is:"$'\n'"$out"
DRY_RUN=1
fw "dry run with the operator's deny 80/tcp and a removed admin address" 0
grep -qxF '  [dry-run] ufw --force delete allow from 203.0.113.10 to any port 822 proto tcp comment server-prep: ssh admin' "$tmp/out" ||
    fail "step_firewall: the dry run does not delete the SSH rule of a removed admin address:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw "with the operator's deny 80/tcp and a removed admin address" 0
! rules | grep -qF 203.0.113.10 ||
    fail "step_firewall: kept the SSH rule of a removed admin address because of the operator's deny 80/tcp:"$'\n'"$(rules)"
rules | grep -qx 'deny 80/tcp' || fail "step_firewall: changed the operator's deny 80/tcp:"$'\n'"$(rules)"
grep -qF "the answers ask for 'allow 80/tcp', but a UFW rule without the server-prep tag is in its place and stays: deny 80/tcp" "$tmp/out" ||
    fail "step_firewall: no warning for the deny rule on 80/tcp:"$'\n'"$(cat "$tmp/out")"
[[ ${MANUAL_TODO[*]} == *"sudo ufw allow 80/tcp comment 'server-prep: http'"* && ${MANUAL_TODO[*]} != *'earlier answers'* &&
    $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow from 203.0.113.10 to any port 822 proto tcp (server-prep: ssh admin)'* &&
    $STEP_NOTES != *'earlier answers kept'* ]] ||
    fail "step_firewall with the operator's deny 80/tcp and a removed admin address: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
pass "step_firewall: a rule of the operator's on another port than SSH's no longer holds back the cleanup; its warning and to-do stay"

# An old SSH port that the answers open too (443 with EXPOSE_WEB, no SSH sources, a move pending): the
# https rule takes the place of its temporary rule (ufw_want), so it is that port's SSH opening, whatever
# its comment. With the operator's deny 443/tcp in its place, the rules of earlier answers on an SSH port
# stay, those on other ports go, and the step fails.
FAKE_RULES=('deny 443/tcp' "allow from 203.0.113.10 to any port 443 proto tcp comment 'server-prep: ssh admin'"
    "allow 8080/tcp comment 'server-prep: extra'" "route allow 8080/tcp comment 'server-prep: docker extra'")
SSH_PORT=822; CURRENT_SSH_PORTS='443 '; LISTEN='443 '; ADMIN_IPS=''; EXPOSE_WEB=yes; EXTRA_PORTS=''; PENDING=1
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'                        allow 8080/tcp  # server-prep: extra'* &&
    $out == *'                        route allow 8080/tcp  # server-prep: docker extra'* &&
    $out == *'Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822, 443: a UFW rule the firewall step does not manage blocks allow 443/tcp'* &&
    $out != *'port 443 proto tcp  #'* && $out != *'SSH rules among them'* ]] ||
    fail "ufw_plan_cleanup with the operator's deny 443/tcp on the old SSH port: the plan is:"$'\n'"$out"
fw "with the operator's deny 443/tcp on the old SSH port" 1
rules | grep -qxF "allow from 203.0.113.10 to any port 443 proto tcp comment 'server-prep: ssh admin'" ||
    fail "step_firewall: deleted a rule of earlier answers on the old SSH port 443:"$'\n'"$(rules)"
rules | grep -qx 'deny 443/tcp' || fail "step_firewall: changed the operator's deny 443/tcp:"$'\n'"$(rules)"
! rules | grep -qF 8080 || fail "step_firewall: kept the 8080 rules of earlier answers:"$'\n'"$(rules)"
[[ $STEP_NOTES == *'UFW rules of earlier answers kept: not applied: allow 443/tcp; kept on the SSH port(s) 822, 443: allow from 203.0.113.10 to any port 443 proto tcp (server-prep: ssh admin)'* &&
    $STEP_NOTES == *'deleted 2 UFW rule(s) of earlier answers: allow 8080/tcp (server-prep: extra); route allow 8080/tcp (server-prep: docker extra)'* &&
    ${MANUAL_TODO[*]} == *'earlier answers on the SSH port(s) 822, 443 stay while allow 443/tcp is not applied'* ]] ||
    fail "step_firewall with the operator's deny 443/tcp on the old SSH port: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
# The same with an EXTRA_PORTS entry that is the old SSH port 2222: the extra rule takes the place of its
# temporary rule too. A range that holds it never does (ufw_want swaps on an equal key): the section on the
# rule files tries the operator's deny of such a range.
FAKE_RULES=('deny 2222/tcp' "allow from 203.0.113.10 to any port 2222 proto tcp comment 'server-prep: ssh admin'"
    "allow 80/tcp comment 'server-prep: http'")
SSH_PORT=822; CURRENT_SSH_PORTS='2222 '; LISTEN='2222 '; ADMIN_IPS=''; EXPOSE_WEB=no; EXTRA_PORTS=2222; PENDING=1
fw "with the operator's deny 2222/tcp on an extra port that is the old SSH port" 1
rules | grep -qxF "allow from 203.0.113.10 to any port 2222 proto tcp comment 'server-prep: ssh admin'" ||
    fail "step_firewall with the operator's deny 2222/tcp: deleted a rule of earlier answers on the old SSH port 2222:"$'\n'"$(rules)"
! rules | grep -qF '80/tcp' || fail "step_firewall with the operator's deny 2222/tcp: kept 80/tcp of earlier answers:"$'\n'"$(rules)"
[[ $STEP_NOTES == *"not applied: allow 2222/tcp; kept on the SSH port(s) 822, 2222: allow from 203.0.113.10 to any port 2222"* ]] ||
    fail "step_firewall with the operator's deny 2222/tcp: notes '$STEP_NOTES'"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0
pass "step_firewall: a rule of the operator's on an old SSH port that the answers open (443 or an extra port) keeps the rules of earlier answers on the SSH ports"

# The operator's deny rule holds the place of a wanted SSH rule: SSH was open to everyone (rate-limited),
# and ADMIN_IPS now asks to allow the address the operator denies. That answer is not applied and is on
# an SSH port, so the rules of earlier answers on the SSH ports stay: the old SSH rule (deleting it would
# leave no SSH opening), in the plan, the dry run and the run, and the step fails. Once the deny rule is
# gone, the next run applies the answer and deletes the old rule. SSH listens on 822 only (LISTEN).
FAKE_RULES=("limit 822/tcp comment 'server-prep: ssh'" 'deny from 192.168.1.50 to any port 822 proto tcp')
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN='822 '; ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0
before="$(rules)"
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"Firewall cleanup .. none, the rules of earlier answers stay: a UFW rule the firewall step does not manage blocks allow from 192.168.1.50 to any port 822 proto tcp"* &&
    $out != *'limit 822/tcp  #'* ]] ||
    fail "ufw_plan_cleanup with the operator deny rule on an SSH source: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run with the operator deny rule on an SSH source' 1
grep -qF '[dry-run] ufw --force delete' "$tmp/out" && fail "step_firewall: the dry run would delete a rule although an SSH answer is not applied:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with the operator deny rule on an SSH source' 1
[[ $(rules) == "$before" ]] ||
    fail "step_firewall: changed the rules although an SSH answer is not applied:"$'\n'"$(rules)"
[[ " ${CALLS[*]} " != *' delete '* ]] || fail "step_firewall: deleted rules although an SSH answer is not applied: $(printf '%s; ' "${CALLS[@]}")"
[[ $STEP_NOTES == *'UFW rules of earlier answers kept: not applied: allow from 192.168.1.50 to any port 822 proto tcp'* &&
    ${MANUAL_TODO[*]} == *"sudo ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"* ]] ||
    fail "step_firewall with the operator deny rule on an SSH source: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
FAKE_RULES=("limit 822/tcp comment 'server-prep: ssh'")
fw 'once the operator deny rule is gone' 0
[[ $(rules) == "allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'" ]] ||
    fail "step_firewall once the operator deny rule is gone: the rules are:"$'\n'"$(rules)"
LISTEN=''
pass "step_firewall: while a rule that is not server-prep's blocks a wanted SSH rule, the rules of earlier answers on the SSH ports stay and the step fails"

# Any rule of the operator's with another action in the place of a wanted SSH rule holds back the
# cleanup on the SSH ports, an allow or a limit too: "ufw show added" prints a rule for one IP version
# ("allow from ::/0 to any port 822 proto tcp", or from 0.0.0.0/0) like a rule for both ("allow
# 822/tcp"), so its key does not prove that the opening the answers ask for is there for IPv4 and IPv6.
# The rules of earlier answers on an SSH port stay and the step fails, with ufw_keep_held's warning and
# to-do; a rule with the same action does not. SSH listens on 822 only (LISTEN).
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN='822 '; ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0
for a in deny reject allow limit; do
    out="$(ufw_wanted_rules; ufw_unapplied <<<"ufw $a from 192.168.1.50 to any port 822 proto tcp")"
    case $a in
        allow) want='' ;;
        *) want='allow from 192.168.1.50 to any port 822 proto tcp' ;;
    esac
    [[ $out == "$want" ]] || fail "ufw_unapplied with the operator's $a rule on the wanted key: '$out', want '$want'"
done
# The operator's allow 822/tcp (maybe IPv6 only) where the answers ask for limit (no SSH sources), an
# admin address of earlier answers, and 80 of earlier answers (EXPOSE_WEB went from yes to no): the SSH
# rule of the admin address stays (port 822), the 80 rules go (issue #249)
FAKE_RULES=('allow 822/tcp' "allow from 203.0.113.4 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    "allow 80/tcp comment 'server-prep: http'" "route allow 80/tcp comment 'server-prep: docker http'")
ADMIN_IPS=''
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822: a UFW rule the firewall step does not manage blocks limit 822/tcp"* &&
    $out == *'                        route allow 80/tcp  # server-prep: docker http'* && $out != *'port 822 proto tcp  #'* &&
    $out != *'SSH rules among them'* ]] ||
    fail "ufw_plan_cleanup with the operator's allow 822/tcp: the plan is:"$'\n'"$out"
fw "with the operator's allow 822/tcp where limit is wanted" 1
[[ $(rules) == "allow 822/tcp"$'\n'"allow from 203.0.113.4 to any port 822 proto tcp comment 'server-prep: ssh admin'" ]] ||
    fail "step_firewall with the operator's allow 822/tcp: the rules are:"$'\n'"$(rules)"
grep -qF "the answers ask for 'limit 822/tcp', but a UFW rule without the server-prep tag is in its place and stays: allow 822/tcp" "$tmp/out" ||
    fail "step_firewall: no warning for the operator's allow 822/tcp where limit is wanted:"$'\n'"$(cat "$tmp/out")"
[[ ${MANUAL_TODO[*]} == *"sudo ufw limit 822/tcp comment 'server-prep: ssh'"* &&
    $STEP_NOTES == *'UFW rules of earlier answers kept: not applied: limit 822/tcp'* ]] ||
    fail "step_firewall with the operator's allow 822/tcp: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
# The operator's limit from the admin where the answers ask to allow it, and an admin source removed:
# the removed source keeps its rule until the answer applies
FAKE_RULES=("allow from 203.0.113.4 to any port 822 proto tcp comment 'server-prep: ssh admin'" 'limit from 192.168.1.50 to any port 822 proto tcp')
ADMIN_IPS=192.168.1.50
before="$(rules)"
fw "with the operator's limit from the admin where allow is wanted" 1
[[ $(rules) == "$before" ]] ||
    fail "step_firewall with the operator's limit from the admin: the rules are:"$'\n'"$(rules)"
# The operator's deny from the admin where the answers ask to allow it, and only 80 of earlier answers:
# no rule of earlier answers is on an SSH port, so none is kept, the 80 rules go and the step result
# follows the deletes; ufw_keep_held's warning and to-do stay (issue #249)
FAKE_RULES=('deny from 192.168.1.50 to any port 822 proto tcp' "allow 80/tcp comment 'server-prep: http'"
    "route allow 80/tcp comment 'server-prep: docker http'")
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'                        allow 80/tcp  # server-prep: http'* && $out != *'keeps'* && $out != *'SSH rules among them'* ]] ||
    fail "ufw_plan_cleanup with the operator's deny from the admin and no SSH rule of earlier answers: the plan is:"$'\n'"$out"
fw "with the operator's deny from the admin and no SSH rule of earlier answers" 0
[[ $(rules) == 'deny from 192.168.1.50 to any port 822 proto tcp' ]] ||
    fail "step_firewall with the operator's deny from the admin and no SSH rule of earlier answers: the rules are:"$'\n'"$(rules)"
[[ ${MANUAL_TODO[*]} == *"sudo ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"* &&
    ${MANUAL_TODO[*]} != *'earlier answers'* && $STEP_NOTES == *'deleted 2 UFW rule(s) of earlier answers'* &&
    $STEP_NOTES != *'earlier answers kept'* ]] ||
    fail "step_firewall with the operator's deny from the admin and no SSH rule of earlier answers: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
# The same action in the place of a wanted rule is the wanted opening: the cleanup goes on
FAKE_RULES=("allow from 203.0.113.4 to any port 822 proto tcp comment 'server-prep: ssh admin'" 'allow from 192.168.1.50 to any port 822 proto tcp')
fw "with the operator's allow from the admin where allow is wanted" 0
[[ $(rules) == 'allow from 192.168.1.50 to any port 822 proto tcp' ]] ||
    fail "step_firewall with the operator's allow from the admin: the rules are:"$'\n'"$(rules)"
ADMIN_IPS=''; LISTEN=''
pass "step_firewall: a rule of another action in the place of a wanted SSH rule (an allow where limit is wanted too) holds back the cleanup on the SSH ports, and fails the step when it keeps a rule there"

# The operator's rule with the log option holds the key of a wanted rule as well: ufw writes the option
# after the interface, and its add would replace the operator's rule (ufw's match ignores the log type)
FAKE_RULES=('allow in on tailscale0 log to any port 822 proto tcp')
ADMIN_IPS=''; PANEL_ACCESS=tailscale; EXTRA_PORTS=''
fw 'with a logged operator rule on tailscale0' 0
[[ $(rules) == 'allow in on tailscale0 log to any port 822 proto tcp' ]] ||
    fail "step_firewall: changed the operator's logged tailscale0 rule:"$'\n'"$(rules)"
for c in "${CALLS[@]}"; do
    [[ $c != 'allow in on tailscale0 '* ]] || fail "step_firewall: replaced the operator's logged tailscale0 rule: $c"
done
[[ $STEP_NOTES == *'without the server-prep tag left as it is: allow in on tailscale0 log to any port 822 proto tcp'* ]] ||
    fail "step_firewall: the notes of a logged operator rule on tailscale0 are '$STEP_NOTES'"
pass "step_firewall: the operator's rule with the log option after its interface stays"

# SSH moves from 443 and 2222, which the answers open too (EXPOSE_WEB, EXTRA_PORTS), without SSH
# sources. The firewall step puts the permanent rules in the place of the temporary ones of an earlier
# run, and phase B of the SSH step, which deletes the temporary rules by number, leaves both ports open.
FAKE_RULES=("limit 443/tcp comment 'server-prep: server-prep-temp'" "limit 2222/tcp comment 'server-prep: server-prep-temp'")
SSH_PORT=822; CURRENT_SSH_PORTS='443 2222 '; ADMIN_IPS=''; PANEL_ACCESS=''; EXPOSE_WEB=yes; EXTRA_PORTS=2222; PENDING=1
fw 'with an old SSH port the answers open' 0
[[ $STEP_NOTES == *'80/443 open'* && $STEP_NOTES == *'extra port 2222/tcp'* ]] ||
    fail "step_firewall: the notes of an old SSH port the answers open are '$STEP_NOTES'"
sshd() { printf 'port 822\n'; }
ssh_listen_ports() { printf '822 '; }
ssh_close_old_ports || fail 'ssh_close_old_ports: failed with SSH on 822 only'
unset -f sshd
ssh_listen_ports() { printf '%s' "$LISTEN"; }
want="limit 822/tcp comment 'server-prep: ssh'
allow 443/tcp comment 'server-prep: https'
allow 2222/tcp comment 'server-prep: extra'
allow 80/tcp comment 'server-prep: http'
allow 443/udp comment 'server-prep: http3'
route allow 80/tcp comment 'server-prep: docker http'
route allow 443/tcp comment 'server-prep: docker https'
route allow 443/udp comment 'server-prep: docker http3'
route allow 2222/tcp comment 'server-prep: docker extra'"
[[ $(sort <<<"$(rules)") == "$(sort <<<"$want")" ]] ||
    fail "step_firewall + phase B: an old SSH port the answers open left:"$'\n'"$(rules)"$'\n'"want:"$'\n'"$want"
CURRENT_SSH_PORTS='822 '; PENDING=0
fw 'once SSH is on 822 only' 0
[[ $STEP_CHANGED -eq 0 && " ${CALLS[*]} " != *' delete '* ]] ||
    fail "step_firewall: the re-run after the move changed the rules: $(printf '%s; ' "${CALLS[@]}")"
EXPOSE_WEB=no; EXTRA_PORTS=''
pass 'step_firewall: an old SSH port the answers open (443, an extra port) stays open once phase B deletes the temporary rules'

# A run with --yes whose automatic login check failed (issue #65) stops in phase A: sshd set to and
# listening on the old port 22 and on 822, the temporary UFW rules of 22 kept, and the rollback timer
# armed (it puts the SSH configuration from before the run back after 10 minutes). A firewall re-run
# then, with the real ssh_move_pending (sshd -T as preflight reads it, the listeners and the timer
# faked), keeps every temporary rule of 22, even one for an address the answers no longer have, and
# still deletes the other rules of earlier answers. Once the timer has put SSH back on 22 alone, they
# stay too. They go only once SSH is on 822 alone with no timer: the move is finished.
eval "$real_move_pending"
ssh_listen_ports() { printf '%s' "$LISTEN"; }
systemctl() { [[ $* == *server-prep-ssh-rollback-* ]] && printf '%s' "$TIMERS"; return 0; }
temp_rules=("allow from 192.168.1.50 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'"
    "allow from 203.0.113.4 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'")
temp_kept() {   # temp_kept LABEL: both temporary rules of 22 and the SSH rule of 822 are still there
    local r
    for r in "${temp_rules[@]}" "allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"; do
        rules | grep -qxF -- "$r" || fail "step_firewall $1: deleted '$r':"$'\n'"$(rules)"
    done
}
FAKE_RULES=("allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    "${temp_rules[@]}" "allow 80/tcp comment 'server-prep: http'")
SSH_PORT=822; ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''
CURRENT_SSH_PORTS='22 822 '; LISTEN='22 822 '
TIMERS="server-prep-ssh-rollback-20261115_120000.timer loaded active waiting"
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'allow 80/tcp  # server-prep: http'* && $out != *'port 22 '* && $out != *'SSH rules among them'* ]] ||
    fail "ufw_plan_cleanup after a failed login check of --yes: the plan lists a temporary SSH rule, or not 80/tcp:"$'\n'"$out"
fw 'after a failed login check of --yes (phase A, timer armed)' 0
temp_kept 'after a failed login check of --yes (phase A, timer armed)'
! rules | grep -qF '80/tcp' || fail 'step_firewall after a failed login check of --yes: kept the 80/tcp rule of earlier answers'
[[ $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow 80/tcp'* ]] ||
    fail "step_firewall after a failed login check of --yes: notes '$STEP_NOTES'"
CURRENT_SSH_PORTS='22 '; LISTEN='22 '; TIMERS=''
out="$(ufw_plan_cleanup 2>&1)"
[[ $out != *'port 22 '* && $out != *'SSH rules among them'* ]] ||
    fail "ufw_plan_cleanup once the rollback timer put SSH back on 22: the plan lists a temporary SSH rule:"$'\n'"$out"
fw 'once the rollback timer put SSH back on 22' 0
temp_kept 'once the rollback timer put SSH back on 22'
[[ " ${CALLS[*]} " != *' delete '* ]] || fail "step_firewall once the rollback timer put SSH back on 22: deleted $(printf '%s; ' "${CALLS[@]}")"
CURRENT_SSH_PORTS='822 '; LISTEN='822 '
fw 'once the move to 822 is finished' 0
! rules | grep -qF 'port 22 ' || fail "step_firewall once the move is finished: kept a temporary SSH rule:"$'\n'"$(rules)"
unset -f systemctl temp_kept
ssh_move_pending() { [[ $PENDING -eq 1 ]]; }
LISTEN=''
pass 'step_firewall after a failed login check of --yes: the temporary rules of the old SSH port stay until the move is finished'

# --- the plan: what the firewall step will delete ------------------------------------------------------------
mapfile -t FAKE_RULES < <(sed -n 's/^ufw //p' <<<"$ADDED")
ADMIN_IPS=192.168.1.50; EXTRA_PORTS=8080/tcp; PANEL_ACCESS=''; PENDING=0
out="$(ufw_plan_cleanup 2>&1)"
for want in '  Firewall cleanup .. deletes the UFW rules server-prep added for earlier answers:' \
    '                        limit 822/tcp  # ssh' \
    '                        route allow 80/tcp  # server-prep: docker http' \
    'SSH rules among them'; do
    [[ $out == *"$want"* ]] || fail "ufw_plan_cleanup: no '$want' in:"$'\n'"$out"
done
[[ $out != *8443* && $out != *9100* && $out != *endlessh* ]] || fail "ufw_plan_cleanup: lists a rule that is not server-prep's:"$'\n'"$out"
FAKE_RULES=("allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'")
[[ -z $(ufw_plan_cleanup 2>&1) ]] || fail "ufw_plan_cleanup: printed lines with nothing to delete: $(ufw_plan_cleanup 2>&1)"
pass 'ufw_plan_cleanup lists the rules to delete, warns about SSH rules, and prints nothing otherwise'

# --- the rule files: a rule for one IP version or both (issue #248) ------------------------------------------
# "ufw show added" prints a rule for one IP version ("limit from ::/0 to any port 822 proto tcp") like a
# rule for both ("limit 822/tcp"), once. The "### tuple ###" lines of user.rules (IPv4) and user6.rules
# (IPv6) tell them apart. The tuples below are the lines ufw 0.36.2 writes for these rules
# (_write_rules in its backend_iptables.py), comments in hex.
UFW_DIR="$tmp/ufw"; UFW_DEFAULTS="$tmp/ufw/default-ufw"; UFW_PROC_IPV6="$tmp"
mkdir -p "$UFW_DIR" || fail "cannot create $UFW_DIR"
hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
write_rules() {   # write_rules FILE TUPLE...: a rule file with these tuples, laid out as ufw writes it
    local t
    {
        printf '*filter\n:ufw-user-input - [0:0]\n:ufw-user-output - [0:0]\n:ufw-user-forward - [0:0]\n'
        printf ':ufw-user-limit - [0:0]\n:ufw-user-limit-accept - [0:0]\n### RULES ###\n'
        for t in "${@:2}"; do printf '\n### tuple ### %s\n-A ufw-user-input -p tcp -j ACCEPT\n' "$t"; done
        printf '\n### END RULES ###\n\n### LOGGING ###\n-A ufw-user-limit -j REJECT\n### END LOGGING ###\nCOMMIT\n'
    } > "$1"
}
v6_is() {   # v6_is yes|no LABEL: ufw_ipv6_on
    local got=no
    ufw_ipv6_on && got=yes
    [[ $got == "$1" ]] || fail "ufw_ipv6_on $2: got $got, want $1"
}
printf '# /etc/default/ufw\nIPV6=yes\nDEFAULT_INPUT_POLICY="DROP"\n' > "$UFW_DEFAULTS"
printf 'ENABLED=yes\nLOGLEVEL=low\n' > "$UFW_DIR/ufw.conf"
v6_is yes 'with IPV6=yes'
printf 'IPV6="YES"\n' > "$UFW_DEFAULTS"; v6_is yes 'with IPV6="YES"'
printf 'IPV6=yes   \n' > "$UFW_DEFAULTS"; v6_is yes 'with spaces after the value (ufw strips the line)'
printf '#IPV6=yes\nIPV6=no\n' > "$UFW_DEFAULTS"; v6_is no 'with IPV6=no'
printf 'IPV6=yes # on\n' > "$UFW_DEFAULTS"; v6_is no 'with a comment after the value (ufw reads "yes # on")'
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"; printf 'IPV6=no\n' >> "$UFW_DIR/ufw.conf"; v6_is no 'with IPV6=no in ufw.conf, read last'
printf 'ENABLED=yes\n' > "$UFW_DIR/ufw.conf"
# the key in any case, the value lowercased, quotes stripped; a line without a value is no setting, so
# an earlier one stays (_get_defaults matches ^\w+="?\w+"? first)
printf 'ipv6="Yes"\n' > "$UFW_DEFAULTS"; v6_is yes 'with ipv6="Yes"'
printf "IPV6='yes'\n" > "$UFW_DEFAULTS"; v6_is no "with IPV6='yes' (ufw's pattern takes double quotes only)"
printf "IPV6=yes'\n" > "$UFW_DEFAULTS"; v6_is yes "with IPV6=yes' (ufw strips both kinds of quote from the value)"
printf '#IPV6=yes\nIPV6=\n' > "$UFW_DEFAULTS"; v6_is no 'with no IPV6 setting'
printf 'IPV6=yes\nIPV6=\n IPV6=no\n' > "$UFW_DEFAULTS"; v6_is yes 'with an empty or indented IPV6 line after IPV6=yes'
printf 'IPV6=yes=no\n' > "$UFW_DEFAULTS"; v6_is yes 'with a second "=" (ufw reads the value up to it)'
rm -f "$UFW_DEFAULTS"; v6_is no 'without /etc/default/ufw'
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"
UFW_PROC_IPV6="$tmp/none"; v6_is no 'on a kernel without IPv6'
UFW_PROC_IPV6="$tmp"
pass 'ufw_ipv6_on reads IPV6 as ufw does, and needs a kernel with IPv6'

# --- ufw_tuples: the rules ufw applies, from its files
write_rules "$UFW_DIR/user.rules" \
    "allow tcp 822 0.0.0.0/0 any 192.168.1.50 in comment=$(hex 'server-prep: ssh admin')" \
    'route:allow_log-all tcp 80 0.0.0.0/0 any 0.0.0.0/0 in_eth0!out_docker0' \
    'allow tcp 80,443 0.0.0.0/0 any 0.0.0.0/0 Nginx%20Full - in' \
    'allow tcp 822' \
    "deny tcp 25 192.168.1.50 any 0.0.0.0/0 out comment=$(hex $'tab\tx')" \
    "reject udp 53 0.0.0.0/0 any 203.0.113.10 comment=$(hex 'café')" \
    'allow tcp 9 0.0.0.0/0 any 0.0.0.0/0 in-eth0' \
    'allow_debug tcp 10 0.0.0.0/0 any 0.0.0.0/0 in'
write_rules "$UFW_DIR/user6.rules" 'limit tcp 822 ::/0 any ::/0 in' \
    "allow_log tcp 822 ::/0 any 2001:db8::/32 in_tailscale0 comment=$(hex 'server-prep: ssh tailscale')"
want4='4|allow|-|-|tcp|822|0.0.0.0/0|any|192.168.1.50|in|-|-|-|-|server-prep: ssh admin
4|allow|route|log-all|tcp|80|0.0.0.0/0|any|0.0.0.0/0|in|eth0|docker0|-|-|
4|allow|-|-|tcp|80,443|0.0.0.0/0|any|0.0.0.0/0|in|-|-|Nginx Full|-|
4|deny|-|-|tcp|25|192.168.1.50|any|0.0.0.0/0|out|-|-|-|-|tab x
4|reject|-|-|udp|53|0.0.0.0/0|any|203.0.113.10|in|-|-|-|-|café'
want6='6|limit|-|-|tcp|822|::/0|any|::/0|in|-|-|-|-|
6|allow|-|log|tcp|822|::/0|any|2001:db8::/32|in|tailscale0|-|-|-|server-prep: ssh tailscale'
got="$(ufw_tuples | tr '\t' '|')"
[[ $got == "$want4"$'\n'"$want6" ]] || fail "ufw_tuples: got:"$'\n'"$got"$'\n'"want:"$'\n'"$want4"$'\n'"$want6"
pass 'ufw_tuples: one line per rule, user.rules then user6.rules in file order, comments decoded, the tuples ufw skips left out'
printf 'IPV6=no\n' > "$UFW_DEFAULTS"
got="$(ufw_tuples | tr '\t' '|')"
[[ $got == "$want4" ]] || fail "ufw_tuples with IPV6=no: got:"$'\n'"$got"
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"
mv "$UFW_DIR/user6.rules" "$UFW_DIR/user6.keep"
got="$(ufw_tuples)" && fail "ufw_tuples: user6.rules missing with IPV6=yes, but it printed:"$'\n'"$got"
[[ -z $got ]] || fail "ufw_tuples: printed lines although user6.rules is missing: $got"
mv "$UFW_DIR/user6.keep" "$UFW_DIR/user6.rules"; mv "$UFW_DIR/user.rules" "$UFW_DIR/user.keep"
got="$(ufw_tuples)" && fail "ufw_tuples: user.rules missing, but it printed:"$'\n'"$got"
mv "$UFW_DIR/user.keep" "$UFW_DIR/user.rules"
pass 'ufw_tuples: user.rules only with IPV6=no; nothing, and false, when a file ufw reads is missing'

# --- ufw_held_state: what the files say of a wanted rule an operator's rule holds
held_is() {   # held_is STATE WANT HELD LABEL [WANT_COMMENT]: ufw_held_state on the files as they are now
    local got
    ufw_tuples_now
    got="$(ufw_held_state "$2" "$3" "${5:-}")"
    [[ $got == "$1" ]] || fail "ufw_held_state $4: got '$got', want '$1'"
}
L4='limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in'; L6='limit tcp 822 ::/0 any ::/0 in'
write_rules "$UFW_DIR/user.rules"; write_rules "$UFW_DIR/user6.rules" "$L6"
held_is 'add 4' 'limit 822/tcp' 'limit 822/tcp' 'with the operator limit for IPv6 only'
[[ $(ufw_half_spec 'limit 822/tcp' 4) == 'limit from 0.0.0.0/0 to any port 822 proto tcp' ]] ||
    fail "ufw_half_spec 'limit 822/tcp' 4: got '$(ufw_half_spec 'limit 822/tcp' 4)'"
write_rules "$UFW_DIR/user.rules" "$L4"; write_rules "$UFW_DIR/user6.rules"
held_is 'add 6' 'limit 822/tcp' 'limit 822/tcp' 'with the operator limit for IPv4 only (from 0.0.0.0/0)'
write_rules "$UFW_DIR/user6.rules" "$L6"
held_is same 'limit 822/tcp' 'limit 822/tcp' 'with the operator limit for both'
# the operator's rule for one IP version, server-prep's own for the other (the step added it at an earlier run)
write_rules "$UFW_DIR/user.rules" "$L4 comment=$(hex 'server-prep: ssh')"
held_is 'same 6' 'limit 822/tcp' 'limit 822/tcp' "with server-prep's limit for IPv4 and the operator limit for IPv6"
write_rules "$UFW_DIR/user.rules" "$L4"; write_rules "$UFW_DIR/user6.rules" "$L6 comment=$(hex 'server-prep: ssh')"
held_is 'same 4' 'limit 822/tcp' 'limit 822/tcp' "with the operator limit for IPv4 and server-prep's limit for IPv6"
# server-prep's rule for IPv4 with another comment than the wanted rule's: the temporary one of a move that
# could not finish (phase B deletes it by number), or an old comment without the tag. The step adds the
# wanted rule for IPv4 again, which gives it the wanted comment, as the add of a rule nobody holds does.
T4="$L4 comment=$(hex 'server-prep: server-prep-temp')"
write_rules "$UFW_DIR/user.rules" "$T4"; write_rules "$UFW_DIR/user6.rules" "$L6"
held_is 'add 4' 'limit 822/tcp' 'limit 822/tcp' "with server-prep's temporary limit for IPv4 and the operator limit for IPv6" 'server-prep: ssh'
held_is 'same 6' 'limit 822/tcp' 'limit 822/tcp' "with server-prep's temporary limit for IPv4, wanted as such" 'server-prep: server-prep-temp'
held_is 'same 6' 'limit 822/tcp' 'limit 822/tcp' "with server-prep's temporary limit for IPv4, no wanted comment given"
write_rules "$UFW_DIR/user.rules" "$L4 comment=$(hex ssh)"
held_is 'add 4' 'limit 822/tcp' 'limit 822/tcp' "with server-prep's limit of a version before the tag for IPv4" 'server-prep: ssh'
write_rules "$UFW_DIR/user.rules" "$T4"; write_rules "$UFW_DIR/user6.rules" 'deny tcp 822 ::/0 any ::/0 in'
held_is 'other 6 add 4' 'limit 822/tcp' 'deny 822/tcp' "with server-prep's temporary limit for IPv4 and the operator deny for IPv6" 'server-prep: ssh'
held_is 'other 6' 'limit 822/tcp' 'deny 822/tcp' "with server-prep's temporary limit for IPv4, wanted as such, and the operator deny for IPv6" 'server-prep: server-prep-temp'
write_rules "$UFW_DIR/user6.rules" "$L6 comment=$(hex 'server-prep: ssh')"
# files that show server-prep's own rules alone with the key (the operator's rule is gone since ufw show
# added ran): nothing tells which IP versions it covers, so the answer is not applied, whatever its action
write_rules "$UFW_DIR/user.rules" "$L4 comment=$(hex 'server-prep: ssh')"
held_is unseen 'limit 822/tcp' 'allow 822/tcp' "when the files show server-prep's own rules alone, with another action"
held_is unseen 'limit 822/tcp' 'limit 822/tcp' "when the files show server-prep's own rules alone"
write_rules "$UFW_DIR/user.rules" "$L4"; write_rules "$UFW_DIR/user6.rules" "$L6"
# IPV6=no: ufw reads user.rules alone, so the IPv4 rule is the whole answer, whatever user6.rules holds
write_rules "$UFW_DIR/user6.rules" 'deny tcp 822 ::/0 any ::/0 in'
printf 'IPV6=no\n' > "$UFW_DEFAULTS"
held_is same 'limit 822/tcp' 'limit 822/tcp' 'with IPV6=no and the operator limit in user.rules'
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"
held_is 'other 6' 'limit 822/tcp' 'limit 822/tcp' 'with the operator limit for IPv4 and a deny for IPv6'
# another action for one IP version and no rule for the other: the step still adds the wanted rule there
write_rules "$UFW_DIR/user.rules"; write_rules "$UFW_DIR/user6.rules" 'deny tcp 822 ::/0 any ::/0 in'
held_is 'other 6 add 4' 'limit 822/tcp' 'deny 822/tcp' 'with the operator deny for IPv6 only'
write_rules "$UFW_DIR/user6.rules" 'allow tcp 822 ::/0 any ::/0 in'
held_is 'other 6 add 4' 'limit 822/tcp' 'allow 822/tcp' 'with the operator allow for IPv6 only where limit is wanted'
write_rules "$UFW_DIR/user.rules" 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in'
held_is other 'limit 822/tcp' 'deny 822/tcp' 'with the operator deny for IPv4 and an allow for IPv6'
write_rules "$UFW_DIR/user.rules" 'limit tcp 822 0.0.0.0/0 any 192.168.1.50 in'
held_is other 'allow from 192.168.1.50 to any port 822 proto tcp' 'limit from 192.168.1.50 to any port 822 proto tcp' \
    'with a source address (one IP version) and the operator limit'
# ufw show added lists the IPv4 rules first: ufw_held_rules names the deny, whatever its place
UFW_WANT=($'limit 822/tcp\tserver-prep: ssh'); UFW_WANT_KEYS=('822/tcp')
write_rules "$UFW_DIR/user.rules" 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in'; write_rules "$UFW_DIR/user6.rules" "$L6"
got="$(ufw_unapplied <<<$'ufw deny 822/tcp\nufw limit 822/tcp')"
[[ $got == 'limit 822/tcp' ]] || fail "ufw_unapplied with the operator deny for IPv4 and limit for IPv6: '$got'"
got="$(ufw_held_rules <<<$'ufw deny 822/tcp\nufw limit 822/tcp' | tr '\t' '#')"
[[ $got == 'limit 822/tcp#server-prep: ssh#deny 822/tcp#' ]] || fail "ufw_held_rules with two rules on one key: '$got'"
got="$(ufw_held_rules <<<$'ufw limit 822/tcp\nufw deny 822/tcp' | tr '\t' '#')"
[[ $got == 'limit 822/tcp#server-prep: ssh#deny 822/tcp#' ]] || fail "ufw_held_rules with two rules on one key, the deny last: '$got'"
# rules of other keys before the operator's: each differs from the wanted rule's key in one field only
# (port, protocol, route, interface, direction, destination, source, source port, app profile to or from)
write_rules "$UFW_DIR/user.rules" 'allow tcp 80 0.0.0.0/0 any 0.0.0.0/0 in' 'allow udp 822 0.0.0.0/0 any 0.0.0.0/0 in' \
    'route:allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 in' 'allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_eth0' \
    'allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 out' 'allow tcp 822 192.168.1.9 any 0.0.0.0/0 in' \
    'allow tcp 822 0.0.0.0/0 any 192.168.1.9 in' 'allow tcp 822 0.0.0.0/0 2222 0.0.0.0/0 in' \
    'allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 OpenSSH - in' 'allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 - OpenSSH in'
write_rules "$UFW_DIR/user6.rules" "$L6"
held_is 'add 4' 'limit 822/tcp' 'limit 822/tcp' 'with rules of other keys first'
# a rule the step manages in the other IP version (an extra port of earlier answers): its add replaces it
write_rules "$UFW_DIR/user.rules" "allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: extra')"
held_is 'add 4' 'limit 822/tcp' 'limit 822/tcp' 'with an extra port rule of server-prep for IPv4 and the operator limit for IPv6'
# a rule of a version before the tag counts as the step's too (ufw_fw_owned), a logged one of the operator not
write_rules "$UFW_DIR/user.rules" "limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex ssh)"
write_rules "$UFW_DIR/user6.rules" 'allow_log tcp 822 ::/0 any ::/0 in'
ufw_tuples_now
[[ $(ufw_want_halves 'limit 822/tcp') == $'4 limit 1 ssh\n6 allow 0' ]] ||
    fail "ufw_want_halves with an old server-prep rule and a logged operator rule: '$(ufw_want_halves 'limit 822/tcp')'"
# the other shapes the firewall step adds: tailscale0, route, a source address. Rules of other keys
# beside them: in on tailscale0 and out on docker0, a route rule out on docker0.
write_rules "$UFW_DIR/user.rules" 'route:allow tcp 80 0.0.0.0/0 any 0.0.0.0/0 in' 'allow tcp 822 0.0.0.0/0 any 192.168.1.50 in' \
    'allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0!out_docker0'
write_rules "$UFW_DIR/user6.rules" 'allow tcp 822 ::/0 any ::/0 in_tailscale0' 'route:allow tcp 80 ::/0 any ::/0 out_docker0'
held_is 'add 4' 'allow in on tailscale0 to any port 822 proto tcp' 'allow in on tailscale0 to any port 822 proto tcp' 'on tailscale0 for IPv6 only'
[[ $(ufw_half_spec 'allow in on tailscale0 to any port 822 proto tcp' 4) == 'allow in on tailscale0 from 0.0.0.0/0 to any port 822 proto tcp' ]] ||
    fail "ufw_half_spec on tailscale0: got '$(ufw_half_spec 'allow in on tailscale0 to any port 822 proto tcp' 4)'"
held_is 'add 6' 'route allow 80/tcp' 'route allow 80/tcp' 'with a route rule for IPv4 only'
[[ $(ufw_half_spec 'route allow 80/tcp' 6) == 'route allow from ::/0 to any port 80 proto tcp' ]] ||
    fail "ufw_half_spec for a route rule: got '$(ufw_half_spec 'route allow 80/tcp' 6)'"
[[ $(ufw_want_halves 'allow from 192.168.1.50 to any port 822 proto tcp') == '4 allow 0' ]] ||
    fail "ufw_want_halves with a source address: '$(ufw_want_halves 'allow from 192.168.1.50 to any port 822 proto tcp')'"
ufw_half_spec 'allow from 192.168.1.50 to any port 822 proto tcp' 6 >/dev/null && fail 'ufw_half_spec took a rule with a source address'
# an operator's rule with a log option, named for one IP version: ufw writes the option after the action,
# or after "in on IFACE" (get_command in its parser.py)
for c in 'allow in on tailscale0 log to any port 822 proto tcp|6|allow in on tailscale0 log from ::/0 to any port 822 proto tcp' \
    'limit log-all 822/tcp|4|limit log-all from 0.0.0.0/0 to any port 822 proto tcp' \
    'route deny log 80/tcp|6|route deny log from ::/0 to any port 80 proto tcp'; do
    IFS='|' read -r spec v want <<<"$c"
    [[ $(ufw_half_spec "$spec" "$v") == "$want" ]] || fail "ufw_half_spec '$spec' $v: got '$(ufw_half_spec "$spec" "$v")', want '$want'"
done
ufw_spec_fields 'deny log from 192.168.1.50 to any port 822 proto tcp' &&
    [[ $UFW_F_ACTION == deny && $UFW_F_LOG == log && $UFW_F_SRC == 192.168.1.50 && $UFW_F_PORT == 822 && $UFW_F_PROTO == tcp ]] ||
    fail "ufw_spec_fields with a log option and a source address: action $UFW_F_ACTION, log $UFW_F_LOG, source $UFW_F_SRC"
ufw_want_halves 'allow */tcp' >/dev/null && fail 'ufw_want_halves took a rule of another shape'
printf 'IPV6=no\n' > "$UFW_DEFAULTS"; ufw_tuples_now
ufw_want_halves 'allow from 2001:db8::/32 to any port 822 proto tcp' >/dev/null && fail 'ufw_want_halves took an IPv6 rule with IPV6=no'
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"
# files that can be read but show no rule of the operator with the key (they changed since ufw show added
# ran, or ufw wrote it another way): unseen, not applied. With IPV6=no, an IPv6-only rule is not read.
write_rules "$UFW_DIR/user.rules"; write_rules "$UFW_DIR/user6.rules"
held_is unseen 'limit 822/tcp' 'limit 822/tcp' 'when the files show no such rule'
held_is unseen 'allow in on tailscale0 to any port 822 proto tcp' 'allow in on tailscale0 to any port 822 proto tcp' 'on tailscale0, when the files show no such rule'
write_rules "$UFW_DIR/user6.rules" "$L6"; printf 'IPV6=no\n' > "$UFW_DEFAULTS"
held_is unseen 'limit 822/tcp' 'limit 822/tcp' 'with IPV6=no and the operator limit in user6.rules alone'
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"; write_rules "$UFW_DIR/user6.rules"
# a wanted rule with a source address: ufw show added names the address, so its IP version, and the actions
# are enough, whatever the files show
held_is same 'allow from 2001:db8::1 to any port 822 proto tcp' 'allow from 2001:db8::1 to any port 822 proto tcp' 'with a source address the files do not show'
held_is other 'allow from 2001:db8::1 to any port 822 proto tcp' 'deny from 2001:db8::1 to any port 822 proto tcp' 'with a source address the files do not show, and another action'
# a shape the step never adds: by the actions alone
held_is same 'allow out 25/tcp' 'allow out 25/tcp' 'for an out rule'
# files that cannot be read: ufw cannot read them either, so "ufw show added" fails and lists nothing (a
# dry run without root). The fake ufw of the tests can: by the actions alone, as before.
mv "$UFW_DIR/user.rules" "$UFW_DIR/user.keep"
held_is same 'limit 822/tcp' 'limit 822/tcp' 'when user.rules cannot be read'
held_is other 'limit 822/tcp' 'allow 822/tcp' 'when user.rules cannot be read, with another action'
ufw_want_halves 'limit 822/tcp' >/dev/null && fail 'ufw_want_halves answered although user.rules cannot be read'
mv "$UFW_DIR/user.keep" "$UFW_DIR/user.rules"
# the samples of #221's report-only fix (which this one replaces), as states: another action in user.rules
# is not the opening the answers ask for there, a log option is; a route rule and an interface rule; an
# app profile rule (9 fields) on the same port is not the route rule's
write_rules "$UFW_DIR/user.rules" 'allow_log tcp 822 0.0.0.0/0 any 0.0.0.0/0 in'
write_rules "$UFW_DIR/user6.rules" "$L6 comment=$(hex my)"
held_is 'other 4' 'limit 822/tcp' 'allow log 822/tcp' 'with the operator logged allow for IPv4 and limit for IPv6'
write_rules "$UFW_DIR/user.rules" 'limit_log-all tcp 822 0.0.0.0/0 any 0.0.0.0/0 in'
held_is same 'limit 822/tcp' 'limit log-all 822/tcp' 'with the operator limit log-all for IPv4 and limit for IPv6'
write_rules "$UFW_DIR/user.rules" 'route:allow tcp 80 0.0.0.0/0 any 0.0.0.0/0 in' 'allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0'
write_rules "$UFW_DIR/user6.rules" 'allow any 80 ::/0 any ::/0 Nginx%20Full - in' 'allow tcp 822 ::/0 any ::/0 in_tailscale0'
held_is 'add 6' 'route allow 80/tcp' 'route allow 80/tcp' 'with a route rule for IPv4 and an app profile rule on 80 for IPv6'
held_is same 'allow in on tailscale0 to any port 822 proto tcp' 'allow in on tailscale0 to any port 822 proto tcp' 'on tailscale0 for both'
printf 'IPV6=no\n' > "$UFW_DEFAULTS"
held_is same 'route allow 80/tcp' 'route allow 80/tcp' 'with IPV6=no and the route rule in user.rules'
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"
pass 'ufw_held_state: same, other, add the IP version the rule of the operator lacks, or unseen (not in the files); by the actions alone for a source address or when the files cannot be read'

# --- ufw_stale_near: a rule of earlier answers that a wanted rule missing in one IP version would leave
near() {   # near yes|no WANT VERSIONS STALE_SPEC: ufw_stale_near on one rule of earlier answers
    local got=no
    ufw_stale_near "$2" "$3" <<<"$4"$'\tserver-prep: extra' && got=yes
    [[ $got == "$1" ]] || fail "ufw_stale_near '$2' '$3' with '$4': got $got, want $1"
}
near yes 'limit 822/tcp' 6 'allow from 2001:db8::7 to any port 822 proto tcp'
near no 'limit 822/tcp' 4 'allow from 2001:db8::7 to any port 822 proto tcp'
near no 'limit 822/tcp' 6 'allow from 192.168.1.50 to any port 822 proto tcp'
near yes 'limit 822/tcp' 4 'allow from 192.168.1.50 to any port 822 proto tcp'
near yes 'limit 822/tcp' 6 'allow in on tailscale0 to any port 822 proto tcp'
near yes 'limit 822/tcp' 6 'route allow 800:900/tcp'
near no 'limit 822/tcp' 6 'allow 823:900/tcp'
near no 'limit 822/tcp' 6 'allow 822/udp'
near no 'limit 822/tcp' 6 'allow 80/tcp'
near yes 'allow 6000:6007/tcp' '4 6' 'allow 6007/tcp'
near yes 'limit 822/tcp' 6 'allow 80,822/tcp'   # a shape ufw_spec_fields cannot read
near no 'limit 822/tcp' 6 'allow log 80/tcp'
ufw_stale_near 'limit 822/tcp' 6 <<<'' && fail 'ufw_stale_near: true with no rule of earlier answers'
pass 'ufw_stale_near: a rule of earlier answers on a port of the wanted rule, with its protocol, in a missing IP version (or of a shape it cannot read)'

# --- step_firewall with a fake ufw that keeps its rules per IP version
# FAKE4 and FAKE6 hold the rules of each IP version as "ufw show added" prints them, and every change
# writes them to user.rules and user6.rules as ufw does. "from 0.0.0.0/0" or an IPv4 source goes to IPv4
# alone, "from ::/0" or an IPv6 source to IPv6 alone, any other rule to both (IPv4 alone with IPV6=no).
# An add replaces the rule with the same key in each of its IP versions; a delete needs the same words and
# comment, as ufw does (a rule without a comment stays when the delete names one, and a delete without a
# comment takes the rule whatever its comment); "status numbered" numbers the IPv4 rules, then the IPv6
# ones, "delete N" deletes that one rule, and "insert N" puts a rule of one IP version at that number
# (issue #247), or skips it when a rule has its key there. FAKE_SKIP="6:limit"
# leaves out the IPv6 half of a limit rule and exits 0, as ufw does on a kernel that cannot rate-limit
# IPv6 ("Skipping unsupported IPv6 'limit' rule"); "4:limit" the IPv4 half. An add whose words hold
# FAKE_FAIL fails in every IP version. FAKE_UP=0: UFW is off until "ufw --force enable". A rule in FAKE_HIDE
# ("VERSION LINE") is left out of the rule files while "ufw show added" still lists it, as when the files
# changed between the two reads.
FAKE4=(); FAKE6=(); FAKE_V6=1; FAKE_SKIP=""; FAKE_FAIL=""; FAKE_UP=1; FAKE_HIDE=()
fake_v6() {   # fake_v6 yes|no: IPV6 in the defaults file
    printf 'IPV6=%s\n' "$1" > "$UFW_DEFAULTS"
    FAKE_V6=0; [[ $1 == yes ]] && FAKE_V6=1
}
fake_norm() {   # fake_norm WORDS...: FAKE_SPEC, FAKE_COMMENT (fake_words) as ufw show added prints them, FAKE_VERS
    local any='^((route )?[a-z]+( in on [^ ]+)?) from (0\.0\.0\.0/0|::/0) (to any port .+)$'
    local short='^((route )?[a-z]+) to any port ([0-9:]+) proto ([a-z]+)$' src=' from ([^ ]+) '
    fake_words "$@"
    FAKE_VERS=4; [[ $FAKE_V6 -eq 1 ]] && FAKE_VERS='4 6'
    if [[ $FAKE_SPEC =~ $any ]]; then
        FAKE_VERS=4; [[ ${BASH_REMATCH[4]} == ::/0 ]] && FAKE_VERS=6
        FAKE_SPEC="${BASH_REMATCH[1]} ${BASH_REMATCH[5]}"
        [[ $FAKE_SPEC =~ $short ]] && FAKE_SPEC="${BASH_REMATCH[1]} ${BASH_REMATCH[3]}/${BASH_REMATCH[4]}"
    elif [[ $FAKE_SPEC =~ $src ]]; then
        FAKE_VERS=4; [[ ${BASH_REMATCH[1]} == *:* ]] && FAKE_VERS=6
    fi
    [[ $FAKE_VERS != 6 || $FAKE_V6 -eq 1 ]] || { echo 'ERROR: IPv6 support not enabled'; return 1; }
}
fake_tuple() {   # fake_tuple VERSION LINE: the "### tuple ###" fields ufw writes for a rule of FAKE4/FAKE6
    # "[route ]ACTION [out|in on IFACE] [LOG] PORT[/PROTO]" or "... [from SRC [port PORT]] [to DST] [port PORT]
    # [proto PROTO]", an incoming rule unless "out"; no protocol is "any", as ufw writes it. A port after "from"
    # is the source port, any other the destination port.
    local any=0.0.0.0/0 src dst iface="" log="" route="" act proto=any port=any sport=any side=to i=1 dir=in
    local -a w=()
    [[ $1 == 6 ]] && any=::/0
    src="$any"; dst="$any"
    ufw_rule_split "ufw $2"
    read -ra w <<<"$UFW_R_SPEC"
    [[ ${w[0]} == route ]] && { route=route:; w=("${w[@]:1}"); }
    act="${w[0]}"
    [[ ${w[i]:-} == out ]] && { dir=out; i=$((i + 1)); }
    [[ ${w[i]:-} == in && ${w[i + 1]:-} == on ]] && { iface="_${w[i + 2]}"; i=$((i + 3)); }
    [[ ${w[i]:-} == log || ${w[i]:-} == log-all ]] && { log="${w[i]}"; i=$((i + 1)); }
    if [[ $((i + 1)) -eq ${#w[@]} && ${w[i]} =~ ^([0-9:,]+)(/([a-z]+))?$ ]]; then
        port="${BASH_REMATCH[1]}"; proto="${BASH_REMATCH[3]:-any}"
    else
        while [[ $i -lt ${#w[@]} ]]; do
            case ${w[i]} in
                from) src="${w[i + 1]}"; side=from; [[ $src == any ]] && src="$any" ;;
                to) dst="${w[i + 1]}"; side=to; [[ $dst == any ]] && dst="$any" ;;
                port) if [[ $side == from ]]; then sport="${w[i + 1]}"; else port="${w[i + 1]}"; fi ;;
                proto) proto="${w[i + 1]}" ;;
                *) fail "fake_tuple: the fake ufw cannot write '$2'" ;;
            esac
            i=$((i + 2))
        done
    fi
    printf '%s %s %s %s %s %s %s%s%s\n' "${route}${act}${log:+_$log}" "$proto" "$port" "$dst" "$sport" "$src" "$dir" "$iface" \
        "${UFW_R_COMMENT:+ comment=$(hex "$UFW_R_COMMENT")}"
}
# fake_tuple writes a rule as ufw 0.36.2 does (_write_rules in its backend_iptables.py; the samples of #221's report-only fix)
for c in 'limit 822/tcp|4|limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in' 'limit 822/tcp|6|limit tcp 822 ::/0 any ::/0 in' \
    'allow 443/udp|6|allow udp 443 ::/0 any ::/0 in' 'route allow 443/tcp|4|route:allow tcp 443 0.0.0.0/0 any 0.0.0.0/0 in' \
    'allow 60000:61000/udp|4|allow udp 60000:61000 0.0.0.0/0 any 0.0.0.0/0 in' \
    'allow log 80/tcp|4|allow_log tcp 80 0.0.0.0/0 any 0.0.0.0/0 in' 'route deny log-all 80/tcp|6|route:deny_log-all tcp 80 ::/0 any ::/0 in' \
    'allow in on tailscale0 to any port 822 proto tcp|6|allow tcp 822 ::/0 any ::/0 in_tailscale0' \
    'allow in on tailscale0 log to any port 822 proto tcp|4|allow_log tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0' \
    'allow from 192.168.1.50 to any port 822 proto tcp|4|allow tcp 822 0.0.0.0/0 any 192.168.1.50 in'; do
    IFS='|' read -r spec v want <<<"$c"
    [[ $(fake_tuple "$v" "$spec") == "$want" ]] || fail "fake_tuple $v '$spec': got '$(fake_tuple "$v" "$spec")', want '$want'"
done
fake_hidden() {   # fake_hidden VERSION LINE: that rule is in FAKE_HIDE
    local h
    for h in "${FAKE_HIDE[@]}"; do [[ $h == "$1 $2" ]] && return 0; done
    return 1
}
fake_files() {   # FAKE4 and FAKE6 to user.rules and user6.rules, but the rules in FAKE_HIDE
    local r
    local -a t4=() t6=()
    for r in "${FAKE4[@]}"; do fake_hidden 4 "$r" || t4+=("$(fake_tuple 4 "$r")"); done
    for r in "${FAKE6[@]}"; do fake_hidden 6 "$r" || t6+=("$(fake_tuple 6 "$r")"); done
    write_rules "$UFW_DIR/user.rules" "${t4[@]}"
    write_rules "$UFW_DIR/user6.rules" "${t6[@]}"
}
fake_put() {   # fake_put VERSION LINE: in place of the rule with LINE's key in that IP version, or at the end
    local -n arr="FAKE$1"
    local i key
    ufw_rule_split "ufw $2"; key="$(ufw_rule_key "$UFW_R_SPEC")"
    for i in "${!arr[@]}"; do
        ufw_rule_split "ufw ${arr[i]}"
        [[ $(ufw_rule_key "$UFW_R_SPEC") == "$key" ]] && { arr[i]="$2"; return 0; }
    done
    arr+=("$2")
}
fake_drop() {   # fake_drop VERSION LINE: deletes that rule of that IP version; false when it is not there
    local -n from="FAKE$1"
    local i
    for i in "${!from[@]}"; do
        # a delete without a comment takes the rule with those words whatever its comment, as ufw does
        # (set_rule in its backend_iptables.py: "Allow removing a rule if the comment is empty")
        [[ ${from[i]} == "$2" || ( $2 != *" comment '"* && ${from[i]} == "$2 comment '"* ) ]] || continue
        unset 'from[i]'; from=("${from[@]}"); return 0
    done
    return 1
}
fake_insert() {   # fake_insert NUMBER WORDS...: "ufw insert", for a rule of one IP version, as ufw numbers them
    local n="$1" pos="$1" v i key
    shift
    fake_norm "$@" || return 1
    [[ $FAKE_VERS == 4 || $FAKE_VERS == 6 ]] || fail "fake_insert: the fake ufw inserts a rule of one IP version only: $*"
    v="$FAKE_VERS"
    local -n into="FAKE$v"
    [[ $v == 6 ]] && n=$((n - ${#FAKE4[@]}))
    (( n >= 1 && n <= ${#into[@]} )) || { echo "ERROR: Invalid position '$pos'"; return 1; }
    ufw_rule_split "ufw $(fake_line)"; key="$(ufw_rule_key "$UFW_R_SPEC")"
    for i in "${!into[@]}"; do
        ufw_rule_split "ufw ${into[i]}"
        [[ $(ufw_rule_key "$UFW_R_SPEC") == "$key" ]] && { echo 'Skipping inserting existing rule'; return 0; }
    done
    into=("${into[@]:0:n-1}" "$(fake_line)" "${into[@]:n-1}")
    fake_files
}
ufw() {
    local v line found=0 n=0 i
    [[ $1 == --force ]] && shift
    CALLS+=("$*")
    case $1 in
        status)
            [[ $FAKE_UP -eq 1 ]] || { echo "Status: inactive"; return 0; }
            echo "Status: active"
            [[ ${2:-} == verbose ]] && echo "Default: deny (incoming), allow (outgoing), disabled (routed)"
            if [[ ${2:-} == numbered ]]; then   # the IPv4 rules first, then the IPv6 ones, as ufw numbers them
                for line in "${FAKE4[@]}"; do n=$((n + 1)); printf '[%2d] %s\n' "$n" "$line"; done
                if [[ $FAKE_V6 -eq 1 ]]; then
                    for line in "${FAKE6[@]}"; do n=$((n + 1)); printf '[%2d] %s (v6)\n' "$n" "$line"; done
                fi
            fi
            return 0 ;;
        show)   # IPv4 rules first, each line once; ufw does not read user6.rules with IPV6=no
            echo "Added user rules (see 'ufw status' for running firewall):"
            {
                [[ ${#FAKE4[@]} -gt 0 ]] && printf 'ufw %s\n' "${FAKE4[@]}"
                [[ $FAKE_V6 -eq 1 && ${#FAKE6[@]} -gt 0 ]] && printf 'ufw %s\n' "${FAKE6[@]}"
            } | awk '!seen[$0]++' | grep . || echo '(None)'
            return 0 ;;
        enable) FAKE_UP=1; return 0 ;;
        reload|default) return 0 ;;
        insert) fake_insert "${@:2}"; return ;;
    esac
    if [[ $1 == delete && $2 =~ ^[1-9][0-9]*$ ]]; then   # by number, as in ufw status numbered: that rule alone
        if (( $2 <= ${#FAKE4[@]} )); then
            i=$(($2 - 1)); unset 'FAKE4[i]'; FAKE4=("${FAKE4[@]}")
        elif [[ $FAKE_V6 -eq 1 ]] && (( $2 <= ${#FAKE4[@]} + ${#FAKE6[@]} )); then
            i=$(($2 - 1 - ${#FAKE4[@]})); unset 'FAKE6[i]'; FAKE6=("${FAKE6[@]}")
        else
            echo 'ERROR: Could not find rule'; return 1
        fi
        fake_files
        return 0
    fi
    if [[ $1 == delete || ( $1 == route && $2 == delete ) ]]; then
        if [[ $1 == route ]]; then fake_norm route "${@:3}"; else fake_norm "${@:2}"; fi || return 1
        line="$(fake_line)"
        for v in $FAKE_VERS; do fake_drop "$v" "$line" && found=1; done
        fake_files
        [[ $found -eq 1 ]] || echo 'Could not delete non-existent rule'
        return 0
    fi
    fake_norm "$@" || return 1
    [[ $FAKE_SPEC == *BAD* ]] && { echo 'ERROR: Bad port'; return 1; }
    [[ -n $FAKE_FAIL && $FAKE_SPEC == *"$FAKE_FAIL"* ]] && { echo 'ERROR: Could not update running firewall'; return 1; }
    line="$(fake_line)"
    for v in $FAKE_VERS; do
        [[ " $FAKE_SKIP " == *" $v:$(ufw_rule_action "$FAKE_SPEC") "* ]] && { echo "Skipping unsupported IPv$v rule"; continue; }
        fake_put "$v" "$line"
    done
    fake_files
}
ufw_state() { printf '%s\n' "${FAKE4[@]}" -- "${FAKE6[@]}" | sha256sum; }
rules46() { [[ ${#FAKE4[@]} -gt 0 ]] && printf '4 %s\n' "${FAKE4[@]}"; [[ ${#FAKE6[@]} -gt 0 ]] && printf '6 %s\n' "${FAKE6[@]}"; return 0; }
ADMIN_RULE="allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0

# The issue: SSH from 192.168.1.50 (server-prep's rule, IPv4), then the operator's rate-limited SSH rule
# for IPv6 only, and answers without SSH sources, which ask for "limit 822/tcp". The step adds it for
# IPv4 itself (the operator's rule stays, comment included), then deletes the old rule: IPv4 keeps SSH.
fake_v6 yes
FAKE4=("$ADMIN_RULE"); FAKE6=('limit 822/tcp'); fake_files; ADMIN_IPS=''
# IPv6 has the limit rule and IPv4 lacks it: the skip that the plan and the dry run warn about is of an
# IPv6 limit rule (a kernel that cannot rate-limit IPv6), so they do not say the deletes may stay
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"allow from 192.168.1.50 to any port 822 proto tcp  # server-prep: ssh admin"* && $out != *"no 'limit' rule"* ]] ||
    fail "ufw_plan_cleanup with the operator limit for IPv6 only: the plan is:"$'\n'"$out"
DRY_RUN=1
before="$(rules46)"
fw 'dry run with the operator limit for IPv6 only' 0
[[ $(rules46) == "$before" ]] || fail "step_firewall: the dry run changed the rules:"$'\n'"$(rules46)"
grep -qF "no 'limit' rule" "$tmp/out" &&
    fail "step_firewall: the dry run with the operator limit for IPv6 only warns that ufw may skip a limit rule:"$'\n'"$(cat "$tmp/out")"
[[ $STEP_NOTES != *'if ufw skips'* ]] ||
    fail "step_firewall: the dry run with the operator limit for IPv6 only notes '$STEP_NOTES'"
grep -qxF '  [dry-run] ufw limit from 0.0.0.0/0 to any port 822 proto tcp comment server-prep: ssh' "$tmp/out" ||
    fail "step_firewall: the dry run does not add limit 822/tcp for IPv4:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with the operator limit for IPv6 only' 0
want="4 limit 822/tcp comment 'server-prep: ssh'
6 limit 822/tcp"
[[ $(rules46) == "$want" ]] || fail "step_firewall with the operator limit for IPv6 only: the rules are:"$'\n'"$(rules46)"
grep -qxF "### tuple ### limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: ssh')" "$UFW_DIR/user.rules" ||
    fail "step_firewall: user.rules has no limit rule for 822:"$'\n'"$(cat "$UFW_DIR/user.rules")"
[[ $STEP_NOTES == *'a UFW rule without the server-prep tag left as it is, but it covers IPv6 only: limit from ::/0 to any port 822 proto tcp. For IPv4, the firewall step adds the rule the answers ask for: limit from 0.0.0.0/0 to any port 822 proto tcp;'* &&
    $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow from 192.168.1.50'* ]] ||
    fail "step_firewall with the operator limit for IPv6 only: notes '$STEP_NOTES'"
fw 're-run with the operator limit for IPv6 only' 0
[[ $STEP_CHANGED -eq 0 && $(rules46) == "$want" ]] || fail "step_firewall: the re-run changed the rules:"$'\n'"$(rules46)"
for c in "${CALLS[@]}"; do [[ $c != limit* ]] || fail "step_firewall: the re-run added a rule: $c"; done
# the operator's rule still covers IPv6 alone: the note names it so, not as "limit 822/tcp"
[[ $STEP_NOTES == *'a UFW rule without the server-prep tag left as it is, for IPv6 only: limit from ::/0 to any port 822 proto tcp. IPv4 has the firewall step'"'"'s own rule'* ]] ||
    fail "step_firewall: the re-run with the operator limit for IPv6 only notes '$STEP_NOTES'"
# answers with a source again: server-prep's IPv4 limit rule goes, the operator's IPv6 one stays
ADMIN_IPS=192.168.1.50
fw 'back to an SSH source' 0
[[ $(rules46) == "4 $ADMIN_RULE"$'\n6 limit 822/tcp' ]] ||
    fail "step_firewall back to an SSH source: the rules are:"$'\n'"$(rules46)"
pass "step_firewall: the operator's rule for IPv6 only holds the wanted rule for IPv6; the step adds it for IPv4, then deletes the old rules"

# The operator's rule for IPv4 only (from 0.0.0.0/0): the step adds the wanted rule for IPv6. With IPV6=no,
# ufw reads user.rules alone: that rule is the whole answer, and nothing is added for IPv6.
FAKE4=('limit 822/tcp' "$ADMIN_RULE"); FAKE6=(); fake_files; ADMIN_IPS=''
fw 'with the operator limit for IPv4 only' 0
[[ $(rules46) == $'4 limit 822/tcp\n6 limit 822/tcp comment \'server-prep: ssh\'' ]] ||
    fail "step_firewall with the operator limit for IPv4 only: the rules are:"$'\n'"$(rules46)"
fake_v6 no
FAKE4=('limit 822/tcp' "$ADMIN_RULE"); FAKE6=(); fake_files
fw 'with IPV6=no and the operator limit' 0
[[ $(rules46) == '4 limit 822/tcp' && " ${CALLS[*]} " != *'::/0'* ]] ||
    fail "step_firewall with IPV6=no: the rules are:"$'\n'"$(rules46)"$'\n'"calls: ${CALLS[*]}"
fake_v6 yes
# the same for the tailscale0 rule
FAKE4=("$ADMIN_RULE"); FAKE6=('allow in on tailscale0 to any port 822 proto tcp'); fake_files; PANEL_ACCESS=tailscale
fw 'with the operator tailscale0 rule for IPv6 only' 0
[[ $(rules46) == $'4 allow in on tailscale0 to any port 822 proto tcp comment \'server-prep: ssh tailscale\'\n6 allow in on tailscale0 to any port 822 proto tcp' ]] ||
    fail "step_firewall with the operator tailscale0 rule for IPv6 only: the rules are:"$'\n'"$(rules46)"
# a logged one: the note names it with its log option where ufw writes it, for IPv6
FAKE4=(); FAKE6=('allow in on tailscale0 log to any port 822 proto tcp'); fake_files
fw 'with the operator logged tailscale0 rule for IPv6 only' 0
[[ $(rules46) == $'4 allow in on tailscale0 to any port 822 proto tcp comment \'server-prep: ssh tailscale\'\n6 allow in on tailscale0 log to any port 822 proto tcp' ]] ||
    fail "step_firewall with the operator logged tailscale0 rule for IPv6 only: the rules are:"$'\n'"$(rules46)"
[[ $STEP_NOTES == *'left as it is, but it covers IPv6 only: allow in on tailscale0 log from ::/0 to any port 822 proto tcp. For IPv4, the firewall step adds the rule the answers ask for: allow in on tailscale0 from 0.0.0.0/0 to any port 822 proto tcp'* ]] ||
    fail "step_firewall with the operator logged tailscale0 rule for IPv6 only: notes '$STEP_NOTES'"
PANEL_ACCESS=''
pass "step_firewall: the operator's rule for IPv4 only gets the wanted rule for IPv6, unless IPV6=no; tailscale0 too, logged or not"

# The operator's rule for IPv6 only on the old SSH port 22 and a move to 822 on a first run with UFW off:
# the step adds the temporary rule of 22 for IPv4 alone. Phase B fails (an ssh.socket ListenStream keeps
# 22), so it stays. The operator then stays on 22: the wanted rule of 22 is the permanent one, and IPv4
# holds the step's own rule with the temporary comment. The step adds the permanent rule for IPv4 again,
# so its comment changes, as the add of a rule nobody holds does. Phase B (ssh_close_old_ports), which
# deletes every server-prep-temp rule by its number, then leaves IPv4 its SSH rule on 22.
FAKE4=(); FAKE6=('limit 22/tcp'); fake_files; FAKE_UP=0
SSH_PORT=822; CURRENT_SSH_PORTS='22 '; ADMIN_IPS=''; PENDING=1
fw 'moving SSH from 22, with the operator limit 22/tcp for IPv6 only' 0
[[ " ${CALLS[*]} " == *' limit from 0.0.0.0/0 to any port 22 proto tcp comment server-prep: server-prep-temp '* ]] ||
    fail "step_firewall moving SSH from 22: no temporary rule of 22 for IPv4: $(printf '%s; ' "${CALLS[@]}")"
SSH_PORT=22; CURRENT_SSH_PORTS='22 822 '
fw 'staying on 22 after a move that could not finish' 0
[[ $STEP_NOTES == *'left as it is, but it covers IPv6 only: limit from ::/0 to any port 22 proto tcp. For IPv4, the firewall step adds the rule the answers ask for: limit from 0.0.0.0/0 to any port 22 proto tcp'* ]] ||
    fail "step_firewall staying on 22 after a move that could not finish: notes '$STEP_NOTES'"
sshd() { printf 'port 22\n'; }
ssh_listen_ports() { printf '22 '; }
ssh_close_old_ports || fail 'ssh_close_old_ports: failed with SSH on 22 only'
unset -f sshd
ssh_listen_ports() { printf '%s' "$LISTEN"; }
[[ $(rules46) == $'4 limit 22/tcp comment \'server-prep: ssh\'\n6 limit 22/tcp' ]] ||
    fail "step_firewall + phase B staying on 22: the rules are:"$'\n'"$(rules46)"
grep -qxF "### tuple ### limit tcp 22 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: ssh')" "$UFW_DIR/user.rules" ||
    fail "step_firewall + phase B staying on 22: user.rules has no SSH rule for 22:"$'\n'"$(cat "$UFW_DIR/user.rules")"
CURRENT_SSH_PORTS='22 '; PENDING=0
fw 're-run on 22' 0
[[ $STEP_CHANGED -eq 0 && " ${CALLS[*]} " != *' limit '* ]] || fail "step_firewall: the re-run on 22 added a rule: $(printf '%s; ' "${CALLS[@]}")"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '
pass "step_firewall: the step's own rule with the temporary comment beside the operator's rule for the other IP version gets the permanent comment"

# The half the step adds is not there afterwards (ufw skips a limit rule the kernel cannot apply and
# exits 0): the old IPv4 SSH rule may be the only IPv4 opening left, so nothing is deleted, and the step
# says for which IP version
FAKE4=("$ADMIN_RULE"); FAKE6=('limit 822/tcp'); fake_files; FAKE_SKIP='4:limit'
fw 'when ufw skips the IPv4 limit rule' 1
[[ $(rules46) == "4 $ADMIN_RULE"$'\n6 limit 822/tcp' ]] ||
    fail "step_firewall when ufw skips the IPv4 limit rule: the rules are:"$'\n'"$(rules46)"
[[ $STEP_NOTES == *'UFW rules of earlier answers kept: no new rule for 822/tcp (IPv4)'* ]] ||
    fail "step_firewall when ufw skips the IPv4 limit rule: notes '$STEP_NOTES'"
# A wanted rule nobody holds that ufw adds for IPv4 only, as on a kernel that cannot rate-limit IPv6 (at
# every run): "ufw show added" shows it, the files do not for IPv6. An old SSH rule for IPv6 on its port
# stays (it may be the only IPv6 SSH opening), and the to-do gives the way out; so does one for both IP
# versions (tailscale0), which covers IPv6 too
FAKE_SKIP='6:limit'
for r in "allow from 2001:db8::7 to any port 822 proto tcp comment 'server-prep: ssh admin'" \
    "allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"; do
    FAKE4=(); FAKE6=("$r"); [[ $r == *tailscale0* ]] && FAKE4=("$r")
    fake_files; before="$(rules46)"
    fw "when ufw skips the IPv6 limit rule, with: $r" 1
    [[ $(rules46) == *"6 $r"* && $(rules46) == *"4 limit 822/tcp comment 'server-prep: ssh'"* ]] ||
        fail "step_firewall when ufw skips the IPv6 limit rule, with $r: the rules are:"$'\n'"$(rules46)"
    [[ $STEP_NOTES == *'no new rule for 822/tcp (IPv6)'* && ${MANUAL_TODO[*]} == *"Skipping unsupported IPv6 'limit' rule"*'give SSH sources in ADMIN_IPS'* ]] ||
        fail "step_firewall when ufw skips the IPv6 limit rule, with $r: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
    # From then on the files show server-prep's limit rule for IPv4 alone. The plan and the dry run
    # cannot tell whether ufw skips its IPv6 half again (only ufw's own test as root does, on a test
    # chain): they list the deletes, as a run whose add works does, and say the run keeps them if ufw
    # skips it when the run adds it. The dry run exits 0; the real run keeps them and fails.
    after="$(rules46)"
    out="$(ufw_plan_cleanup 2>&1)"
    [[ $out == *'deletes the UFW rules server-prep added for earlier answers:'* && $out == *'SSH rules among them'* &&
        $out == *"UFW's files have no 'limit' rule for 822/tcp (IPv6), but have it for IPv4: if ufw skips it when the run adds it (a kernel that cannot rate-limit IPv6), the run keeps them and fails"* ]] ||
        fail "ufw_plan_cleanup once ufw skipped the IPv6 limit rule, with $r: the plan is:"$'\n'"$out"
    DRY_RUN=1
    fw "dry run once ufw skipped the IPv6 limit rule, with: $r" 0
    grep -qE '\[dry-run\] ufw --force delete' "$tmp/out" ||
        fail "step_firewall: the dry run once ufw skipped the IPv6 limit rule does not print the delete, with $r:"$'\n'"$(cat "$tmp/out")"
    grep -qF "UFW's files have no 'limit' rule for 822/tcp (IPv6), but have it for IPv4: if ufw skips it when the real run adds it" "$tmp/out" ||
        fail "step_firewall: no warning in the dry run once ufw skipped the IPv6 limit rule, with $r:"$'\n'"$(cat "$tmp/out")"
    [[ $STEP_NOTES == *'the real run keeps the rules of earlier answers if ufw skips the rule for 822/tcp (IPv6) when it adds it;'* &&
        $STEP_NOTES == *'would delete 1 UFW rule(s) of earlier answers'* ]] ||
        fail "step_firewall: the dry run once ufw skipped the IPv6 limit rule, with $r: notes '$STEP_NOTES'"
    DRY_RUN=0
    fw "re-run once ufw skipped the IPv6 limit rule, with: $r" 1
    [[ $(rules46) == "$after" ]] || fail "step_firewall: the re-run once ufw skipped the IPv6 limit rule, with $r: the rules are:"$'\n'"$(rules46)"
done
# Rules of earlier answers that IPv6 does not need for SSH still go: an old SSH rule for IPv4 (IPv4 has
# the new limit rule), and 80/443 after EXPOSE_WEB=no (another port)
FAKE4=("$ADMIN_RULE"); FAKE6=(); fake_files
fw 'when ufw skips the IPv6 limit rule, with an old SSH rule for IPv4' 0
[[ $(rules46) == "4 limit 822/tcp comment 'server-prep: ssh'" && $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow from 192.168.1.50'* ]] ||
    fail "step_firewall when ufw skips the IPv6 limit rule, with an old SSH rule for IPv4: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
EXPOSE_WEB=yes
fw 'when ufw skips the IPv6 limit rule, with EXPOSE_WEB=yes' 0
EXPOSE_WEB=no
# the plan and the dry run, which read in the files that IPv6 has no limit rule, list these deletes too: no
# rule of earlier answers covers IPv6 on 822, so they do not say they may stay
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'deletes the UFW rules server-prep added for earlier answers:'* && $out == *'allow 80/tcp  # server-prep: http'* &&
    $out != *"no 'limit' rule"* ]] ||
    fail "ufw_plan_cleanup when ufw skips the IPv6 limit rule, after EXPOSE_WEB=no: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run when ufw skips the IPv6 limit rule, after EXPOSE_WEB=no' 0
[[ $STEP_NOTES == *'would delete 6 UFW rule(s) of earlier answers'* && $STEP_NOTES != *'if ufw skips'* ]] ||
    fail "step_firewall: the dry run when ufw skips the IPv6 limit rule, after EXPOSE_WEB=no, notes '$STEP_NOTES'"
DRY_RUN=0
fw 'when ufw skips the IPv6 limit rule, after EXPOSE_WEB=no' 0
[[ $(rules46) == "4 limit 822/tcp comment 'server-prep: ssh'" && $STEP_NOTES == *'deleted 6 UFW rule(s) of earlier answers'* ]] ||
    fail "step_firewall when ufw skips the IPv6 limit rule, after EXPOSE_WEB=no: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
FAKE_SKIP=''
# server-prep's own allow rule missing for IPv6 (deleted by its number): ufw adds it again, so the plan
# lists the delete of the old IPv6 SSH rule, and the run deletes it
FAKE4=("allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'")
FAKE6=("allow from 2001:db8::7 to any port 822 proto tcp comment 'server-prep: ssh admin'"); fake_files
ADMIN_IPS=''; PANEL_ACCESS=tailscale
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'allow from 2001:db8::7 to any port 822 proto tcp  # server-prep: ssh admin'* ]] ||
    fail "ufw_plan_cleanup with server-prep's tailscale0 rule missing for IPv6: the plan is:"$'\n'"$out"
fw "with server-prep's tailscale0 rule missing for IPv6" 0
[[ $(rules46) == $'4 allow in on tailscale0 to any port 822 proto tcp comment \'server-prep: ssh tailscale\'\n6 allow in on tailscale0 to any port 822 proto tcp comment \'server-prep: ssh tailscale\'' ]] ||
    fail "step_firewall with server-prep's tailscale0 rule missing for IPv6: the rules are:"$'\n'"$(rules46)"
PANEL_ACCESS=''
pass 'step_firewall: a wanted rule missing for one IP version after the adds keeps the rules of earlier answers on its port in that IP version, and only those; the plan and the dry run say they may stay once the files show it'

# The same files, server-prep's limit rule for IPv4 alone, on a kernel that can rate-limit IPv6: the IPv4
# half of an earlier run beside the operator's IPv6 rule, which the operator deleted since (or IPV6=no
# turned to yes). The plan and the dry run list the delete of the old IPv6 SSH rule, with the SSH
# warning, and say it may stay; the run adds the IPv6 half and deletes it, as they said.
FAKE4=("limit 822/tcp comment 'server-prep: ssh'"); FAKE6=("allow from 2001:db8::7 to any port 822 proto tcp comment 'server-prep: ssh admin'")
fake_files; ADMIN_IPS=''; PANEL_ACCESS=''
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'allow from 2001:db8::7 to any port 822 proto tcp  # server-prep: ssh admin'* && $out == *'SSH rules among them'* &&
    $out == *"no 'limit' rule for 822/tcp (IPv6), but have it for IPv4"* ]] ||
    fail "ufw_plan_cleanup with server-prep's limit rule for IPv4 alone: the plan is:"$'\n'"$out"
DRY_RUN=1
fw "dry run with server-prep's limit rule for IPv4 alone" 0
grep -qxF "  [dry-run] ufw --force delete allow from 2001:db8::7 to any port 822 proto tcp comment server-prep: ssh admin" "$tmp/out" ||
    fail "step_firewall: the dry run with server-prep's limit rule for IPv4 alone does not print the delete:"$'\n'"$(cat "$tmp/out")"
[[ $STEP_NOTES == *'would delete 1 UFW rule(s) of earlier answers: allow from 2001:db8::7'* ]] ||
    fail "step_firewall: the dry run with server-prep's limit rule for IPv4 alone notes '$STEP_NOTES'"
DRY_RUN=0
fw "with server-prep's limit rule for IPv4 alone" 0
[[ $(rules46) == $'4 limit 822/tcp comment \'server-prep: ssh\'\n6 limit 822/tcp comment \'server-prep: ssh\'' &&
    $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow from 2001:db8::7'* ]] ||
    fail "step_firewall with server-prep's limit rule for IPv4 alone: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
# The operator's limit rule for IPv4 alone (ufw kept only that half), on a kernel that cannot rate-limit
# IPv6, and the tailscale0 SSH rule of earlier answers: the plan and the dry run list its delete and say
# it may stay; the run adds the IPv6 half, which ufw skips, so it keeps the tailscale0 rule and fails
TS="allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"
FAKE4=('limit 822/tcp' "$TS"); FAKE6=("$TS"); fake_files; FAKE_SKIP='6:limit'
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'allow in on tailscale0 to any port 822 proto tcp  # server-prep: ssh tailscale'* &&
    $out == *"no 'limit' rule for 822/tcp (IPv6), but have it for IPv4"* ]] ||
    fail "ufw_plan_cleanup with the operator limit for IPv4 alone, which ufw skips for IPv6: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run with the operator limit for IPv4 alone, which ufw skips for IPv6' 0
[[ $STEP_NOTES == *'the real run keeps the rules of earlier answers if ufw skips the rule for 822/tcp (IPv6) when it adds it'* ]] ||
    fail "step_firewall: the dry run with the operator limit for IPv4 alone notes '$STEP_NOTES'"
DRY_RUN=0
before="$(rules46)"
fw 'with the operator limit for IPv4 alone, which ufw skips for IPv6' 1
[[ $(rules46) == "$before" && $STEP_NOTES == *'UFW rules of earlier answers kept: no new rule for 822/tcp (IPv6)'* ]] ||
    fail "step_firewall with the operator limit for IPv4 alone, which ufw skips for IPv6: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
# The operator's limit rule for IPv6 alone, which ufw skips for IPv4: an old IPv6 SSH rule goes (IPv6 has
# the operator's limit rule), and the step ends OK
FAKE4=(); FAKE6=('limit 822/tcp' "allow from 2001:db8::7 to any port 822 proto tcp comment 'server-prep: ssh admin'"); fake_files
FAKE_SKIP='4:limit'
fw 'with the operator limit for IPv6 alone, which ufw skips for IPv4, and an old IPv6 SSH rule' 0
[[ $(rules46) == '6 limit 822/tcp' && $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow from 2001:db8::7'* ]] ||
    fail "step_firewall with the operator limit for IPv6 alone and an old IPv6 SSH rule: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
FAKE_SKIP=''
pass 'step_firewall: the plan and the dry run list the deletes when the files show a limit rule for IPv4 alone, and say they may stay'

# A well-formed wanted rule whose add fails in every IP version, with the rule files readable: the plan
# and the dry run cannot know it and list the delete, the run deletes nothing and fails
FAKE4=("$ADMIN_RULE" "allow 8443/tcp comment 'server-prep: extra'"); FAKE6=("allow 8443/tcp comment 'server-prep: extra'"); fake_files
ADMIN_IPS=192.168.1.50; EXTRA_PORTS=9100/tcp; FAKE_FAIL=9100
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'allow 8443/tcp  # server-prep: extra'* ]] || fail "ufw_plan_cleanup before an add that fails: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run before an add that fails' 0
[[ $STEP_NOTES == *'would delete 1 UFW rule(s) of earlier answers: allow 8443/tcp'* ]] ||
    fail "step_firewall: the dry run before an add that fails notes '$STEP_NOTES'"
DRY_RUN=0
before="$(rules46)"
fw 'when the add of 9100/tcp fails' 1
[[ $(rules46) == "$before" ]] || fail "step_firewall when the add of 9100/tcp fails: the rules are:"$'\n'"$(rules46)"
[[ $STEP_NOTES == *'UFW rules of earlier answers kept: no new rule for 9100/tcp, route 9100/tcp'* && $STEP_NOTES != *'deleted '* ]] ||
    fail "step_firewall when the add of 9100/tcp fails: notes '$STEP_NOTES'"
FAKE_FAIL=''
fw 'once the add of 9100/tcp works' 0
[[ $(rules46) != *8443* && $(rules46) == *"4 allow 9100/tcp comment 'server-prep: extra'"* ]] ||
    fail "step_firewall once the add of 9100/tcp works: the rules are:"$'\n'"$(rules46)"
ADMIN_IPS=''; EXTRA_PORTS=''
pass 'step_firewall: a wanted rule the files show in no IP version after the adds keeps every rule of earlier answers'

# The operator's deny for IPv4 and limit for IPv6 on the wanted key: ufw show added lists the deny first.
# The answer is not applied for IPv4: nothing is deleted, with the warning and to-do of the deny.
FAKE4=("$ADMIN_RULE" 'deny 822/tcp'); FAKE6=('limit 822/tcp'); fake_files
before="$(rules46)"
fw 'with the operator deny for IPv4 and limit for IPv6' 1
[[ $(rules46) == "$before" ]] || fail "step_firewall with the operator deny for IPv4: the rules are:"$'\n'"$(rules46)"
grep -qF "the answers ask for 'limit 822/tcp', but a UFW rule without the server-prep tag is in its place and stays: deny from 0.0.0.0/0 to any port 822 proto tcp" "$tmp/out" ||
    fail "step_firewall: no warning for the operator deny for IPv4:"$'\n'"$(cat "$tmp/out")"
# the to-do replaces the deny alone: the operator's limit for IPv6 stays theirs
[[ ${MANUAL_TODO[*]} == *"sudo ufw limit from 0.0.0.0/0 to any port 822 proto tcp comment 'server-prep: ssh'"* ]] ||
    fail "step_firewall with the operator deny for IPv4: todo '${MANUAL_TODO[*]}'"
pass "step_firewall: the operator's deny for one IP version holds the cleanup back, though ufw show added lists a limit too"

# The operator's rule with another action for IPv6 alone, and no rule for IPv4: the step adds the wanted
# rule for IPv4 alone, so IPv4 keeps SSH, and still warns, gives the to-do for IPv6 alone and keeps the
# rules of earlier answers. On a first run with UFW off too, before it enables UFW.
FAKE4=("$ADMIN_RULE"); FAKE6=('deny 822/tcp'); fake_files
fw 'with the operator deny for IPv6 only' 1
[[ $(rules46) == "4 $ADMIN_RULE"$'\n'"4 limit 822/tcp comment 'server-prep: ssh'"$'\n6 deny 822/tcp' ]] ||
    fail "step_firewall with the operator deny for IPv6 only: the rules are:"$'\n'"$(rules46)"
grep -qF "the answers ask for 'limit 822/tcp', but a UFW rule without the server-prep tag is in its place and stays: deny from ::/0 to any port 822 proto tcp" "$tmp/out" ||
    fail "step_firewall: no warning for the operator deny for IPv6 only:"$'\n'"$(cat "$tmp/out")"
[[ $STEP_NOTES == *'for IPv4, the firewall step adds the rule the answers ask for: limit from 0.0.0.0/0 to any port 822 proto tcp'* &&
    $STEP_NOTES == *'UFW rules of earlier answers kept: not applied: limit 822/tcp'* &&
    ${MANUAL_TODO[*]} == *"sudo ufw limit from ::/0 to any port 822 proto tcp comment 'server-prep: ssh'"* ]] ||
    fail "step_firewall with the operator deny for IPv6 only: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
for r in 'limit 822/tcp' 'allow 822/tcp'; do
    FAKE4=(); FAKE6=("$r"); fake_files; FAKE_UP=0
    fw "on a first run with UFW off and the operator's $r for IPv6 only" 0
    [[ $(rules46) == "4 limit 822/tcp comment 'server-prep: ssh'"$'\n'"6 $r" ]] ||
        fail "step_firewall on a first run with UFW off and the operator's $r for IPv6 only: the rules are:"$'\n'"$(rules46)"
    grep -qxF "### tuple ### limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: ssh')" "$UFW_DIR/user.rules" ||
        fail "step_firewall on a first run with UFW off: user.rules has no limit rule for 822:"$'\n'"$(cat "$UFW_DIR/user.rules")"
    [[ ${CALLS[-1]} == enable && " ${CALLS[*]} " == *' limit from 0.0.0.0/0 to any port 822 proto tcp comment server-prep: ssh enable '* ]] ||
        fail "step_firewall on a first run with UFW off: the IPv4 limit rule does not come right before enable: $(printf '%s; ' "${CALLS[@]}")"
done
[[ $STEP_NOTES == *'not applied: limit 822/tcp'* && $STEP_NOTES == *'UFW enabled'* ]] ||
    fail "step_firewall on a first run with UFW off and the operator's allow for IPv6 only: notes '$STEP_NOTES'"
pass "step_firewall: the operator's rule with another action for IPv6 alone still gets the wanted rule added for IPv4, UFW off or on"

# The other shapes and protocols: an extra port range and 443/udp, each held by the operator for IPv6 alone
FAKE4=(); FAKE6=('allow 6000:6007/tcp' 'allow 443/udp'); fake_files; EXPOSE_WEB=yes; EXTRA_PORTS=6000:6007/tcp
fw 'with the operator extra port range and 443/udp for IPv6 only' 0
for r in "4 allow 6000:6007/tcp comment 'server-prep: extra'" "4 allow 443/udp comment 'server-prep: http3'" \
    '6 allow 6000:6007/tcp' '6 allow 443/udp' "6 route allow 6000:6007/tcp comment 'server-prep: docker extra'"; do
    rules46 | grep -qxF -- "$r" || fail "step_firewall with the operator extra port range and 443/udp for IPv6 only: no '$r' in:"$'\n'"$(rules46)"
done
EXPOSE_WEB=no; EXTRA_PORTS=''
pass "step_firewall: an extra port range or 443/udp held by the operator for IPv6 alone gets the wanted rule for IPv4"

# The cases of #221's report-only fix (which this one replaces), on the add. First, the operator's
# IPv4-only "limit from 0.0.0.0/0 to any port 822 proto tcp", which ufw show added prints as "limit
# 822/tcp", and answers that drop the IPv6 admin address and ask for "limit 822/tcp". The plan and the dry
# run list the delete of the IPv6 admin rule, and warn that the run keeps it if ufw skips the IPv6 limit
# rule (see above): ufw never skipped anything here, so the warning does not say "again". The run adds the
# wanted rule for IPv6, then deletes the admin rule: IPv6 keeps SSH, and the step is OK.
V6_ADMIN="allow from 2001:db8::1 to any port 822 proto tcp comment 'server-prep: ssh admin'"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''
PENDING=0; FAKE_UP=1; FAKE_SKIP=''; fake_v6 yes
FAKE4=('limit 822/tcp'); FAKE6=("$V6_ADMIN"); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'deletes the UFW rules server-prep added for earlier answers:'* &&
    $out == *'allow from 2001:db8::1 to any port 822 proto tcp  # server-prep: ssh admin'* && $out == *'SSH rules among them'* &&
    $out == *"no 'limit' rule for 822/tcp (IPv6), but have it for IPv4: if ufw skips it when the run adds it"* &&
    $out != *again* ]] ||
    fail "ufw_plan_cleanup with the operator's IPv4-only limit 822/tcp: the plan is:"$'\n'"$out"
DRY_RUN=1
before="$(rules46)"
fw "dry run with the operator's IPv4-only limit 822/tcp" 0
[[ $(rules46) == "$before" ]] || fail "step_firewall: the dry run changed the rules:"$'\n'"$(rules46)"
if ! grep -qF "no 'limit' rule for 822/tcp (IPv6), but have it for IPv4: if ufw skips it when the real run adds it" "$tmp/out" ||
    grep -qF 'again' "$tmp/out"; then
    fail "step_firewall: the dry run with the operator's IPv4-only limit 822/tcp does not warn as it should:"$'\n'"$(cat "$tmp/out")"
fi
[[ $STEP_NOTES == *'the real run keeps the rules of earlier answers if ufw skips the rule for 822/tcp (IPv6) when it adds it'* &&
    $STEP_NOTES != *again* ]] ||
    fail "step_firewall: the dry run with the operator's IPv4-only limit 822/tcp notes '$STEP_NOTES'"
for want in '[dry-run] ufw limit from ::/0 to any port 822 proto tcp comment server-prep: ssh' \
    '[dry-run] ufw --force delete allow from 2001:db8::1 to any port 822 proto tcp comment server-prep: ssh admin'; do
    grep -qxF -- "  $want" "$tmp/out" ||
        fail "step_firewall: the dry run with the operator's IPv4-only limit 822/tcp does not print '$want':"$'\n'"$(cat "$tmp/out")"
done
DRY_RUN=0
fw "with the operator's IPv4-only limit 822/tcp" 0
[[ $(rules46) == $'4 limit 822/tcp\n6 limit 822/tcp comment \'server-prep: ssh\'' ]] ||
    fail "step_firewall with the operator's IPv4-only limit 822/tcp: the rules are:"$'\n'"$(rules46)"
[[ $STEP_NOTES == *'a UFW rule without the server-prep tag left as it is, but it covers IPv4 only: limit from 0.0.0.0/0 to any port 822 proto tcp. For IPv6, the firewall step adds the rule the answers ask for: limit from ::/0 to any port 822 proto tcp'* &&
    $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow from 2001:db8::1'* &&
    $STEP_NOTES != *'not applied'* && ${MANUAL_TODO[*]} != *'sudo ufw limit'* ]] ||
    fail "step_firewall with the operator's IPv4-only limit 822/tcp: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
grep -qF 'stays: limit' "$tmp/out" && fail "step_firewall: a warning for the operator's IPv4-only limit 822/tcp:"$'\n'"$(cat "$tmp/out")"
fw "re-run with the operator's IPv4-only limit 822/tcp" 0
[[ $STEP_CHANGED -eq 0 && $STEP_NOTES == *'left as it is, for IPv4 only: limit from 0.0.0.0/0 to any port 822 proto tcp. IPv6 has the firewall step'"'"'s own rule'* ]] ||
    fail "step_firewall: the re-run with the operator's IPv4-only limit 822/tcp: changed $STEP_CHANGED, notes '$STEP_NOTES'"
# for IPv6 only: the step adds the wanted rule for IPv4, and the IPv6 admin rule goes (IPv6 has the
# operator's limit rule)
FAKE4=(); FAKE6=('limit 822/tcp' "$V6_ADMIN"); fake_files
fw "with the operator's IPv6-only limit 822/tcp and an IPv6 admin rule" 0
[[ $(rules46) == $'4 limit 822/tcp comment \'server-prep: ssh\'\n6 limit 822/tcp' ]] ||
    fail "step_firewall with the operator's IPv6-only limit 822/tcp: the rules are:"$'\n'"$(rules46)"
# IPv6 off in ufw: ufw reads user.rules alone, so the operator's rule is the whole opening: nothing is
# added for IPv6, and ufw neither shows nor deletes the IPv6 admin rule of user6.rules
fake_v6 no
FAKE4=('limit 822/tcp'); FAKE6=("$V6_ADMIN"); fake_files
fw "with the operator's IPv4-only limit 822/tcp and IPv6 off in ufw" 0
[[ $(rules46) == "4 limit 822/tcp"$'\n'"6 $V6_ADMIN" && " ${CALLS[*]} " != *'::/0'* && $STEP_NOTES == *'left as it is: limit 822/tcp'* ]] ||
    fail "step_firewall with IPv6 off in ufw: the rules are:"$'\n'"$(rules46)"$'\n'"calls: ${CALLS[*]}"$'\n'"notes: $STEP_NOTES"
fake_v6 yes
# for both IP versions: the wanted opening, the cleanup goes on
FAKE4=('limit 822/tcp'); FAKE6=('limit 822/tcp' "$V6_ADMIN"); fake_files
fw "with the operator's limit 822/tcp for IPv4 and IPv6" 0
[[ $(rules46) == $'4 limit 822/tcp\n6 limit 822/tcp' && $STEP_NOTES == *'without the server-prep tag left as it is: limit 822/tcp;'* ]] ||
    fail "step_firewall with the operator's limit 822/tcp for both: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
pass "step_firewall: the operator's limit rule for IPv4 or IPv6 only, with answers that drop an IPv6 admin address, gets the wanted rule for the other one, then the cleanup goes on (nothing added with IPv6 off in ufw or a rule for both)"

# Rule files that can be read but do not show the operator's rule that ufw show added lists (they changed
# between the two reads, or ufw reads them another way): nothing tells which IP versions it covers, so the
# answer is not applied, as #221's report-only fix did for a rule of the operator for one IP version.
# The plan, the dry run and the run keep the rules of earlier answers, the run warns and fails, and the
# to-do's command (which makes the rule server-prep's, for both IP versions) lets the next run clean up.
FAKE4=('limit 822/tcp'); FAKE6=("$V6_ADMIN"); FAKE_HIDE=('4 limit 822/tcp'); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'Firewall cleanup .. none, the rules of earlier answers stay: a UFW rule the firewall step does not manage blocks limit 822/tcp'* &&
    $out != *'2001:db8::1 to any port 822 proto tcp  #'* ]] ||
    fail "ufw_plan_cleanup with an operator's limit 822/tcp the rule files do not show: the plan is:"$'\n'"$out"
before="$(rules46)"
DRY_RUN=1
fw "dry run with an operator's limit 822/tcp the rule files do not show" 1
grep -qF '[dry-run] ufw --force delete' "$tmp/out" &&
    fail "step_firewall: the dry run would delete a rule although the rule files do not show the operator's limit 822/tcp:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw "with an operator's limit 822/tcp the rule files do not show" 1
[[ $(rules46) == "$before" ]] ||
    fail "step_firewall with a limit 822/tcp the rule files do not show: the rules are:"$'\n'"$(rules46)"
grep -qF "the answers ask for 'limit 822/tcp', but a UFW rule without the server-prep tag is in its place, not in $UFW_DIR/user.rules or user6.rules (its IP versions are unknown), and stays: limit 822/tcp" "$tmp/out" ||
    fail "step_firewall: no warning for a limit 822/tcp the rule files do not show:"$'\n'"$(cat "$tmp/out")"
[[ $STEP_NOTES == *"not applied: limit 822/tcp (a UFW rule without the server-prep tag is in its place, not in $UFW_DIR/user.rules or user6.rules: limit 822/tcp)"* &&
    $STEP_NOTES == *'UFW rules of earlier answers kept: not applied: limit 822/tcp'* &&
    ${MANUAL_TODO[*]} == *"sudo ufw limit 822/tcp comment 'server-prep: ssh'"* ]] ||
    fail "step_firewall with a limit 822/tcp the rule files do not show: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
for c in "${CALLS[@]}"; do [[ $c != limit* ]] || fail "step_firewall: added a rule for a limit 822/tcp the rule files do not show: $c"; done
FAKE_HIDE=()
ufw limit 822/tcp comment 'server-prep: ssh' >/dev/null
fw "once the to-do's command made limit 822/tcp server-prep's" 0
[[ $(rules46) == $'4 limit 822/tcp comment \'server-prep: ssh\'\n6 limit 822/tcp comment \'server-prep: ssh\'' ]] ||
    fail "step_firewall once the to-do's command ran: the rules are:"$'\n'"$(rules46)"
pass "step_firewall: an operator's rule the rule files do not show holds the cleanup back (plan, dry run and run) until the to-do's command"

# --- the order of the rules: a deny or reject rule that comes first (issue #247) -----------------------------
# ufw applies the first rule that matches and appends new rules. A deny of the operator's that holds a
# wanted SSH source on the SSH port and comes before the wanted rule (or before every rule, when the add
# appends it) refuses that source, though its key is not the wanted rule's. The address helpers compare
# the forms ufw writes in Bash, and ask python3 only for the others (a netmask, an IPv6 address that ends
# in IPv4 numbers), as ufw_addr does for an IPv6 answer. Without python3, the cases that need it are skipped
# (have_py), the rest still run.
have_py=0; command -v python3 >/dev/null 2>&1 && have_py=1
FAKE_UP=1; FAKE_SKIP=''; FAKE_FAIL=''; DRY_RUN=0; fake_v6 yes

for c in 'any 822 yes' '822 822 yes' '800:900 822 yes' '22,800:900 822 yes' '22,80,822 822 yes' '823:900 822 no' \
    '22,80 822 no' '8220 822 no' '82 822 no'; do
    read -r ports port want <<<"$c"
    got=no; ufw_port_holds "$ports" "$port" && got=yes
    [[ $got == "$want" ]] || fail "ufw_port_holds '$ports' $port: got $got, want $want"
done
for c in '0.0.0.0/0 192.168.1.50 yes' '192.168.1.0/24 192.168.1.50 yes' '192.168.0.0/16 192.168.1.0/24 yes' \
    '192.168.1.0/24 192.168.1.0/24 yes' '192.168.1.50 192.168.1.50 yes' '192.168.1.128/25 192.168.1.50 no' \
    '192.168.1.0/25 192.168.1.0/24 no' '192.168.2.0/24 192.168.1.50 no' '192.168.1.0/24 0.0.0.0/0 no' \
    '::/0 2001:db8::50 yes' '2001:db8::/32 2001:db8::50 yes' '2001:db8::/32 2001:db8:1::/48 yes' \
    '2001:db8:1::/48 2001:db8::/32 no' '2001:db8::/32 ::/0 no' '192.168.1.0/24 2001:db8::50 no' 'web-01 192.168.1.50 no'; do
    read -r net addr want <<<"$c"
    got=no; ufw_net_holds "$net" "$addr" && got=yes
    [[ $got == "$want" ]] || fail "ufw_net_holds '$net' '$addr': got $got, want $want"
done
pass 'ufw_port_holds: any, a port, a range or a list; ufw_net_holds: any, or a network that holds the address or network, IPv4 and IPv6'

for c in '0.0.0.0/0 192.168.1.50 192.168.1.50' '192.168.1.0/24 192.168.1.50 192.168.1.50' '192.168.1.50 192.168.1.0/24 192.168.1.50' \
    '192.168.1.0/24 192.168.1.0/25 192.168.1.0/25' '192.168.1.0/24 0.0.0.0/0 192.168.1.0/24' '0.0.0.0/0 0.0.0.0/0 0.0.0.0/0' \
    '::/0 2001:db8::/32 2001:db8::/32' '2001:db8::/32 2001:db8::50 2001:db8::50' '192.168.1.0/25 192.168.1.128/25 -' \
    '192.168.1.0/24 2001:db8::50 -' '192.168.1.0/24 web-01 -'; do
    read -r x y want <<<"$c"
    got=-; ufw_net_meet "$x" "$y" && got="$UFW_MEET"
    [[ $got == "$want" ]] || fail "ufw_net_meet '$x' '$y': got '$got', want '$want'"
done
ufw_read_own_addrs
[[ $UFW_OWN_ADDRS == '192.168.1.10 2001:db8::10 fe80::10' ]] || fail "ufw_read_own_addrs: got '$UFW_OWN_ADDRS'"
for c in '0.0.0.0/0 yes' '::/0 yes' '192.168.1.10 yes' '192.168.1.0/24 yes' '192.168.0.0/16 yes' '2001:db8::10 yes' \
    '2001:db8::/64 yes' '192.168.1.99 no' '192.168.1.255 no' '203.0.113.0/24 no' '127.0.0.1 no' '2001:db8::99 no' \
    'ff02::1 no' '10.0.0.0/8 no'; do
    read -r d want <<<"$c"
    got=no; ufw_dst_counts "$d" && got=yes
    [[ $got == "$want" ]] || fail "ufw_dst_counts '$d': got $got, want $want"
done
UFW_OWN_ADDRS=''
ufw_dst_counts 192.168.1.99 || fail 'ufw_dst_counts: a destination did not count while no address of the server is known'
# an interface name that ends with "+" is every interface whose name starts with what comes before it,
# as iptables reads it: "tailscale+" meets the tailnet rule (on tailscale0), "+" every rule
for c in '- - yes' 'eth0 - yes' 'wlp2s0 - yes' 'tailscale0 tailscale0 yes' '- tailscale0 yes' 'eth0 tailscale0 no' \
    'lo - no' 'docker0 - no' 'docker_gwbridge - no' 'br-1a2b3c4d5e6f - no' 'tailscale+ tailscale0 yes' 't+ tailscale0 yes' \
    '+ tailscale0 yes' '+ - yes' 'tailscale+ - yes' 'eth+ - yes' 'eth+ tailscale0 no' 'tailscale0+ tailscale0 yes' 'tailscale1+ tailscale0 no' 'br-+ - no'; do
    read -r f wi want <<<"$c"
    got=no; ufw_iface_meets "$f" "$wi" && got=yes
    [[ $got == "$want" ]] || fail "ufw_iface_meets '$f' '$wi': got $got, want $want"
done
# only the bridge names Docker gives: a LAN bridge (br-lan) is an interface an admin comes in on, and so is
# br-+ (every br- interface) on a server that has one, or whose interfaces are unknown
[[ $UFW_OWN_IFACES == eth0 ]] || fail "ufw_read_own_addrs: interfaces '$UFW_OWN_IFACES', want 'eth0'"
for c in 'eth0|br-lan - yes' 'eth0|br-ext - yes' 'eth0|br-1a2b3c4d5e6 - yes' 'eth0|br-1A2B3C4D5E6F - yes' 'eth0|br-+ - no' \
    'eth0 br-1a2b3c4d5e6f|br-+ - no' 'eth0 br-lan|br-+ - yes' 'br-lan|br-+ - yes' '|br-+ - yes' 'br-lan|br-1a2b3c4d5e6f - no'; do
    IFS='|' read -r UFW_OWN_IFACES c <<<"$c"
    read -r f wi want <<<"$c"
    got=no; ufw_iface_meets "$f" "$wi" && got=yes
    [[ $got == "$want" ]] || fail "ufw_iface_meets '$f' '$wi' on a server with the interfaces '$UFW_OWN_IFACES': got $got, want $want"
done
UFW_OWN_IFACES=eth0
# an allow ends the search only on an interface that holds every packet of the wanted rule's
for c in '- - yes' '+ - yes' 'eth0 - no' 'eth+ - no' 'tailscale0 tailscale0 yes' 'tailscale+ tailscale0 yes' '+ tailscale0 yes' \
    '- tailscale0 yes' 'eth0 tailscale0 no' 'tailscale tailscale0 no'; do
    read -r f wi want <<<"$c"
    got=no; ufw_iface_holds "$f" "$wi" && got=yes
    [[ $got == "$want" ]] || fail "ufw_iface_holds '$f' '$wi': got $got, want $want"
done
# a deny with a source port meets the admin when it reaches the ports a client picks (from 32768 on)
for c in 'any yes' '5000 no' '1024:5000 no' '32767 no' '32768 yes' '1024:65535 yes' '32768:60999 yes' '49152:65535 yes' \
    '40000:40100 yes' '22,5000 no' '22,1024:65535 yes'; do
    read -r p want <<<"$c"
    got=no; ufw_sport_meets "$p" && got=yes
    [[ $got == "$want" ]] || fail "ufw_sport_meets '$p': got $got, want $want"
done
for c in '0.0.0.0/0 tailscale0 4 100.64.0.0/10' '::/0 tailscale0 6 fd7a:115c:a1e0::/48' '0.0.0.0/0 - 4 0.0.0.0/0' \
    '192.168.1.50 - 4 192.168.1.50' '100.100.100.100 tailscale0 4 100.100.100.100'; do
    read -r x f v want <<<"$c"
    got="$(ufw_want_src "$x" "$f" "$v")"
    [[ $got == "$want" ]] || fail "ufw_want_src '$x' '$f' $v: got '$got', want '$want'"
done
pass "ufw_net_meet, ufw_read_own_addrs, ufw_dst_counts (any or the server's own addresses), ufw_iface_meets and ufw_iface_holds (+ names, no loopback or Docker bridge), ufw_sport_meets (a client's ports), ufw_want_src (the tailnet's range)"

# The address helpers compare in Bash (ufw_net_bits): a block list of thousands of rules must not start
# a Python process for each. They give what Python's ipaddress module gives, for every form ufw writes,
# and leave the other forms to Python.
nets=(0.0.0.0/0 192.0.2.4/0 10.0.0.0/8 10.1.4.0/22 10.1.7.9 10.1.7.9/22 100.64.0.0/10 100.100.100.100 172.16.0.0/12
    192.168.1.0/24 192.168.1.0/25 192.168.1.128/25 192.168.1.50 192.168.1.50/32 0.0.0.0 192.168.255.255
    ::/0 :: ::1 ::1/128 1:: 0:0:1:: 2001:db8::/32 2001:db8::50 2001:db8::1/64 2001:DB8:0:0:1::/80 2001:db8:0:1::/64
    2001:db8:0:1:0:0:0:5 2001:0db8:0000:0000:0000:0000:0000:0001 fd7a:115c:a1e0::/48
    fd7a:115c:a1e0:0:0:0:0:50 1:0:0:1:0:0:0:1 1:2:3:4:5:6:7:8 1:2:3:4:5:6:7:: 1:0:0:2::3/127 fe80::10/10)
rm -f "$tmp/py"
python3() { printf 'x' >> "$tmp/py"; command python3 "$@"; }
got=""
for x in "${nets[@]}"; do
    for y in "${nets[@]}"; do
        h=no; ufw_net_holds "$x" "$y" && h=yes
        m=-; ufw_net_meet "$x" "$y" && m="$UFW_MEET"
        got+="$x $y $h $m"$'\n'
    done
done
[[ ! -s $tmp/py ]] || fail "the address helpers started python3 $(wc -c < "$tmp/py") time(s) for the forms ufw writes"
unset -f python3
if [[ $have_py -eq 1 ]]; then
    want="$(python3 -I -c 'import ipaddress, sys
nets = sys.argv[1:]
def net(x):
    return ipaddress.ip_network(x, strict=False)
for x in nets:
    for y in nets:
        n, a = net(x), net(y)
        if x in ("0.0.0.0/0", "::/0"):
            h = True
        elif y in ("0.0.0.0/0", "::/0"):
            h = False
        else:
            h = a.version == n.version and a.subnet_of(n)
        m = "-"
        if n.version == a.version and n.overlaps(a):
            s = n if n.prefixlen >= a.prefixlen else a
            m = str(s.network_address if s.prefixlen == s.max_prefixlen else s)
        print(x, y, "yes" if h else "no", m)' "${nets[@]}")"
    [[ ${got%$'\n'} == "$want" ]] || fail "ufw_net_holds and ufw_net_meet differ from Python's ipaddress:"$'\n'"$(diff <(printf '%s\n' "$want") <(printf '%s' "$got") | head -20)"
fi
# other forms go to Python: a netmask, an IPv6 address that ends in IPv4 numbers (checked with python3 only);
# names and broken forms are refused, with python3 or without
for c in '10.0.0.0/255.255.0.0 10.0.1.2 yes 10.0.1.2' '::ffff:192.0.2.0/120 ::ffff:192.0.2.1 yes ::ffff:c000:201' \
    'web-01 192.168.1.50 no -' '192.168.1.0/ 192.168.1.50 no -' '192.168.001.0/24 192.168.1.50 no -' '1::2: 1::2 no -' \
    ':1::2 1::2 no -' '1:::2 1::2 no -' '1::2::3 1::2 no -' '1:2:3:4:5:6:7:8:9 1::2 no -' '12345:: 1::2 no -'; do
    read -r x y h m <<<"$c"
    [[ $have_py -eq 1 || $h == no ]] || continue
    got=no; ufw_net_holds "$x" "$y" && got=yes
    [[ $got == "$h" ]] || fail "ufw_net_holds '$x' '$y': got $got, want $h"
    got=-; ufw_net_meet "$x" "$y" && got="$UFW_MEET"
    [[ $got == "$m" || ( $m == ::ffff:c000:201 && $got == ::ffff:192.0.2.1 ) ]] || fail "ufw_net_meet '$x' '$y': got '$got', want '$m'"
done
if [[ $have_py -eq 1 ]]; then
    pass "ufw_net_holds and ufw_net_meet give what Python's ipaddress gives, in Bash for the forms ufw writes"
else
    pass 'ufw_net_holds and ufw_net_meet start no python3 for the forms ufw writes (no python3: not compared with Python'"'"'s ipaddress)'
fi

# ufw_tuple_command: the words of a rule as "ufw show added" prints them (the same as get_command of ufw
# 0.36.2 gives for these rules)
while IFS='|' read -r -a f; do
    got="$(ufw_tuple_command "${f[@]:0:13}")"
    [[ $got == "${f[13]}" ]] || fail "ufw_tuple_command '${f[*]:0:13}': got '$got', want '${f[13]}'"
done <<'EOF'
deny|-|-|any|822|0.0.0.0/0|any|192.168.1.0/24|in|-|-|-|-|deny from 192.168.1.0/24 to any port 822
deny|-|-|tcp|822|::/0|any|::/0|in|-|-|-|-|deny 822/tcp
reject|-|log|any|any|0.0.0.0/0|any|203.0.113.10|in|eth0|-|-|-|reject in on eth0 log from 203.0.113.10
deny|-|-|any|any|0.0.0.0/0|any|0.0.0.0/0|in|-|-|-|-|deny to any
deny|-|-|tcp|22,800:900|0.0.0.0/0|any|0.0.0.0/0|in|-|-|-|-|deny 22,800:900/tcp
deny|-|-|tcp|22|0.0.0.0/0|any|0.0.0.0/0|in|-|-|OpenSSH|-|deny OpenSSH
deny|-|-|tcp|80,443|0.0.0.0/0|any|192.168.1.0/24|in|-|-|Nginx Full|-|deny from 192.168.1.0/24 to any app 'Nginx Full'
deny|-|-|tcp|822|192.168.1.10|any|0.0.0.0/0|in|-|-|-|-|deny to 192.168.1.10 port 822 proto tcp
deny|-|log-all|tcp|822|0.0.0.0/0|any|0.0.0.0/0|in|tailscale0|-|-|-|deny in on tailscale0 log-all to any port 822 proto tcp
deny|-|-|tcp|822|0.0.0.0/0|5000|192.168.1.0/24|in|-|-|-|-|deny from 192.168.1.0/24 port 5000 to any port 822 proto tcp
deny|-|-|any|822|::/0|any|2001:db8::/32|in|-|-|-|-|deny from 2001:db8::/32 to any port 822
deny|-|-|tcp|822|0.0.0.0/0|any|0.0.0.0/0|in|eth0|-|-|-|deny in on eth0 to any port 822 proto tcp
limit|-|log|tcp|822|0.0.0.0/0|any|0.0.0.0/0|in|-|-|-|-|limit log 822/tcp
deny|-|log-all|tcp|822|::/0|any|::/0|in|-|-|-|-|deny log-all 822/tcp
deny|-|-|tcp|822|0.0.0.0/0|any|0.0.0.0/0|in|tailscale+|-|-|-|deny in on tailscale+ to any port 822 proto tcp
deny|-|-|tcp|822|0.0.0.0/0|1024:65535|192.168.1.0/24|in|-|-|-|-|deny from 192.168.1.0/24 port 1024:65535 to any port 822 proto tcp
EOF
pass 'ufw_tuple_command prints a rule of the files as ufw show added does'

# --- ufw_shadowed: the first deny or reject rule that refuses a wanted SSH rule, in each IP version
shadow_is() {   # shadow_is WANT LABEL: ufw_shadowed on the rule files as they are now, "|" between the fields
    local got
    ufw_tuples_now
    got="$(ufw_shadowed)" || fail "ufw_shadowed $2: failed"
    got="$(tr '\t' '|' <<<"$got")"
    [[ $got == "$1" ]] || fail "ufw_shadowed $2: got:"$'\n'"$got"$'\n'"want:"$'\n'"$1"
}
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''
ufw_wanted_rules
SP4="limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: ssh')"
SP6="limit tcp 822 ::/0 any ::/0 in comment=$(hex 'server-prep: ssh')"
A4="allow tcp 822 0.0.0.0/0 any 192.168.1.50 in comment=$(hex 'server-prep: ssh admin')"
NET='deny any 822 0.0.0.0/0 any 192.168.1.0/24 in'
WA='allow from 192.168.1.50 to any port 822 proto tcp|server-prep: ssh admin'
# the issue: server-prep's old SSH rule, the operator's deny of the admin's network, and the wanted rule
# not there yet (the add appends it)
write_rules "$UFW_DIR/user.rules" "$SP4" "$NET"; write_rules "$UFW_DIR/user6.rules" "$SP6"
shadow_is "$WA|4|2|deny from 192.168.1.0/24 to any port 822|" 'with a deny of the admin network after the old SSH rule'
write_rules "$UFW_DIR/user.rules" "$SP4" "$NET" "$A4"
shadow_is "$WA|4|2|deny from 192.168.1.0/24 to any port 822|" 'with the wanted rule after the deny'
write_rules "$UFW_DIR/user.rules" "$SP4" "$A4" "$NET"
shadow_is '' 'with the deny after the wanted rule'
# what refuses: deny or reject, logged or not, protocol any or tcp, a port, range, list or every port, a
# source of any or a network that holds the admin, to any destination or to one of the server's own
# addresses (web-01's 192.168.1.10, or a network that holds it), no interface or one an admin can come in on.
# A rule from any source to any destination that user.rules has and user6.rules has not is named in the
# words that add it for IPv4 alone ("from 0.0.0.0/0"): ufw show added prints it like a rule for both
for c in "reject any 822 0.0.0.0/0 any 192.168.1.0/24 in|reject from 192.168.1.0/24 to any port 822" \
    "deny_log tcp 822 0.0.0.0/0 any 192.168.1.0/24 in|deny log from 192.168.1.0/24 to any port 822 proto tcp" \
    "deny tcp 800:900 0.0.0.0/0 any 192.168.1.0/24 in|deny from 192.168.1.0/24 to any port 800:900 proto tcp" \
    "deny tcp 22,822 0.0.0.0/0 any 192.168.1.0/24 in|deny from 192.168.1.0/24 to any port 22,822 proto tcp" \
    "deny any any 0.0.0.0/0 any 192.168.1.0/24 in|deny from 192.168.1.0/24" \
    "deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in|deny from 0.0.0.0/0 to any port 822 proto tcp" \
    "deny tcp 822 0.0.0.0/0 any 192.168.0.0/16 in|deny from 192.168.0.0/16 to any port 822 proto tcp" \
    "deny tcp 822 192.168.1.10 any 192.168.1.0/24 in|deny from 192.168.1.0/24 to 192.168.1.10 port 822 proto tcp" \
    "deny any 822 192.168.1.0/24 any 0.0.0.0/0 in|deny to 192.168.1.0/24 port 822" \
    "deny tcp 822 0.0.0.0/0 any 192.168.1.50 in_eth0|deny in on eth0 from 192.168.1.50 to any port 822 proto tcp" \
    "deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_wlp2s0|deny in on wlp2s0 from 0.0.0.0/0 to any port 822 proto tcp" \
    "deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_eth+|deny in on eth+ from 0.0.0.0/0 to any port 822 proto tcp" \
    "deny tcp 822 0.0.0.0/0 1024:65535 192.168.1.0/24 in|deny from 192.168.1.0/24 port 1024:65535 to any port 822 proto tcp" \
    "deny tcp 822 0.0.0.0/0 40000:40100 192.168.1.0/24 in|deny from 192.168.1.0/24 port 40000:40100 to any port 822 proto tcp" \
    "deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in comment=$(hex 'server-prep: something else')|deny from 192.168.1.0/24 to any port 822 proto tcp|server-prep: something else"; do
    IFS='|' read -r t want wc <<<"$c"
    write_rules "$UFW_DIR/user.rules" "$SP4" "$t"
    shadow_is "$WA|4|2|$want|$wc" "with: $t"
done
# what does not: allow and limit (they let the packet in), route and outgoing rules, another protocol or
# port, a source port no client picks (below 32768), a destination that is not the server's (another
# address or network, loopback), a network that does not hold the admin (another one, or one inside the
# admin's), loopback and Docker's bridges (br-+ too), the endlessh rule, a deny with a comment of the
# firewall step's (server-prep's own: a rule of earlier answers, which the cleanup deletes), a rule for
# IPv6 where the admin is IPv4
for t in 'allow any 822 0.0.0.0/0 any 192.168.1.0/24 in' 'limit tcp 822 0.0.0.0/0 any 192.168.1.0/24 in' \
    'route:deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in' 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 out' \
    'deny udp 822 0.0.0.0/0 any 192.168.1.0/24 in' 'deny tcp 823:900 0.0.0.0/0 any 192.168.1.0/24 in' \
    'deny tcp 9100 0.0.0.0/0 any 192.168.1.0/24 in' 'deny tcp 822 0.0.0.0/0 5000 192.168.1.0/24 in' \
    'deny tcp 822 192.168.1.99 any 192.168.1.0/24 in' 'deny tcp 822 127.0.0.1 any 0.0.0.0/0 in' \
    'deny tcp 822 203.0.113.0/24 any 0.0.0.0/0 in' 'deny tcp 822 0.0.0.0/0 any 192.168.2.0/24 in' \
    'deny tcp 822 0.0.0.0/0 any 192.168.1.128/25 in' 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_lo' \
    'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_docker0' 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_br-1a2b3c4d5e6f' \
    'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_docker_gwbridge' 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_br-+' \
    'deny tcp 822 0.0.0.0/0 1024:5000 192.168.1.0/24 in' \
    "allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: endlessh tarpit')" \
    "deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in comment=$(hex 'server-prep: ssh admin')"; do
    write_rules "$UFW_DIR/user.rules" "$SP4" "$t"; write_rules "$UFW_DIR/user6.rules" "$SP6" 'deny tcp 822 ::/0 any ::/0 in'
    shadow_is '' "with: $t"
done
# when `ip` gives no address of the server's, a deny to any address counts (a warning is safer than a lockout)
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 192.168.1.99 any 192.168.1.0/24 in'; write_rules "$UFW_DIR/user6.rules" "$SP6"
keep_addrs=("${FAKE_ADDRS[@]}"); FAKE_ADDRS=()
shadow_is "$WA|4|2|deny from 192.168.1.0/24 to 192.168.1.99 port 822 proto tcp|" 'with a deny to another address and no address of the server known'
FAKE_ADDRS=("${keep_addrs[@]}")
# an allow or limit rule that lets the admin in first ends the search: a later deny never meets the admin.
# Not one that lets in another network or a part of the wanted sources only, on another interface, to one
# address, outgoing or routed, nor a rule of earlier answers (the cleanup deletes it)
for t in 'allow tcp 822 0.0.0.0/0 any 192.168.0.0/16 in' 'limit any 822 0.0.0.0/0 any 0.0.0.0/0 in' \
    'allow any any 0.0.0.0/0 any 0.0.0.0/0 in' 'allow tcp 800:900 0.0.0.0/0 any 192.168.1.50 in' \
    'allow tcp 822 0.0.0.0/0 any 192.168.1.50 in_+' \
    "allow tcp 822 0.0.0.0/0 any 192.168.1.48/28 in comment=$(hex 'server-prep: something else')"; do
    write_rules "$UFW_DIR/user.rules" "$SP4" "$t" "$NET"
    shadow_is '' "with the deny after: $t"
done
for t in 'allow tcp 822 0.0.0.0/0 any 192.168.1.128/25 in' 'allow tcp 822 0.0.0.0/0 any 192.168.1.50 in_eth0' \
    'allow tcp 822 0.0.0.0/0 any 192.168.1.50 in_eth+' 'allow tcp 822 0.0.0.0/0 1024:65535 192.168.1.50 in' \
    'allow tcp 822 192.168.1.10 any 192.168.1.50 in' 'allow tcp 822 0.0.0.0/0 any 192.168.1.50 out' \
    'route:allow tcp 822 0.0.0.0/0 any 192.168.1.50 in' 'allow udp 822 0.0.0.0/0 any 192.168.1.50 in' \
    "allow tcp 822 0.0.0.0/0 any 192.168.0.0/16 in comment=$(hex 'server-prep: ssh admin')"; do
    write_rules "$UFW_DIR/user.rules" "$SP4" "$t" "$NET"
    shadow_is "$WA|4|3|deny from 192.168.1.0/24 to any port 822|" "with the deny after: $t"
done
# the first one that refuses, after rules that do not; the tuples of one app rule count once in the numbers
write_rules "$UFW_DIR/user.rules" 'allow tcp 80,443 0.0.0.0/0 any 0.0.0.0/0 Nginx%20Full - in' \
    'allow udp 443 0.0.0.0/0 any 0.0.0.0/0 Nginx%20Full - in' 'deny tcp 822 0.0.0.0/0 any 192.168.2.0/24 in' "$NET" \
    'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in'
write_rules "$UFW_DIR/user6.rules" "$SP6"
shadow_is "$WA|4|3|deny from 192.168.1.0/24 to any port 822|" 'after an app rule and a deny of another network'
# route and outgoing rules count in the numbers too, as "ufw status numbered" shows them
write_rules "$UFW_DIR/user.rules" "$SP4" "route:allow tcp 80 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: docker http')" \
    'allow tcp 25 0.0.0.0/0 any 0.0.0.0/0 out' "$NET"
shadow_is "$WA|4|4|deny from 192.168.1.0/24 to any port 822|" 'after a route rule and an outgoing rule'
# an admin network: a wider network refuses it, one inside it only narrows it
ADMIN_IPS=192.168.1.0/24; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in'
shadow_is '' 'with an admin network and a deny of a part of it'
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 192.168.0.0/16 in'
shadow_is 'allow from 192.168.1.0/24 to any port 822 proto tcp|server-prep: ssh admin|4|2|deny from 192.168.0.0/16 to any port 822 proto tcp|' \
    'with an admin network and a deny of a wider one'
# denies of parts that together hold the admin network refuse it too: the first of them counts. Not when
# they leave a part out, or an allow lets a part in before them; an allow after the deny of its part
# changes nothing. Their ports, protocols and actions may differ.
WNET24='allow from 192.168.1.0/24 to any port 822 proto tcp|server-prep: ssh admin'
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' 'deny any 800:900 0.0.0.0/0 any 192.168.1.128/26 in' \
    'reject tcp 822 0.0.0.0/0 any 192.168.1.192/26 in'
shadow_is "$WNET24|4|2|deny from 192.168.1.0/25 to any port 822 proto tcp|" 'with denies of three parts of the admin network that hold all of it'
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' 'deny tcp 822 0.0.0.0/0 any 192.168.1.128/26 in'
shadow_is '' 'with denies of two parts of the admin network that leave a part out'
write_rules "$UFW_DIR/user.rules" 'allow tcp 822 0.0.0.0/0 any 192.168.1.200 in' 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' \
    'deny tcp 822 0.0.0.0/0 any 192.168.1.128/25 in'
shadow_is '' 'with an allow of an admin address before denies of the two halves of the admin network'
write_rules "$UFW_DIR/user.rules" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' 'allow tcp 822 0.0.0.0/0 any 192.168.1.10 in' \
    'deny tcp 822 0.0.0.0/0 any 192.168.1.128/25 in'
shadow_is "$WNET24|4|1|deny from 192.168.1.0/25 to any port 822 proto tcp|" 'with an allow of an admin address after the deny of its half'
# a deny of a part on another port, or of a part of another network, is no part of it
write_rules "$UFW_DIR/user.rules" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' 'deny tcp 9100 0.0.0.0/0 any 192.168.1.128/25 in' \
    'deny tcp 822 0.0.0.0/0 any 192.168.2.0/25 in'
shadow_is '' 'with a deny of the other half on another port and of a part of another network'
# a deny of another network on the SSH port before them is no part either: the first deny of a part is named
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 10.0.0.0/8 in' 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' \
    'deny tcp 822 0.0.0.0/0 any 192.168.1.128/25 in'
shadow_is "$WNET24|4|3|deny from 192.168.1.0/25 to any port 822 proto tcp|" \
    'with a deny of another network before denies of the two halves of the admin network'
# denies of parts that already refuse all of it, then a deny of every source: the first part is still named,
# since an SSH rule put above the deny of every source would come after them. Parts that leave some of it
# out: that deny, which refuses the rest
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' 'deny tcp 822 0.0.0.0/0 any 192.168.1.128/25 in' \
    'deny any 822 0.0.0.0/0 any 0.0.0.0/0 in'
shadow_is "$WNET24|4|2|deny from 192.168.1.0/25 to any port 822 proto tcp|" \
    'with denies of the two halves of the admin network before a deny of every source'
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' 'deny tcp 822 0.0.0.0/0 any 192.168.1.128/26 in' \
    'deny any 822 0.0.0.0/0 any 0.0.0.0/0 in'
shadow_is "$WNET24|4|4|deny from 0.0.0.0/0 to any port 822|" \
    'with denies of two parts of the admin network that leave a part out, before a deny of every source'
# an IPv6 admin: the IPv6 rules, numbered after the IPv4 ones; to the server's IPv6 address too; nothing
# with IPV6=no (no IPv6 rule applies)
ADMIN_IPS=2001:db8::50; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$SP4" "$NET"; write_rules "$UFW_DIR/user6.rules" "$SP6" 'deny any 822 ::/0 any 2001:db8::/32 in'
shadow_is 'allow from 2001:db8::50 to any port 822 proto tcp|server-prep: ssh admin|6|4|deny from 2001:db8::/32 to any port 822|' \
    'with a deny of the admin IPv6 network'
write_rules "$UFW_DIR/user6.rules" "$SP6" 'deny any 822 2001:db8::99 any 2001:db8::/32 in' 'deny any 822 2001:db8::10 any 2001:db8::/32 in'
shadow_is 'allow from 2001:db8::50 to any port 822 proto tcp|server-prep: ssh admin|6|5|deny from 2001:db8::/32 to 2001:db8::10 port 822|' \
    'with denies of the admin IPv6 network to another address and to the server'"'"'s'
fake_v6 no; ufw_wanted_rules
shadow_is '' 'with an IPv6 admin and IPV6=no'
fake_v6 yes
# no SSH source (limit 822/tcp): a deny of a network only narrows it; a deny of every source on 822, any
# protocol (another key than 822/tcp), refuses it in each IP version
ADMIN_IPS=''; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$NET"; write_rules "$UFW_DIR/user6.rules" 'deny any 822 ::/0 any 2001:db8::/32 in'
shadow_is '' 'with limit 822/tcp wanted and denies of networks'
write_rules "$UFW_DIR/user.rules" 'deny any 822 0.0.0.0/0 any 0.0.0.0/0 in'; write_rules "$UFW_DIR/user6.rules" 'deny any 822 ::/0 any ::/0 in'
shadow_is $'limit 822/tcp|server-prep: ssh|4|1|deny 822|\nlimit 822/tcp|server-prep: ssh|6|2|deny 822|' \
    'with limit 822/tcp wanted and a deny 822 of every protocol'
# the tailnet rule: a deny on another interface never meets it; one on tailscale0 or on every interface
# does when it holds the tailnet's range (100.64.0.0/10, fd7a:115c:a1e0::/48), and a part of it only narrows it
PANEL_ACCESS=tailscale; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_eth0' 'deny tcp 822 0.0.0.0/0 any 100.100.100.100 in_tailscale0' \
    'deny tcp 822 0.0.0.0/0 any 100.64.0.0/10 in_tailscale0'
write_rules "$UFW_DIR/user6.rules" "$SP6" 'deny tcp 822 ::/0 any fd7a:115c:a1e0:ab12::/64 in' 'deny tcp 822 ::/0 any fd7a:115c:a1e0::/48 in'
shadow_is $'allow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|4|4|deny in on tailscale0 from 100.64.0.0/10 to any port 822 proto tcp|\nallow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|6|7|deny from fd7a:115c:a1e0::/48 to any port 822 proto tcp|' \
    'with the tailnet rule, a deny on eth0, denies of a part of the tailnet and of all of it'
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 100.64.0.0/10 in_eth0'; write_rules "$UFW_DIR/user6.rules" "$SP6" 'deny tcp 822 ::/0 any ::/0 in'
shadow_is 'allow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|6|4|deny from ::/0 to any port 822 proto tcp|' \
    'with the tailnet rule, a deny of the tailnet on eth0, and a deny 822/tcp for IPv6'
# a deny on "tailscale+" (iptables: every interface whose name starts with tailscale) refuses it too, as
# one on "+"; one on "eth+" never meets it
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_eth+' 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale+'
write_rules "$UFW_DIR/user6.rules" "$SP6" 'deny tcp 822 ::/0 any ::/0 in_+'
shadow_is $'allow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|4|3|deny in on tailscale+ from 0.0.0.0/0 to any port 822 proto tcp|\nallow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|6|5|deny in on + from ::/0 to any port 822 proto tcp|' \
    'with the tailnet rule, a deny on eth+, a deny on tailscale+ and one on +'
# an allow on tailscale0 or tailscale+ that lets the tailnet in, on every port, comes first: the deny after it never meets it
write_rules "$UFW_DIR/user.rules" "$SP4" 'allow any any 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0' 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in'
write_rules "$UFW_DIR/user6.rules" "$SP6" 'allow any any ::/0 any ::/0 in_tailscale+' 'deny tcp 822 ::/0 any ::/0 in'
shadow_is '' 'with the tailnet rule and an allow in on tailscale0 (tailscale+ for IPv6) before a deny 822/tcp'
# (a deny on tailscale0 for 822/tcp from anywhere has the tailnet rule's key: ufw_held_rules sees it)
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny_log any 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0'; write_rules "$UFW_DIR/user6.rules" "$SP6"
shadow_is 'allow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|4|2|deny in on tailscale0 log from 0.0.0.0/0 to any port 822|' \
    'with the tailnet rule and a deny on tailscale0, every protocol'
# the operator's deny or reject rule with the wanted key: ufw_keep_held reports it, not this
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in' 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0'
shadow_is '' 'with the tailnet rule held by a deny of the operator after a deny 822/tcp'
# but one with another action that lets SSH in (limit where the answers ask for allow) still comes after
# the deny, which refuses those logins first
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny tcp 822 0.0.0.0/0 any 0.0.0.0/0 in' 'limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0'
shadow_is 'allow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|4|2|deny from 0.0.0.0/0 to any port 822 proto tcp|' \
    'with the tailnet rule held by a limit of the operator after a deny 822/tcp'
# SSH rules only: a deny before an extra port is not the firewall step's business here (the add of 8080/tcp
# is checked like any other rule)
PANEL_ACCESS=''; ADMIN_IPS=192.168.1.50; EXTRA_PORTS=8080; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$A4" 'deny any 8080 0.0.0.0/0 any 0.0.0.0/0 in'
shadow_is '' 'with a deny before an extra port'
EXTRA_PORTS=''
# during a move of the SSH port, the temporary rule of the old port is a wanted SSH rule too; once the
# move is done, it is not wanted any more, and a deny on the old port does not count. The endlessh rule
# (an allow of 22 from anywhere) before the deny lets the admin in first.
CURRENT_SSH_PORTS='22 822 '; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$A4" 'deny tcp 22 0.0.0.0/0 any 192.168.1.0/24 in'
shadow_is 'allow from 192.168.1.50 to any port 22 proto tcp|server-prep: server-prep-temp admin|4|2|deny from 192.168.1.0/24 to any port 22 proto tcp|' \
    'during a move from 22, with a deny of the admin network on 22'
write_rules "$UFW_DIR/user.rules" "$A4" "allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: endlessh tarpit')" \
    'deny tcp 22 0.0.0.0/0 any 192.168.1.0/24 in'
shadow_is '' 'during a move from 22, with the endlessh rule before a deny of the admin network on 22'
CURRENT_SSH_PORTS='822 '; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$A4" 'deny tcp 22 0.0.0.0/0 any 192.168.1.0/24 in'
shadow_is '' 'once the move from 22 is done'
# rule files that cannot be read: nothing (the step goes by "ufw show added" alone, as before)
mv "$UFW_DIR/user.rules" "$UFW_DIR/user.keep"
shadow_is '' 'when user.rules cannot be read'
mv "$UFW_DIR/user.keep" "$UFW_DIR/user.rules"
pass 'ufw_shadowed: the first deny or reject rule that comes before a wanted SSH rule and holds its source and port (or the first of several that together hold it), per IP version, unless an allow lets the source in first; never another port or network, another destination than the server'"'"'s, loopback or a Docker bridge, a later rule or one of server-prep'"'"'s'

# --- ufw_exceptions: a rule of earlier answers whose delete would refuse sources the answers let in
exc_is() {   # exc_is WANT LABEL STALE...: ufw_exceptions on the rule files as they are now, "|" between the fields
    local got
    ufw_tuples_now
    got="$(ufw_exceptions "$(printf '%s\n' "${@:3}")")" || fail "ufw_exceptions $2: failed"
    got="$(tr '\t' '|' <<<"$got")"
    [[ $got == "$1" ]] || fail "ufw_exceptions $2: got:"$'\n'"$got"$'\n'"want:"$'\n'"$1"
}
S_A4=$'allow from 192.168.1.50 to any port 822 proto tcp\tserver-prep: ssh admin'
S_SP=$'limit 822/tcp\tserver-prep: ssh'
O4="allow tcp 822 0.0.0.0/0 any 203.0.113.4 in comment=$(hex 'server-prep: ssh admin')"
S_O4=$'allow from 203.0.113.4 to any port 822 proto tcp\tserver-prep: ssh admin'
write_rules "$UFW_DIR/user6.rules" "$SP6"
# 'allow admin, then deny the LAN', then answers that open SSH to everyone: the old admin rule is the
# deny's exception for 192.168.1.50, which the answers let in; it is kept by giving it a comment of the
# operator's (ufw keeps it in its place)
ADMIN_IPS=''; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$A4" "$NET"
exc_is "allow from 192.168.1.50 to any port 822 proto tcp|server-prep: ssh admin|limit 822/tcp|4|2|192.168.1.50|822|allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'|deny from 192.168.1.0/24 to any port 822|" \
    'with an old admin rule before a deny of its network, and SSH open to everyone' "$S_A4"
# not when the deny comes first (refused with the old rule or without it), when an allow of the operator's
# lets that address in before the deny, or when no old rule lets in an address the deny refuses (a guest
# network denied where SSH is open to everyone)
write_rules "$UFW_DIR/user.rules" "$NET" "$A4"
exc_is '' 'with the deny before the old admin rule' "$S_A4"
write_rules "$UFW_DIR/user.rules" "$A4" 'allow any 822 0.0.0.0/0 any 192.168.1.48/28 in' "$NET"
exc_is '' 'with an allow of the operator for the address before the deny' "$S_A4"
write_rules "$UFW_DIR/user.rules" "$O4" "$NET"
exc_is '' 'with an old admin rule outside the denied network' "$S_O4"
exc_is '' 'with a rule that is not one of earlier answers'
# an admin network that holds the old limit rule's deny of a part of it: inserted at the old rule's number
ADMIN_IPS=192.168.1.0/24; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny any 822 0.0.0.0/0 any 192.168.1.0/25 in'
exc_is "limit 822/tcp|server-prep: ssh|allow from 192.168.1.0/24 to any port 822 proto tcp|4|2|192.168.1.0/25|822|insert 1 allow from 192.168.1.0/25 to any port 822 proto tcp|deny from 192.168.1.0/25 to any port 822|" \
    'with an old limit rule before a deny of a part of the admin network' "$S_SP"
# once the operator's rule lets that part in above the old one, or the new rule comes before the deny: nothing
write_rules "$UFW_DIR/user.rules" 'allow tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' "$SP4" 'deny any 822 0.0.0.0/0 any 192.168.1.0/25 in'
exc_is '' 'with the operator rule for the part above the old limit rule' "$S_SP"
write_rules "$UFW_DIR/user.rules" "$SP4" "allow tcp 822 0.0.0.0/0 any 192.168.1.0/24 in comment=$(hex 'server-prep: ssh admin')" \
    'deny any 822 0.0.0.0/0 any 192.168.1.0/25 in'
exc_is '' 'with the new rule before the deny' "$S_SP"
# a deny that refuses every wanted source is ufw_shadowed's, not this
ADMIN_IPS=192.168.1.50; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$SP4" "$NET"
exc_is '' 'with a deny that holds the admin address' "$S_SP"
# the tailnet rule: a deny of a part of the tailnet after an old limit rule; inserted on tailscale0
ADMIN_IPS=''; PANEL_ACCESS=tailscale; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny any any 0.0.0.0/0 any 100.100.100.100 in'
exc_is "limit 822/tcp|server-prep: ssh|allow in on tailscale0 to any port 822 proto tcp|4|2|100.100.100.100|822|insert 1 allow in on tailscale0 from 100.100.100.100 to any port 822 proto tcp|deny from 100.100.100.100|" \
    'with the tailnet rule and a deny of a part of the tailnet after an old limit rule' "$S_SP"
# an old tailnet rule lets in the tailnet's range only (ufw_want_src), as the tailnet rule does: a deny of
# another network after it is no exception of its, with SSH open to everyone or to an admin network
TS4="allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 in_tailscale0 comment=$(hex 'server-prep: ssh tailscale')"
S_TS=$'allow in on tailscale0 to any port 822 proto tcp\tserver-prep: ssh tailscale'
PANEL_ACCESS=''; ADMIN_IPS=''; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$TS4" 'deny any any 0.0.0.0/0 any 203.0.113.0/24 in'
exc_is '' 'with an old tailnet rule before a deny of another network, and SSH open to everyone' "$S_TS"
write_rules "$UFW_DIR/user.rules" "$TS4" 'deny any any 0.0.0.0/0 any 100.100.100.100 in'
exc_is "allow in on tailscale0 to any port 822 proto tcp|server-prep: ssh tailscale|limit 822/tcp|4|2|100.100.100.100|822|insert 1 allow in on tailscale0 from 100.100.100.100 to any port 822 proto tcp|deny from 100.100.100.100|" \
    'with an old tailnet rule before a deny of a part of the tailnet, and SSH open to everyone' "$S_TS"
ADMIN_IPS=10.1.4.0/22; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$TS4" 'deny any 822 0.0.0.0/0 any 10.1.5.0/24 in'
exc_is '' 'with an old tailnet rule before a deny of a part of the admin network' "$S_TS"
# two rules of earlier answers before a deny of a part of the admin network: the cleanup deletes both, so
# neither lets that part in for the other one (named once: once for each part and rule)
ADMIN_IPS=192.168.1.0/24; ufw_wanted_rules
OLD16="allow tcp 822 0.0.0.0/0 any 192.168.0.0/16 in comment=$(hex 'server-prep: ssh admin')"
S_OLD16=$'allow from 192.168.0.0/16 to any port 822 proto tcp\tserver-prep: ssh admin'
write_rules "$UFW_DIR/user.rules" "$SP4" "$OLD16" 'deny any 822 0.0.0.0/0 any 192.168.1.0/25 in'
exc_is "limit 822/tcp|server-prep: ssh|allow from 192.168.1.0/24 to any port 822 proto tcp|4|3|192.168.1.0/25|822|insert 1 allow from 192.168.1.0/25 to any port 822 proto tcp|deny from 192.168.1.0/25 to any port 822|" \
    'with two rules of earlier answers before a deny of a part of the admin network' "$S_SP" "$S_OLD16"
# two denies of the operator's after the old rule, each of another part: both, so one run names them all.
# A later deny of a part already named is not
write_rules "$UFW_DIR/user.rules" "$SP4" 'deny any 822 0.0.0.0/0 any 192.168.1.0/26 in' 'deny any 822 0.0.0.0/0 any 192.168.1.128/26 in' \
    'deny any 822 0.0.0.0/0 any 192.168.1.0/27 in'
exc_is "limit 822/tcp|server-prep: ssh|allow from 192.168.1.0/24 to any port 822 proto tcp|4|2|192.168.1.0/26|822|insert 1 allow from 192.168.1.0/26 to any port 822 proto tcp|deny from 192.168.1.0/26 to any port 822|
limit 822/tcp|server-prep: ssh|allow from 192.168.1.0/24 to any port 822 proto tcp|4|3|192.168.1.128/26|822|insert 1 allow from 192.168.1.128/26 to any port 822 proto tcp|deny from 192.168.1.128/26 to any port 822|" \
    'with an old limit rule before denies of two parts of the admin network, and of a part of the first one' "$S_SP"
# a deny inside one that already refuses those sources before the old rule changes nothing: no exception
write_rules "$UFW_DIR/user.rules" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/25 in' "$SP4" 'deny any 822 0.0.0.0/0 any 192.168.1.0/26 in'
exc_is '' 'with a deny before the old rule that holds the deny after it' "$S_SP"
# one before the old rule on one interface, or from one source port range, does not refuse them on the others
ADMIN_IPS=''; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in_eth0' "$A4" "$NET"
exc_is "allow from 192.168.1.50 to any port 822 proto tcp|server-prep: ssh admin|limit 822/tcp|4|3|192.168.1.50|822|allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'|deny from 192.168.1.0/24 to any port 822|" \
    'with a deny on eth0 before the old admin rule and a deny of its network after it' "$S_A4"
write_rules "$UFW_DIR/user.rules" 'deny tcp 822 0.0.0.0/0 1024:65535 192.168.1.0/24 in' "$A4" "$NET"
exc_is "allow from 192.168.1.50 to any port 822 proto tcp|server-prep: ssh admin|limit 822/tcp|4|3|192.168.1.50|822|allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'|deny from 192.168.1.0/24 to any port 822|" \
    'with a deny from a source port range before the old admin rule and a deny of its network after it' "$S_A4"
# after the old rule, a deny from a client's source ports is its exception, from other ports it is not
write_rules "$UFW_DIR/user.rules" "$A4" 'deny tcp 822 0.0.0.0/0 1024:65535 192.168.1.0/24 in'
exc_is "allow from 192.168.1.50 to any port 822 proto tcp|server-prep: ssh admin|limit 822/tcp|4|2|192.168.1.50|822|allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'|deny from 192.168.1.0/24 port 1024:65535 to any port 822 proto tcp|" \
    'with a deny of the network from the client ports after the old admin rule' "$S_A4"
write_rules "$UFW_DIR/user.rules" "$A4" 'deny tcp 822 0.0.0.0/0 1024:5000 192.168.1.0/24 in'
exc_is '' 'with a deny of the network from ports no client picks after the old admin rule' "$S_A4"
# an old SSH rule on another port than a wanted SSH rule is never its exception
A2222="allow tcp 2222 0.0.0.0/0 any 192.168.1.50 in comment=$(hex 'server-prep: ssh admin')"
write_rules "$UFW_DIR/user.rules" "$A2222" "$NET"
exc_is '' 'with an old admin rule on port 2222 before a deny of its network on 822' \
    $'allow from 192.168.1.50 to any port 2222 proto tcp\tserver-prep: ssh admin'
# an allow of the operator's between the old rule and the deny that lets the address in only from some
# source ports, on one interface or to another address than the server's: the address still needs the old
# rule on its other connections, so the old rule is still the deny's exception
for t in 'allow tcp 822 0.0.0.0/0 40000:41000 192.168.1.50 in' 'allow tcp 822 0.0.0.0/0 any 192.168.1.50 in_eth0' \
    'allow tcp 822 203.0.113.99 any 192.168.1.50 in'; do
    write_rules "$UFW_DIR/user.rules" "$A4" "$t" "$NET"
    exc_is "allow from 192.168.1.50 to any port 822 proto tcp|server-prep: ssh admin|limit 822/tcp|4|3|192.168.1.50|822|allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'|deny from 192.168.1.0/24 to any port 822|" \
        "with the old admin rule, then $t, then a deny of its network" "$S_A4"
done
# a deny after the old rule that never meets an SSH packet of the admin's (on a Docker bridge, to another
# address than the server's) makes no exception
for t in 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in_docker0' 'deny tcp 822 192.168.1.99 any 192.168.1.0/24 in'; do
    write_rules "$UFW_DIR/user.rules" "$A4" "$t"
    exc_is '' "with the old admin rule, then $t" "$S_A4"
done
# the same for IPv6: an old IPv6 admin rule before a deny of its /32, with SSH open to everyone (the IPv6
# rules numbered after the IPv4 ones, none here)
A6="allow tcp 822 ::/0 any 2001:db8::50 in comment=$(hex 'server-prep: ssh admin')"
S_A6=$'allow from 2001:db8::50 to any port 822 proto tcp\tserver-prep: ssh admin'
write_rules "$UFW_DIR/user.rules"; write_rules "$UFW_DIR/user6.rules" "$A6" 'deny any 822 ::/0 any 2001:db8::/32 in'
exc_is "allow from 2001:db8::50 to any port 822 proto tcp|server-prep: ssh admin|limit 822/tcp|6|2|2001:db8::50|822|allow from 2001:db8::50 to any port 822 proto tcp comment 'kept: ssh admin'|deny from 2001:db8::/32 to any port 822|" \
    'with an old IPv6 admin rule before a deny of its network, and SSH open to everyone' "$S_A6"
write_rules "$UFW_DIR/user6.rules" "$SP6"
# a rule of earlier answers with another comment that lets the SSH port in, an extra port or a range that
# holds it, is a deny's exception too: deleting it would refuse the part of the admin network the deny
# refuses. Inserted at its number: re-adding it with another comment would keep the whole port open. So
# is one whose words are not the rule that keeps the part in (another port or protocol), even when it lets
# in that part alone: re-adding it with a comment of the operator's would keep nothing in above the deny.
ADMIN_IPS=192.168.1.0/24; ufw_wanted_rules
for c in "allow tcp 822 0.0.0.0/0 any 0.0.0.0/0 in|allow 822/tcp|extra" "allow tcp 800:900 0.0.0.0/0 any 0.0.0.0/0 in|allow 800:900/tcp|extra" \
    "allow tcp 800:900 0.0.0.0/0 any 192.168.1.0/25 in|allow from 192.168.1.0/25 to any port 800:900 proto tcp|extra" \
    "allow any 822 0.0.0.0/0 any 192.168.1.0/25 in|allow from 192.168.1.0/25 to any port 822|ssh admin"; do
    IFS='|' read -r t s sc <<<"$c"
    write_rules "$UFW_DIR/user.rules" "$t comment=$(hex "server-prep: $sc")" 'deny any 822 0.0.0.0/0 any 192.168.1.0/25 in'
    exc_is "$s|server-prep: $sc|allow from 192.168.1.0/24 to any port 822 proto tcp|4|2|192.168.1.0/25|822|insert 1 allow from 192.168.1.0/25 to any port 822 proto tcp|deny from 192.168.1.0/25 to any port 822|" \
        "with an old rule $s # $sc before a deny of a part of the admin network" "$s"$'\t'"server-prep: $sc"
done
# not one on another port or protocol, nor a deny of earlier answers (it lets no one in)
for c in "allow tcp 9100 0.0.0.0/0 any 0.0.0.0/0 in|allow 9100/tcp|extra" "allow udp 822 0.0.0.0/0 any 0.0.0.0/0 in|allow 822/udp|extra" \
    "deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in|deny from 192.168.1.0/24 to any port 822 proto tcp|ssh admin"; do
    IFS='|' read -r t s sc <<<"$c"
    write_rules "$UFW_DIR/user.rules" "$t comment=$(hex "server-prep: $sc")" 'deny any 822 0.0.0.0/0 any 192.168.1.0/25 in'
    exc_is '' "with an old rule $s before a deny of a part of the admin network" "$s"$'\t'"server-prep: $sc"
done
# a deny before the old rule that refuses every source both let in ends the search (refused with the old
# rule or without it): a deny of a part after it is no exception either
ADMIN_IPS=''; ufw_wanted_rules
write_rules "$UFW_DIR/user.rules" "$NET" "$A4" 'deny any 822 0.0.0.0/0 any 192.168.1.0/25 in'
exc_is '' 'with a deny of the network before the old admin rule and a deny of a part of it after it' "$S_A4"
# only incoming rules count: a route rule or an outgoing rule after the old rule never refuses an SSH login
for t in 'route:deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in' 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 out'; do
    write_rules "$UFW_DIR/user.rules" "$A4" "$t"
    exc_is '' "with the old admin rule, then $t" "$S_A4"
done
# ufw skips an insert whose key it has ("Skipping inserting existing rule"): when a rule other than the deny
# has the key of the rule that keeps the part in, the command of the to-do deals with it first. A rule of
# earlier answers after the deny (an admin rule a deny made shadowed in an earlier run): its delete, then
# the insert. One before the deny: its comment changed in its place, as for the old rule itself. The
# operator's allow after the deny: moved above it as it is, its comment quoted for the shell; the
# operator's deny: the insert takes its place.
ADMIN_IPS=192.168.0.0/16; ufw_wanted_rules
OLD24="allow tcp 822 0.0.0.0/0 any 192.168.1.0/24 in comment=$(hex 'server-prep: ssh admin')"
S_OLD24=$'allow from 192.168.1.0/24 to any port 822 proto tcp\tserver-prep: ssh admin'
EXC16='limit 822/tcp|server-prep: ssh|allow from 192.168.0.0/16 to any port 822 proto tcp|4'
write_rules "$UFW_DIR/user.rules" "$SP4" "$NET" "$OLD24"
exc_is "$EXC16|2|192.168.1.0/24|822|delete allow from 192.168.1.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin', then sudo ufw insert 1 allow from 192.168.1.0/24 to any port 822 proto tcp|deny from 192.168.1.0/24 to any port 822|" \
    'with an old limit rule, a deny of a part of the admin network, then an old rule with the key of the insert' "$S_SP" "$S_OLD24"
write_rules "$UFW_DIR/user.rules" "$SP4" "$OLD24" "$NET"
exc_is "$EXC16|3|192.168.1.0/24|822|allow from 192.168.1.0/24 to any port 822 proto tcp comment 'kept: ssh admin'|deny from 192.168.1.0/24 to any port 822|" \
    'with an old limit rule, an old rule with the key of the insert, then a deny of a part of the admin network' "$S_SP" "$S_OLD24"
write_rules "$UFW_DIR/user.rules" "$SP4" "$NET" "allow tcp 822 0.0.0.0/0 any 192.168.1.0/24 in comment=$(hex "bob's laptop")"
exc_is "$EXC16|2|192.168.1.0/24|822|delete allow from 192.168.1.0/24 to any port 822 proto tcp, then sudo ufw insert 1 allow from 192.168.1.0/24 to any port 822 proto tcp comment 'bob'\\''s laptop'|deny from 192.168.1.0/24 to any port 822|" \
    "with an old limit rule, a deny of a part of the admin network, then the operator's allow with the key of the insert" "$S_SP"
write_rules "$UFW_DIR/user.rules" "$SP4" "$NET" 'deny tcp 822 0.0.0.0/0 any 192.168.1.0/24 in'
exc_is "$EXC16|2|192.168.1.0/24|822|delete deny from 192.168.1.0/24 to any port 822 proto tcp, then sudo ufw insert 1 allow from 192.168.1.0/24 to any port 822 proto tcp|deny from 192.168.1.0/24 to any port 822|" \
    "with an old limit rule, a deny of a part of the admin network, then the operator's deny with the key of the insert" "$S_SP"
# a block list after an old rule: one pass, with no comparison of each deny with every part counted so
# far (that made 3000 denies take over 15 minutes)
ADMIN_IPS=''; ufw_wanted_rules
blk=(); for i in $(seq 1 200); do blk+=("deny any any 0.0.0.0/0 any 198.51.100.$((i % 250)) in"); done
for i in $(seq 1 100); do blk+=("deny any any 0.0.0.0/0 any 192.168.$((i % 250)).0/24 in"); done
write_rules "$UFW_DIR/user.rules" "allow tcp 800:900 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: extra')" "${blk[@]}"
eval "real_net_holds() $(declare -f ufw_net_holds | tail -n +2)"
ufw_net_holds() { printf x >> "$tmp/nh"; real_net_holds "$@"; }
rm -f "$tmp/nh"; ufw_tuples_now
got="$(ufw_exceptions $'allow 800:900/tcp\tserver-prep: extra' | grep -c .)"
eval "ufw_net_holds() $(declare -f real_net_holds | tail -n +2)"; unset -f real_net_holds
[[ $got -eq 300 && $(wc -c < "$tmp/nh") -lt 1500 ]] ||
    fail "ufw_exceptions with an old extra rule before a block list of 300 denies: $got line(s), $(wc -c < "$tmp/nh") address comparison(s)"
write_rules "$UFW_DIR/user.rules" "$TS4" "${blk[@]}"
PANEL_ACCESS=''; ufw_tuples_now
got="$(ufw_exceptions "$S_TS" iface | cut -f6 | tr '\n' ' ')"
[[ $got == "$(for i in $(seq 1 100); do printf '192.168.%s.0/24 ' "$((i % 250))"; done)" ]] ||
    fail "ufw_exceptions iface with an old tailnet rule before a block list: a deny of one address bans that device, a deny of a network is a loss; got: $got"
PANEL_ACCESS=''; ADMIN_IPS=192.168.1.50; ufw_wanted_rules
pass 'ufw_exceptions: a rule of earlier answers that lets in, before a deny of the operator, sources the answers let in after it (an SSH rule, or an extra port or range that holds the SSH port), IPv4 and IPv6; not when the deny comes first or never meets an SSH packet, an allow lets them all in first, or the deny holds every wanted source'

# --- step_firewall with a deny or reject rule that comes first (issue #247)
fake_cmd() {   # fake_cmd LABEL COMMAND: runs "sudo ufw WORDS... [comment 'TEXT']", a command of a to-do, on the fake ufw
    local c="${2#sudo ufw }" com="" re=" comment '([^']*)'$"
    local -a w=()
    if [[ $c =~ $re ]]; then com="${BASH_REMATCH[1]}"; c="${c%" comment '"*}"; fi
    read -ra w <<<"$c"
    if [[ -n $com ]]; then ufw "${w[@]}" comment "$com"; else ufw "${w[@]}"; fi > "$tmp/cmd" ||
        fail "$1: '$2' failed: $(cat "$tmp/cmd")"
    ! grep -q Skipping "$tmp/cmd" || fail "$1: ufw skipped '$2'"
}
apply_todo() {   # apply_todo LABEL: runs, on the fake ufw, the commands of the to-dos that put SSH rules above a deny
    local t one del ins n=0 re="or put the SSH rules? above it: (.+)$" pair="^sudo ufw delete (.+), then (sudo ufw insert [0-9]+ .+)$"
    local -a list=()
    for t in "${MANUAL_TODO[@]}"; do
        [[ $t =~ $re ]] || continue
        mapfile -t list < <(sed 's/; sudo ufw delete /\nsudo ufw delete /g' <<<"${BASH_REMATCH[1]}")
        for one in "${list[@]}"; do
            [[ $one =~ $pair ]] || fail "$1: not a delete and an insert: '$one'"
            del="sudo ufw delete ${BASH_REMATCH[1]}"; ins="${BASH_REMATCH[2]}"
            fake_cmd "$1" "$del"
            fake_cmd "$1" "$ins"   # skipped when the delete before it did not take the rule
            n=$((n + 1))
        done
    done
    [[ $n -gt 0 ]] || fail "$1: no to-do puts the SSH rule above the deny: $(printf '%s | ' "${MANUAL_TODO[@]}")"
}
apply_keep() {   # apply_keep LABEL: runs the commands of the to-dos that keep in the sources a rule of earlier answers lets in before a deny
    local t one n=0 re="keep them in with [^:]*: (.+); refuse them: "
    local -a list=()
    for t in "${MANUAL_TODO[@]}"; do
        [[ $t =~ $re ]] || continue
        mapfile -t list < <(sed 's/; sudo ufw /\nsudo ufw /g; s/, then sudo ufw /\nsudo ufw /g' <<<"${BASH_REMATCH[1]}")
        for one in "${list[@]}"; do fake_cmd "$1" "$one"; n=$((n + 1)); done
    done
    [[ $n -gt 0 ]] || fail "$1: no to-do keeps the sources in: $(printf '%s | ' "${MANUAL_TODO[@]}")"
}
LIMIT="limit 822/tcp comment 'server-prep: ssh'"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0

# The issue: SSH open to everyone (rate-limited) after a first run, then the operator's deny of a guest
# network on the SSH port, which ufw appends, then ADMIN_IPS=192.168.1.50 in that network. The plan, the
# dry run and the run keep the old SSH rule, and the run warns and fails with a to-do. The to-do's own
# commands put the new rule above the deny; the next run then deletes the old rule, and leaves the deny,
# which now comes after the wanted rule.
FAKE4=("$LIMIT" 'deny from 192.168.1.0/24 to any port 822'); FAKE6=("$LIMIT"); fake_files
before="$(rules46)"
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'Firewall cleanup .. none, the rules of earlier answers stay: a UFW rule the firewall step does not manage blocks allow from 192.168.1.50 to any port 822 proto tcp'* &&
    $out != *'limit 822/tcp  #'* ]] || fail "ufw_plan_cleanup with a deny of the admin network that comes first: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run with a deny of the admin network that comes first' 1
[[ $(rules46) == "$before" ]] || fail "step_firewall: the dry run changed the rules:"$'\n'"$(rules46)"
! grep -qF '[dry-run] ufw --force delete' "$tmp/out" ||
    fail "step_firewall: the dry run would delete a rule although a deny comes first:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with a deny of the admin network that comes first' 1
[[ $(rules46) == "4 $LIMIT"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"4 $ADMIN_RULE"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall with a deny of the admin network that comes first: the rules are:"$'\n'"$(rules46)"
grep -qF "the answers ask for 'allow from 192.168.1.50 to any port 822 proto tcp', but a UFW rule without the server-prep tag comes first for IPv4 and refuses it: deny from 192.168.1.0/24 to any port 822 (number 2 in sudo ufw status numbered)" "$tmp/out" ||
    fail "step_firewall: no warning for the deny that comes first:"$'\n'"$(cat "$tmp/out")"
[[ $STEP_NOTES == *'not applied for IPv4: allow from 192.168.1.50 to any port 822 proto tcp'* &&
    $STEP_NOTES == *'UFW rules of earlier answers kept: not applied: allow from 192.168.1.50 to any port 822 proto tcp'* &&
    ${MANUAL_TODO[*]} == *"sudo ufw status numbered after the firewall step: check it there), or put the SSH rule above it: sudo ufw delete allow from 192.168.1.50 to any port 822 proto tcp, then sudo ufw insert 2 allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"* ]] ||
    fail "step_firewall with a deny of the admin network that comes first: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
apply_todo 'the to-do of a deny of the admin network'
[[ $(rules46) == "4 $LIMIT"$'\n'"4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"6 $LIMIT" ]] ||
    fail "the to-do of a deny of the admin network: the rules are:"$'\n'"$(rules46)"
fw 'once the SSH rule is above the deny of the admin network' 0
[[ $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822' && $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: limit 822/tcp'* &&
    $STEP_NOTES != *'comes first'* ]] ||
    fail "step_firewall once the SSH rule is above the deny: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
pass 'step_firewall: a deny of the admin network that comes first keeps the old SSH rule, with a to-do whose commands apply the answers'

# The same for an IPv6 admin and a deny of a wider IPv6 network: numbered after the IPv4 rules
# (ufw_addr writes an IPv6 answer with python3)
if [[ $have_py -eq 1 ]]; then
    ADMIN6="allow from 2001:db8::50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    FAKE4=("$LIMIT"); FAKE6=("$LIMIT" 'deny from 2001:db8::/32 to any port 822'); fake_files; ADMIN_IPS=2001:db8::50
    fw 'with a deny of the admin IPv6 network that comes first' 1
    [[ $(rules46) == "4 $LIMIT"$'\n'"6 $LIMIT"$'\n6 deny from 2001:db8::/32 to any port 822\n'"6 $ADMIN6" ]] ||
        fail "step_firewall with a deny of the admin IPv6 network: the rules are:"$'\n'"$(rules46)"
    grep -qF "comes first for IPv6 and refuses it: deny from 2001:db8::/32 to any port 822 (number 3 in sudo ufw status numbered)" "$tmp/out" ||
        fail "step_firewall: no warning for the deny of the admin IPv6 network:"$'\n'"$(cat "$tmp/out")"
    apply_todo 'the to-do of a deny of the admin IPv6 network'
    fw 'once the SSH rule is above the deny of the admin IPv6 network' 0
    [[ $(rules46) == "6 $ADMIN6"$'\n6 deny from 2001:db8::/32 to any port 822' ]] ||
        fail "step_firewall once the SSH rule is above the deny of the admin IPv6 network: the rules are:"$'\n'"$(rules46)"
    pass 'step_firewall: a deny of a wider IPv6 network that comes first holds the cleanup back too, and its to-do applies the answers'
else
    pass 'step_firewall: a deny of a wider IPv6 network that comes first: not checked (no python3)'
fi

# The operator's deny 822/tcp with no source, after an old SSH rule and a deny on another port (which
# never counts): the old rule stays. Once the operator deletes the deny 822/tcp, it goes.
OLD="allow from 203.0.113.4 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$OLD" 'deny from 192.168.1.0/24 to any port 9100' 'deny 822/tcp'); FAKE6=('deny 822/tcp'); fake_files; ADMIN_IPS=192.168.1.50
fw 'with the operator deny 822/tcp after an old SSH rule' 1
rules46 | grep -qxF "4 $OLD" || fail "step_firewall with the operator deny 822/tcp: deleted the old SSH rule:"$'\n'"$(rules46)"
grep -qF "comes first for IPv4 and refuses it: deny 822/tcp (number 3 in sudo ufw status numbered)" "$tmp/out" ||
    fail "step_firewall: no warning for the operator deny 822/tcp:"$'\n'"$(cat "$tmp/out")"
[[ $STEP_NOTES != *9100* ]] || fail "step_firewall: the deny on 9100 counted: $STEP_NOTES"
ufw delete deny 822/tcp > /dev/null
fw 'once the operator deny 822/tcp is gone, with the deny on 9100 before the SSH rule' 0
[[ $(rules46) == $'4 deny from 192.168.1.0/24 to any port 9100\n'"4 $ADMIN_RULE" ]] ||
    fail "step_firewall once the operator deny 822/tcp is gone: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: a deny 822/tcp with no source that comes first holds the cleanup back; a deny on another port never does'

# server-prep's own rules never count: its old SSH rule, and a deny with a comment of the firewall step
# (a rule of earlier answers by its comment). A deny with the tag and another comment is another step's,
# and counts: the warning names it and its number, after server-prep's.
FAKE4=("$LIMIT" "deny from 192.168.1.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    "deny from 192.168.0.0/16 to any port 822 proto tcp comment 'server-prep: something else'"); FAKE6=("$LIMIT"); fake_files
fw "with a deny of server-prep's and one of another step" 1
grep -qF "the answers ask for 'allow from 192.168.1.50 to any port 822 proto tcp', but a UFW rule of another server-prep step comes first for IPv4 and refuses it: deny from 192.168.0.0/16 to any port 822 proto tcp # server-prep: something else (number 3 in sudo ufw status numbered)" "$tmp/out" ||
    fail "step_firewall: the warning does not name the other step's deny:"$'\n'"$(cat "$tmp/out")"
ufw delete deny from 192.168.0.0/16 to any port 822 proto tcp > /dev/null
fw "once the other step's deny is gone" 0
[[ $(rules46) == "4 $ADMIN_RULE" ]] || fail "step_firewall once the other step's deny is gone: the rules are:"$'\n'"$(rules46)"
pass "step_firewall: server-prep's own rules never count as a deny that comes first; another step's deny does"

# During a move of the SSH port from 22, the temporary rule of 22 is wanted: the operator's deny of the
# admin network on 22 holds back the cleanup on the SSH ports (the endlessh rule after it does not
# matter): the old SSH rule on 822 stays, 80/tcp of earlier answers goes (issue #249). Once the move is
# done, the deny on 22 no longer counts, and the temporary rule and the old SSH rule go. With the endlessh
# rule (an allow of 22 from anywhere) before the deny, the admin gets in on 22 first: nothing is held.
ENDLESSH="allow 22/tcp comment 'server-prep: endlessh tarpit'"
HTTP="allow 80/tcp comment 'server-prep: http'"
TEMP="allow from 192.168.1.50 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'"
OLD822="allow from 203.0.113.4 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$ADMIN_RULE" 'deny from 192.168.1.0/24 to any port 22 proto tcp' "$ENDLESSH" "$HTTP" "$OLD822"); FAKE6=("$ENDLESSH" "$HTTP"); fake_files
CURRENT_SSH_PORTS='22 822 '; PENDING=1
fw 'during a move from 22, with a deny of the admin network on 22' 1
rules46 | grep -qxF "4 $OLD822" || fail "step_firewall during a move from 22: deleted the old SSH rule on 822:"$'\n'"$(rules46)"
! rules46 | grep -qF "$HTTP" || fail "step_firewall during a move from 22: kept 80/tcp of earlier answers:"$'\n'"$(rules46)"
rules46 | grep -qxF "4 $TEMP" || fail "step_firewall during a move from 22: no temporary rule for 22:"$'\n'"$(rules46)"
grep -qF "the answers ask for 'allow from 192.168.1.50 to any port 22 proto tcp', but a UFW rule without the server-prep tag comes first for IPv4 and refuses it: deny from 192.168.1.0/24 to any port 22 proto tcp (number 2 in sudo ufw status numbered)" "$tmp/out" ||
    fail "step_firewall during a move from 22: no warning for the deny on 22:"$'\n'"$(cat "$tmp/out")"
CURRENT_SSH_PORTS='822 '; PENDING=0
fw 'once the move from 22 is done' 0
[[ $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 22 proto tcp\n'"4 $ENDLESSH"$'\n'"6 $ENDLESSH" ]] ||
    fail "step_firewall once the move from 22 is done: the rules are:"$'\n'"$(rules46)"
FAKE4=("$ADMIN_RULE" "$ENDLESSH" 'deny from 192.168.1.0/24 to any port 22 proto tcp' "$HTTP"); FAKE6=("$ENDLESSH" "$HTTP"); fake_files
CURRENT_SSH_PORTS='22 822 '; PENDING=1
fw 'during a move from 22, with the endlessh rule before a deny of the admin network on 22' 0
[[ $(rules46) != *"$HTTP"* && $STEP_NOTES != *'comes first'* ]] ||
    fail "step_firewall during a move from 22 with the endlessh rule first: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
CURRENT_SSH_PORTS='822 '; PENDING=0
pass 'step_firewall: during a move of the SSH port, a deny before the temporary rule of the old port holds back the cleanup on the SSH ports, unless an allow lets the admin in first; once the move is done it does not'

# With no rule of earlier answers, a deny that comes first only warns: nothing to keep, the step is OK
FAKE4=('deny from 192.168.1.0/24 to any port 822'); FAKE6=(); fake_files
[[ -z $(ufw_plan_cleanup 2>&1) ]] || fail "ufw_plan_cleanup with nothing to delete printed: $(ufw_plan_cleanup 2>&1)"
fw 'with a deny that comes first and no rule of earlier answers' 0
grep -qF 'comes first for IPv4 and refuses it: deny from 192.168.1.0/24 to any port 822 (number 1 in sudo ufw status numbered)' "$tmp/out" &&
    [[ $STEP_NOTES == *'not applied for IPv4: allow from 192.168.1.50'* && $STEP_NOTES != *'earlier answers kept'* &&
    ${MANUAL_TODO[*]} == *'sudo ufw insert 1 allow from 192.168.1.50 to any port 822 proto tcp'* ]] ||
    fail "step_firewall with a deny that comes first and no rule of earlier answers: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
pass 'step_firewall: with no rule of earlier answers, a deny that comes first only warns'

# A wanted rule for both IP versions (the tailnet rule) that the operator's deny 822/tcp for IPv6 alone
# refuses: the to-do moves the IPv6 half alone ("from ::/0"), and leaves the IPv4 one as it is
TSR="allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"
FAKE4=("$ADMIN_RULE"); FAKE6=('deny 822/tcp'); fake_files; ADMIN_IPS=''; PANEL_ACCESS=tailscale
fw 'with the operator deny 822/tcp for IPv6 alone and the tailnet rule' 1
[[ $(rules46) == "4 $ADMIN_RULE"$'\n'"4 $TSR"$'\n6 deny 822/tcp\n'"6 $TSR" ]] ||
    fail "step_firewall with the operator deny 822/tcp for IPv6 alone and the tailnet rule: the rules are:"$'\n'"$(rules46)"
[[ ${MANUAL_TODO[*]} == *"sudo ufw delete allow in on tailscale0 from ::/0 to any port 822 proto tcp, then sudo ufw insert 3 allow in on tailscale0 from ::/0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"* ]] ||
    fail "step_firewall with the operator deny 822/tcp for IPv6 alone and the tailnet rule: todo '${MANUAL_TODO[*]}'"
apply_todo 'the to-do of the tailnet rule'
fw 'once the tailnet rule is above the IPv6 deny' 0
[[ $(rules46) == "4 $TSR"$'\n'"6 $TSR"$'\n6 deny 822/tcp' ]] ||
    fail "step_firewall once the tailnet rule is above the IPv6 deny: the rules are:"$'\n'"$(rules46)"
PANEL_ACCESS=''
pass 'step_firewall: a wanted rule for both IP versions refused in one gets a to-do for that IP version alone'

# Route and outgoing rules count in the numbers, as "ufw status numbered" shows them: the warning names
# the deny's number, and the to-do's insert lands right above it, not above the route rule. The route rule
# is the operator's: one of earlier answers, on another port than SSH's, goes in the same run (issue #249)
ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''; EXPOSE_WEB=no; EXTRA_PORTS=''; CURRENT_SSH_PORTS='822 '; PENDING=0; DRY_RUN=0
DHTTP='route allow 9000/tcp'
FAKE4=("$LIMIT" "$DHTTP" 'allow out 25/tcp' 'deny from 192.168.1.0/24 to any port 822'); FAKE6=("$LIMIT" "$DHTTP" 'allow out 25/tcp'); fake_files
fw 'with a route and an outgoing rule before the deny' 1
grep -qF "comes first for IPv4 and refuses it: deny from 192.168.1.0/24 to any port 822 (number 4 in sudo ufw status numbered)" "$tmp/out" ||
    fail "step_firewall with a route and an outgoing rule before the deny: the warning does not name number 4:"$'\n'"$(cat "$tmp/out")"
apply_todo 'the to-do after a route and an outgoing rule'
[[ $(rules46) == "4 $LIMIT"$'\n'"4 $DHTTP"$'\n4 allow out 25/tcp\n'"4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"6 $LIMIT"$'\n'"6 $DHTTP"$'\n6 allow out 25/tcp' ]] ||
    fail "the to-do after a route and an outgoing rule: the rules are:"$'\n'"$(rules46)"
fw 'once the SSH rule is right above the deny' 0
[[ $(rules46) == "4 $DHTTP"$'\n4 allow out 25/tcp\n'"4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"6 $DHTTP"$'\n6 allow out 25/tcp' ]] ||
    fail "step_firewall once the SSH rule is right above the deny: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: route and outgoing rules count in the number of the deny, so the to-do puts the SSH rule right above it'

# One deny that refuses two wanted SSH rules: one warning and one to-do, which names the deny's number
# once and inserts both rules at it (each insert pushes the deny one place down)
ADMIN_IPS='192.168.1.50 192.168.1.60'
ADMIN60="allow from 192.168.1.60 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$LIMIT" 'deny from 192.168.1.0/24 to any port 822'); FAKE6=("$LIMIT"); fake_files
fw 'with a deny that refuses two admin addresses' 1
grep -qF "the answers ask for 'allow from 192.168.1.50 to any port 822 proto tcp' and 'allow from 192.168.1.60 to any port 822 proto tcp', but a UFW rule without the server-prep tag comes first for IPv4 and refuses them: deny from 192.168.1.0/24 to any port 822 (number 2 in sudo ufw status numbered)" "$tmp/out" ||
    fail "step_firewall with a deny that refuses two admin addresses: no single warning for both:"$'\n'"$(cat "$tmp/out")"
n=0
for t in "${MANUAL_TODO[@]}"; do [[ $t != *'(number 2 in sudo ufw status numbered'* ]] || n=$((n + 1)); done
[[ $n -eq 1 ]] || fail "step_firewall with a deny that refuses two admin addresses: $n to-dos name the deny's number: $(printf '%s | ' "${MANUAL_TODO[@]}")"
apply_todo 'the to-do of two admin addresses'
fw 'once both SSH rules are above the deny' 0
[[ $(rules46) == "4 $ADMIN60"$'\n'"4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822' ]] ||
    fail "step_firewall once both SSH rules are above the deny: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: one deny that refuses two SSH rules gets one to-do, whose inserts put both above it'

# Two denies in one IP version that each refuse another SSH rule, with a deny of the operator's between them
# that narrows the second SSH rule (a guest half of an admin network). An insert moves the rules from its
# number on down by one, so the to-dos go from the highest number down and say so: run in that order, each
# SSH rule lands right above its deny, and the guest half stays refused. The lower one first would leave the
# higher deny a number too high, and its SSH rule would land below the guest half's deny.
ADMIN_IPS='192.168.1.50 192.168.2.0/24'
NET2="allow from 192.168.2.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$ADMIN60" 'deny from 192.168.1.0/24 to any port 822' 'deny from 192.168.2.128/25 to any port 822' 'deny 822'); FAKE6=(); fake_files
fw 'with two denies that each refuse an SSH rule, and a deny of a part of the second one between them' 1
[[ ${MANUAL_TODO[*]} == *'sudo ufw insert 4 allow from 192.168.2.0/24 to any port 822 proto tcp'*'sudo ufw insert 2 allow from 192.168.1.50 to any port 822 proto tcp'* &&
    ${MANUAL_TODO[*]} == *'Each sudo ufw insert moves the rules from its number on down by one: the to-dos give them from the highest number down, so run them in that order.'* ]] ||
    fail "step_firewall with two denies that each refuse an SSH rule: todo '${MANUAL_TODO[*]}'"
apply_todo 'the to-dos of two denies that each refuse an SSH rule'
[[ $(rules46) == "4 $ADMIN60"$'\n'"4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n4 deny from 192.168.2.128/25 to any port 822\n'"4 $NET2"$'\n4 deny 822' ]] ||
    fail "the to-dos of two denies that each refuse an SSH rule: the rules are:"$'\n'"$(rules46)"
fw 'once both SSH rules are above their denies' 0
[[ $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n4 deny from 192.168.2.128/25 to any port 822\n'"4 $NET2"$'\n4 deny 822' ]] ||
    fail "step_firewall once both SSH rules are above their denies: the rules are:"$'\n'"$(rules46)"
# one to-do alone says nothing of the order
FAKE4=("$LIMIT" 'deny from 192.168.1.0/24 to any port 822'); FAKE6=("$LIMIT"); fake_files
fw 'with one deny that refuses one of the SSH rules' 1
[[ ${MANUAL_TODO[*]} != *'Each sudo ufw insert'* ]] || fail "step_firewall with one deny that refuses one of the SSH rules: todo '${MANUAL_TODO[*]}'"
pass 'step_firewall: the to-dos of two denies that each refuse an SSH rule go from the highest number down, so a deny of the operator'"'"'s between them still narrows the second SSH rule'

# Denies of the two halves of the admin network before a deny of every source: the warning names the first
# half, and its to-do puts the SSH rule above both halves, so the next run is OK. (Above the deny of every
# source, it would still come after the halves, and the next run would name the first half.)
ADMIN_IPS=192.168.1.0/24
NET24="allow from 192.168.1.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$LIMIT" 'deny from 192.168.1.0/25 to any port 822' 'deny from 192.168.1.128/25 to any port 822' 'deny 822'); FAKE6=(); fake_files
fw 'with denies of the two halves of the admin network before a deny 822' 1
grep -qF 'comes first for IPv4 and refuses it: deny from 192.168.1.0/25 to any port 822 (number 2 in sudo ufw status numbered)' "$tmp/out" ||
    fail "step_firewall with denies of the two halves before a deny 822: no warning for the first half:"$'\n'"$(cat "$tmp/out")"
apply_todo 'the to-do of denies of the two halves before a deny 822'
fw 'once the SSH rule is above the denies of both halves and the deny 822' 0
[[ $(rules46) == "4 $NET24"$'\n4 deny from 192.168.1.0/25 to any port 822\n4 deny from 192.168.1.128/25 to any port 822\n4 deny 822' ]] ||
    fail "step_firewall once the SSH rule is above the denies of both halves and the deny 822: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: denies of parts that refuse an SSH source together, before a deny of every source, get the to-do that puts the SSH rule above the first part'

# An old limit rule before two denies of the operator's, each of another part of the admin network: one run
# names both, with one to-do each, from the highest number down; the next run is OK
FAKE4=("$LIMIT" 'deny from 192.168.1.0/26 to any port 822' 'deny from 192.168.1.128/26 to any port 822'); FAKE6=(); fake_files
fw 'with an old limit rule before denies of two parts of the admin network' 1
[[ ${MANUAL_TODO[*]} == *'keep them in with a rule of your own above it: sudo ufw insert 1 allow from 192.168.1.128/26 to any port 822 proto tcp'*'keep them in with a rule of your own above it: sudo ufw insert 1 allow from 192.168.1.0/26 to any port 822 proto tcp'* ]] ||
    fail "step_firewall with an old limit rule before denies of two parts of the admin network: todo '${MANUAL_TODO[*]}'"
apply_keep 'the to-dos of an old limit rule before denies of two parts of the admin network'
fw 'once the operator lets both parts in above the old limit rule' 0
[[ $(rules46) == $'4 allow from 192.168.1.0/26 to any port 822 proto tcp\n4 allow from 192.168.1.128/26 to any port 822 proto tcp\n4 deny from 192.168.1.0/26 to any port 822\n4 deny from 192.168.1.128/26 to any port 822\n'"4 $NET24" ]] ||
    fail "step_firewall once the operator lets both parts in above the old limit rule: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: an old SSH rule before two denies of the operator'"'"'s, each of another part, gets both to-dos in one run'

# The operator's own rule with the wanted key after their deny: the to-do moves it as it is, without
# server-prep's comment, so it stays theirs and no later run deletes it
ADMIN_IPS=192.168.1.50
FAKE4=("$LIMIT" 'deny from 192.168.1.0/24 to any port 822' 'allow from 192.168.1.50 to any port 822 proto tcp'); FAKE6=("$LIMIT"); fake_files
fw "with the operator's own rule for the admin after their deny" 1
[[ ${MANUAL_TODO[*]} == *'or put the SSH rule above it: sudo ufw delete allow from 192.168.1.50 to any port 822 proto tcp, then sudo ufw insert 2 allow from 192.168.1.50 to any port 822 proto tcp'* &&
    ${MANUAL_TODO[*]} != *'insert 2 allow from 192.168.1.50 to any port 822 proto tcp comment'* ]] ||
    fail "step_firewall with the operator's own rule after their deny: todo '${MANUAL_TODO[*]}'"
apply_todo "the to-do that moves the operator's rule"
fw "once the operator's rule is above their deny" 0
[[ $(rules46) == $'4 allow from 192.168.1.50 to any port 822 proto tcp\n4 deny from 192.168.1.0/24 to any port 822' ]] ||
    fail "step_firewall once the operator's rule is above their deny: the rules are:"$'\n'"$(rules46)"
pass "step_firewall: the to-do moves the operator's own SSH rule above their deny without server-prep's comment"

# A deny to one of the server's own addresses counts like a deny to any address; one to another address
# never meets an SSH packet, so the old rule goes
FAKE4=("$LIMIT" 'deny from 192.168.1.0/24 to 192.168.1.10 port 822 proto tcp'); FAKE6=("$LIMIT"); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'Firewall cleanup .. none, the rules of earlier answers stay: a UFW rule the firewall step does not manage blocks allow from 192.168.1.50 to any port 822 proto tcp'* ]] ||
    fail "ufw_plan_cleanup with a deny to the server address: the plan is:"$'\n'"$out"
fw 'with a deny to the server address' 1
grep -qF "refuses it: deny from 192.168.1.0/24 to 192.168.1.10 port 822 proto tcp (number 2 in sudo ufw status numbered)" "$tmp/out" &&
    rules46 | grep -qxF "4 $LIMIT" || fail "step_firewall with a deny to the server address:"$'\n'"$(rules46)"$'\n'"$(cat "$tmp/out")"
FAKE4=("$LIMIT" 'deny from 192.168.1.0/24 to 192.168.1.99 port 822 proto tcp'); FAKE6=("$LIMIT"); fake_files
fw 'with a deny to another address' 0
[[ $(rules46) == $'4 deny from 192.168.1.0/24 to 192.168.1.99 port 822 proto tcp\n'"4 $ADMIN_RULE" ]] ||
    fail "step_firewall with a deny to another address: the rules are:"$'\n'"$(rules46)"
pass "step_firewall: a deny to one of the server's own addresses holds the cleanup back; one to another address does not"

# An allow of the operator's that lets the admin in before their deny: nothing is refused, the old rule
# goes. The same on the tailnet, with "allow in on tailscale0" (every port) before a deny 822/tcp. A deny
# on a Docker bridge never meets the admin either.
ADMIN_IPS=10.0.0.5
FAKE4=("$OLD" 'allow from 10.0.0.0/8 to any port 822 proto tcp' 'deny 822/tcp'); FAKE6=('deny 822/tcp'); fake_files
fw 'with an allow of the admin network before the operator deny 822/tcp' 0
[[ $(rules46) == $'4 allow from 10.0.0.0/8 to any port 822 proto tcp\n4 deny 822/tcp\n'"4 allow from 10.0.0.5 to any port 822 proto tcp comment 'server-prep: ssh admin'"$'\n6 deny 822/tcp' &&
    $STEP_NOTES != *'comes first'* ]] ||
    fail "step_firewall with an allow before the operator deny 822/tcp: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
ADMIN_IPS=''; PANEL_ACCESS=tailscale
FAKE4=("$OLD" 'allow in on tailscale0' 'deny 822/tcp'); FAKE6=('allow in on tailscale0' 'deny 822/tcp'); fake_files
fw 'with an allow in on tailscale0 before the operator deny 822/tcp' 0
[[ $(rules46) == $'4 allow in on tailscale0\n4 deny 822/tcp\n'"4 $TSR"$'\n6 allow in on tailscale0\n6 deny 822/tcp\n'"6 $TSR" ]] ||
    fail "step_firewall with an allow in on tailscale0 before the operator deny 822/tcp: the rules are:"$'\n'"$(rules46)"
ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''
FAKE4=("$OLD" 'deny in on docker0 to any port 822 proto tcp'); FAKE6=('deny in on docker0 to any port 822 proto tcp'); fake_files
fw 'with a deny on docker0' 0
[[ $(rules46) == $'4 deny in on docker0 to any port 822 proto tcp\n'"4 $ADMIN_RULE"$'\n6 deny in on docker0 to any port 822 proto tcp' ]] ||
    fail "step_firewall with a deny on docker0: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: an allow that lets the admin in before a deny, or a deny on a Docker bridge, holds nothing back'

# 'allow admin, then deny the LAN', then answers that open SSH to everyone (rate-limited): the deny only
# narrows the new rule, but the old admin rule is its exception, so deleting it would refuse 192.168.1.50,
# which the answers let in. The plan, the dry run and the run keep it, and the run fails. The to-do's
# first command makes it the operator's (ufw keeps it in its place); the next run is OK. Its second
# command deletes it, to refuse that address; the next run is OK too.
ADMIN_IPS=''
FAKE4=("$ADMIN_RULE" 'deny from 192.168.1.0/24 to any port 822'); FAKE6=(); fake_files
before="$(rules46)"
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'Firewall cleanup .. none, the rules of earlier answers stay: deleting allow from 192.168.1.50 to any port 822 proto tcp would refuse new SSH logins from 192.168.1.50 (IPv4), which the answers let in: deny from 192.168.1.0/24 to any port 822 comes next'* ]] ||
    fail "ufw_plan_cleanup with an old admin rule before a deny of its network: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run with an old admin rule before a deny of its network' 1
[[ $(rules46) == "$before" ]] || fail "step_firewall: the dry run changed the rules:"$'\n'"$(rules46)"
! grep -qF '[dry-run] ufw --force delete' "$tmp/out" ||
    fail "step_firewall: the dry run would delete the old admin rule:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with an old admin rule before a deny of its network' 1
[[ $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall with an old admin rule before a deny of its network: the rules are:"$'\n'"$(rules46)"
grep -qF "the UFW rule server-prep added for earlier answers 'allow from 192.168.1.50 to any port 822 proto tcp' lets 192.168.1.50 in on port 822 before a UFW rule without the server-prep tag, which refuses them for IPv4: deny from 192.168.1.0/24 to any port 822 (number 2 in sudo ufw status numbered)" "$tmp/out" ||
    fail "step_firewall: no warning for the old admin rule before a deny of its network:"$'\n'"$(cat "$tmp/out")"
[[ $STEP_NOTES == *'UFW rules of earlier answers kept: deleting allow from 192.168.1.50 to any port 822 proto tcp would refuse'* &&
    ${MANUAL_TODO[*]} == *"keep them in with a rule of your own above it: sudo ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'; refuse them: sudo ufw delete allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'; or delete or change that rule (number 2 in sudo ufw status numbered"* ]] ||
    fail "step_firewall with an old admin rule before a deny of its network: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
apply_keep 'the to-do of an old admin rule before a deny of its network'
fw "once the old admin rule is the operator's" 0
[[ $(rules46) == "4 allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall once the old admin rule is the operator's: the rules are:"$'\n'"$(rules46)"
FAKE4=("$ADMIN_RULE" 'deny from 192.168.1.0/24 to any port 822' "$LIMIT"); FAKE6=("$LIMIT"); fake_files
fw 'with an old admin rule before a deny of its network, again' 1
fake_cmd 'the to-do command that refuses the address' "sudo ufw delete allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
fw 'once the old admin rule is deleted by hand' 0
[[ $(rules46) == $'4 deny from 192.168.1.0/24 to any port 822\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall once the old admin rule is deleted by hand: the rules are:"$'\n'"$(rules46)"
pass "step_firewall: an old SSH rule that a deny of the operator's makes an exception for an address the answers let in stays; the to-do keeps the address in or refuses it"

# The same with an admin network, and an old limit rule before a deny of a part of it: the to-do inserts a
# rule of the operator's for that part at the old rule's number
ADMIN_IPS=192.168.1.0/24
NET24="allow from 192.168.1.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$LIMIT" 'deny from 192.168.1.0/25 to any port 822'); FAKE6=("$LIMIT"); fake_files
fw 'with an old limit rule before a deny of a part of the admin network' 1
grep -qF "lets 192.168.1.0/25 in on port 822 before a UFW rule without the server-prep tag, which refuses them for IPv4: deny from 192.168.1.0/25 to any port 822 (number 2 in sudo ufw status numbered)" "$tmp/out" &&
    rules46 | grep -qxF "4 $LIMIT" ||
    fail "step_firewall with an old limit rule before a deny of a part of the admin network:"$'\n'"$(rules46)"$'\n'"$(cat "$tmp/out")"
[[ ${MANUAL_TODO[*]} == *'keep them in with a rule of your own above it: sudo ufw insert 1 allow from 192.168.1.0/25 to any port 822 proto tcp; refuse them: sudo ufw delete limit 822/tcp comment '"'server-prep: ssh'"* &&
    ${MANUAL_TODO[*]} != *'Each sudo ufw insert'* ]] ||
    fail "step_firewall with an old limit rule before a deny of a part of the admin network: todo '${MANUAL_TODO[*]}'"
apply_keep 'the to-do of an old limit rule before a deny of a part of the admin network'
fw 'once the operator lets that part in above the old limit rule' 0
[[ $(rules46) == $'4 allow from 192.168.1.0/25 to any port 822 proto tcp\n4 deny from 192.168.1.0/25 to any port 822\n'"4 $NET24" ]] ||
    fail "step_firewall once the operator lets that part in above the old limit rule: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: an old limit rule before a deny of a part of the admin network stays until a rule of the operator lets that part in'

# The tailnet rule after an old limit rule: a deny of all the tailnet (100.64.0.0/10) refuses it
# (ufw_shadowed), a deny of a part of it makes the old rule its exception (ufw_exceptions). Both keep it.
ADMIN_IPS=''; PANEL_ACCESS=tailscale
FAKE4=("$LIMIT" 'deny from 100.64.0.0/10'); FAKE6=("$LIMIT"); fake_files
fw 'with an old limit rule before a deny of the tailnet' 1
grep -qF "the answers ask for 'allow in on tailscale0 to any port 822 proto tcp', but a UFW rule without the server-prep tag comes first for IPv4 and refuses it: deny from 100.64.0.0/10 (number 2 in sudo ufw status numbered)" "$tmp/out" &&
    rules46 | grep -qxF "4 $LIMIT" || fail "step_firewall with an old limit rule before a deny of the tailnet:"$'\n'"$(rules46)"$'\n'"$(cat "$tmp/out")"
FAKE4=("$LIMIT" 'deny from 100.100.100.100'); FAKE6=("$LIMIT"); fake_files
fw 'with an old limit rule before a deny of a part of the tailnet' 1
grep -qF "lets 100.100.100.100 in on port 822 before a UFW rule without the server-prep tag, which refuses them for IPv4: deny from 100.100.100.100 (number 2 in sudo ufw status numbered)" "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *'sudo ufw insert 1 allow in on tailscale0 from 100.100.100.100 to any port 822 proto tcp'* ]] &&
    rules46 | grep -qxF "4 $LIMIT" ||
    fail "step_firewall with an old limit rule before a deny of a part of the tailnet:"$'\n'"$(rules46)"$'\n'"todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
PANEL_ACCESS=''
pass 'step_firewall: a deny of the tailnet refuses the tailnet rule, and a deny of a part of it keeps an old SSH rule that comes first'

# A wanted rule refused in both IP versions is named once in the plan, and in the note that keeps the old rules
ADMIN_IPS=''
FAKE4=("$OLD" 'deny 822'); FAKE6=('deny 822'); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'Firewall cleanup .. none, the rules of earlier answers stay: a UFW rule the firewall step does not manage blocks limit 822/tcp' &&
    $(grep -o 'limit 822/tcp' <<<"$out" | wc -l) -eq 1 ]] || fail "ufw_plan_cleanup with a deny 822 in both IP versions: the plan is:"$'\n'"$out"
fw 'with a deny 822 in both IP versions' 1
[[ $STEP_NOTES == *'UFW rules of earlier answers kept: not applied: limit 822/tcp'* && $STEP_NOTES != *'not applied: limit 822/tcp, '* ]] ||
    fail "step_firewall with a deny 822 in both IP versions: notes '$STEP_NOTES'"
pass 'ufw_unapplied names a wanted rule refused in both IP versions once'

# UFW off (Debian installs it off, or the operator turned it off), and a deny of the operator's that would
# refuse the admin once UFW is on: the deny refuses no one yet, so the step leaves UFW off, warns and
# fails; the dry run does not turn it on either. Once the to-do's commands put the SSH rule above the
# deny, a run turns UFW on. With an old SSH rule after the deny, the same: it is kept, and UFW stays off.
ADMIN_IPS=192.168.1.50; PANEL_ACCESS=''
FAKE4=('deny from 192.168.1.0/24 to any port 822'); FAKE6=(); fake_files; FAKE_UP=0
DRY_RUN=1
fw 'dry run with UFW off and a deny that would refuse the admin' 1
! grep -qF '[dry-run] ufw --force enable' "$tmp/out" ||
    fail "step_firewall: the dry run would turn UFW on although a deny would refuse the admin:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with UFW off and a deny that would refuse the admin' 1
[[ $FAKE_UP -eq 0 && " ${CALLS[*]} " != *' enable '* ]] || fail "step_firewall turned UFW on although a deny would refuse the admin: $(printf '%s; ' "${CALLS[@]}")"
grep -qF 'UFW stays off: turning it on now would refuse the new SSH logins named above' "$tmp/out" &&
    [[ $STEP_NOTES == *'UFW not enabled: a UFW rule the firewall step does not manage would refuse SSH rules the answers ask for'* &&
    $STEP_NOTES != *'UFW enabled'* && ${MANUAL_TODO[*]} == *'the firewall step left UFW off'* ]] ||
    fail "step_firewall with UFW off and a deny that would refuse the admin: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
# with UFW off, "ufw status numbered" prints "Status: inactive" alone: the warning and the to-do say where
# the number comes from instead of sending the operator there, with the grep that numbers the rules there
where="number 1 among the rules of $UFW_DIR/user.rules, then of $UFW_DIR/user6.rules, in file order: sudo ufw status numbered lists none while UFW is off, and sudo grep -h '^### tuple ###' $UFW_DIR/user.rules $UFW_DIR/user6.rules | cat -n numbers them (the lines of one app rule count as one)"
[[ $(ufw status numbered) == 'Status: inactive' ]] && grep -qF "refuses it: deny from 192.168.1.0/24 to any port 822 ($where)" "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *"delete or change that rule ($where), or put the SSH rule above it"* && ${MANUAL_TODO[*]} != *'check it there'* ]] ||
    fail "step_firewall with UFW off: the warning or the to-do sends the operator to ufw status numbered: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
# that grep (without sudo here) gives the deny number 1, the SSH rule the run added number 2
[[ $(grep -h '^### tuple ###' "$UFW_DIR/user.rules" "$UFW_DIR/user6.rules" | cat -n | sed -n 's/^ *1\t//p') == '### tuple ### deny any 822 0.0.0.0/0 any 192.168.1.0/24 in' &&
    $(grep -h '^### tuple ###' "$UFW_DIR/user.rules" "$UFW_DIR/user6.rules" | cat -n | sed -n 's/^ *2\t### tuple ### //p') == "allow tcp 822 0.0.0.0/0 any 192.168.1.50 in comment=$(hex 'server-prep: ssh admin')" ]] ||
    fail "step_firewall with UFW off: the grep of the to-do does not number the rules as ufw does:"$'\n'"$(grep -h '^### tuple ###' "$UFW_DIR/user.rules" "$UFW_DIR/user6.rules" | cat -n)"
apply_todo 'the to-do with UFW off'
fw 'with UFW off, once the SSH rule is above the deny' 0
[[ $FAKE_UP -eq 1 && $STEP_NOTES == *'UFW enabled'* && $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822' ]] ||
    fail "step_firewall with UFW off, once the SSH rule is above the deny: UFW up $FAKE_UP, notes '$STEP_NOTES', rules:"$'\n'"$(rules46)"
FAKE4=('deny from 192.168.1.0/24 to any port 822' "$LIMIT"); FAKE6=("$LIMIT"); fake_files; FAKE_UP=0
fw 'with UFW off, a deny that would refuse the admin and an old SSH rule after it' 1
[[ $FAKE_UP -eq 0 ]] && rules46 | grep -qxF "4 $LIMIT" ||
    fail "step_firewall with UFW off and an old SSH rule after the deny: UFW up $FAKE_UP, rules:"$'\n'"$(rules46)"
# The rule files are read again after ufw_prune_rules, for the numbers. When that read fails, the result of
# the first read stays: UFW stays off.
FAKE4=('deny from 192.168.1.0/24 to any port 822'); FAKE6=(); fake_files; FAKE_UP=0
real_prune="$(declare -f ufw_prune_rules)"; real_defaults="$UFW_DEFAULTS"
eval "real_${real_prune}"
ufw_prune_rules() { local rc=0; real_ufw_prune_rules || rc=$?; UFW_DEFAULTS="$tmp/no-ufw/default-ufw"; return "$rc"; }
fw 'with UFW off, a deny that would refuse the admin and rule files that cannot be read again' 1
UFW_DEFAULTS="$real_defaults"; eval "$real_prune"; unset -f real_ufw_prune_rules
[[ $FAKE_UP -eq 0 && " ${CALLS[*]} " != *' enable '* && $STEP_NOTES == *'UFW not enabled'* ]] ||
    fail "step_firewall with UFW off and rule files that cannot be read again: turned UFW on, notes '$STEP_NOTES'"$'\n'"$(cat "$tmp/out")"
FAKE_UP=1
pass 'step_firewall: with UFW off, a deny that would refuse a wanted SSH rule keeps UFW off until the SSH rule is above it'

# A server whose LAN interface is a Linux bridge with a br- name (br-lan): a deny of the admin network on it
# refuses the admin as one on eth0 does. A re-run keeps the old SSH rule, a first run with UFW off leaves it off.
# Only the bridges Docker names (br- and 12 hex digits) never count.
saved_addrs=("${FAKE_ADDRS[@]}")
FAKE_ADDRS=('2: br-lan    inet 192.168.1.10/24 brd 192.168.1.255 scope global br-lan\       valid_lft forever preferred_lft forever'
    '3: br-1a2b3c4d5e6f    inet 192.168.200.1/24 brd 192.168.200.255 scope global br-1a2b3c4d5e6f\       valid_lft forever preferred_lft forever')
fake_v6 no; ADMIN_IPS=192.168.1.50
for f in br-lan br-+; do
    FAKE4=("$LIMIT" "deny in on $f from 192.168.1.0/24 to any port 822 proto tcp"); FAKE6=(); fake_files; FAKE_UP=1
    fw "with a deny of the admin network on $f after the old SSH rule" 1
    rules46 | grep -qxF "4 $LIMIT" && [[ $STEP_NOTES != *'deleted 1 UFW rule'* ]] ||
        fail "step_firewall with a deny of the admin network on $f: the old SSH rule is gone:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
    FAKE4=("deny in on $f from 192.168.1.0/24 to any port 822 proto tcp"); fake_files; FAKE_UP=0
    fw "with UFW off and a deny of the admin network on $f" 1
    [[ $FAKE_UP -eq 0 && " ${CALLS[*]} " != *' enable '* ]] || fail "step_firewall turned UFW on although a deny on $f would refuse the admin"
done
FAKE4=("$LIMIT" 'deny in on br-1a2b3c4d5e6f from 192.168.1.0/24 to any port 822 proto tcp'); FAKE6=(); fake_files; FAKE_UP=1
fw "with a deny on a Docker network's bridge after the old SSH rule" 0
! rules46 | grep -qxF "4 $LIMIT" || fail "step_firewall with a deny on a Docker network's bridge kept the old SSH rule:"$'\n'"$(rules46)"
FAKE_ADDRS=("${saved_addrs[@]}"); fake_v6 yes; FAKE_UP=1
pass 'step_firewall: a deny of the admin network on a LAN bridge (br-lan, or br-+ on a server with one) keeps the old SSH rule and UFW off; one on a Docker bridge does not'

# An old tailnet SSH rule (in on tailscale0, from any) lets in whatever comes in on tailscale0: the tailnet's
# devices, and also devices behind a Tailscale subnet router that keeps their own addresses (no SNAT), or a
# site-to-site link. The cleanup counts it as the tailnet's range alone (ufw_want_src): a deny of another
# network after it is no exception of its, so it never holds the cleanup back and fails every re-run, and
# answers without the tailnet delete it. But from then on that deny refuses what comes in on tailscale0
# from its network, which the answers let in with a rule after the deny: the run that deletes the tailnet
# rule warns once, with a to-do whose insert keeps them in above the deny; the plan and the dry run name
# it too (the dry run without a to-do: it deletes nothing). The next run says nothing.
fake_v6 yes; FAKE_UP=1; DRY_RUN=0
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0
LOSS="refuses new SSH logins that come in on tailscale0 from 203.0.113.0/24 (IPv4), which the answers let in: deny from 203.0.113.0/24 comes next"
FAKE4=("$TSR" 'deny from 203.0.113.0/24'); FAKE6=("$TSR"); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"allow in on tailscale0 to any port 822 proto tcp  # server-prep: ssh tailscale"* &&
    $out == *"deleting allow in on tailscale0 to any port 822 proto tcp ${LOSS}"* ]] ||
    fail "ufw_plan_cleanup with an old tailnet rule before a deny of another network: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run with an old tailnet rule before a deny of another network' 0
grep -qF "the real run deletes the UFW rule server-prep added for earlier answers 'allow in on tailscale0 to any port 822 proto tcp': it lets in new SSH logins that come in on tailscale0 from any address, and then a UFW rule without the server-prep tag refuses those from 203.0.113.0/24 (IPv4) first: deny from 203.0.113.0/24." "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} != *'in on tailscale0 from 203.0.113.0/24'* ]] ||
    fail "step_firewall: the dry run with an old tailnet rule before a deny of another network: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with an old tailnet rule before a deny of another network' 0
[[ $(rules46) == $'4 deny from 203.0.113.0/24\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall with an old tailnet rule before a deny of another network: the rules are:"$'\n'"$(rules46)"$'\n'"notes: $STEP_NOTES"
grep -qF "deleted the UFW rule server-prep added for earlier answers 'allow in on tailscale0 to any port 822 proto tcp': it let in new SSH logins that come in on tailscale0 from any address, and a UFW rule without the server-prep tag now refuses those from 203.0.113.0/24 (IPv4) first: deny from 203.0.113.0/24 (number 1 in sudo ufw status numbered)" "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *"keep them in with a rule of your own above it: sudo ufw insert 1 allow in on tailscale0 from 203.0.113.0/24 to any port 822 proto tcp"* &&
    ${MANUAL_TODO[*]} != *'Each sudo ufw insert'* ]] ||
    fail "step_firewall with an old tailnet rule before a deny of another network: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
fake_cmd 'the to-do that keeps 203.0.113.0/24 in on tailscale0' 'sudo ufw insert 1 allow in on tailscale0 from 203.0.113.0/24 to any port 822 proto tcp'
[[ $(rules46) == $'4 allow in on tailscale0 from 203.0.113.0/24 to any port 822 proto tcp\n4 deny from 203.0.113.0/24\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "the to-do that keeps 203.0.113.0/24 in on tailscale0: the rules are:"$'\n'"$(rules46)"
fw 'once the tailnet rule is gone' 0
! grep -qF 'from 203.0.113.0/24 (IPv4)' "$tmp/out" && [[ ${MANUAL_TODO[*]} != *'in on tailscale0 from'* ]] ||
    fail "step_firewall once the tailnet rule is gone: warns again: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
# a part of the admin network: the same, the insert keeps that part in
ADMIN_IPS=10.1.4.0/22
LAN="allow from 10.1.4.0/22 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$TSR" 'deny from 10.1.5.0/24 to any port 822'); FAKE6=("$TSR"); fake_files
fw 'with an old tailnet rule before a deny of a part of the admin network' 0
[[ $(rules46) == $'4 deny from 10.1.5.0/24 to any port 822\n'"4 $LAN" &&
    ${MANUAL_TODO[*]} == *'sudo ufw insert 1 allow in on tailscale0 from 10.1.5.0/24 to any port 822 proto tcp'* ]] ||
    fail "step_firewall with an old tailnet rule before a deny of a part of the admin network: the rules are:"$'\n'"$(rules46)"$'\n'"todo: ${MANUAL_TODO[*]}"
# IPv6: the insert's number counts the IPv4 rules first, as ufw does, after the deletes of both halves
ADMIN_IPS=''
FAKE4=("$TSR"); FAKE6=("$TSR" 'deny from 2001:db8::/32 to any port 822'); fake_files
fw 'with an old tailnet rule before a deny of an IPv6 network' 0
[[ ${MANUAL_TODO[*]} == *'sudo ufw insert 2 allow in on tailscale0 from 2001:db8::/32 to any port 822 proto tcp'* ]] ||
    fail "step_firewall with an old tailnet rule before a deny of an IPv6 network: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
fake_cmd 'the to-do that keeps 2001:db8::/32 in on tailscale0' 'sudo ufw insert 2 allow in on tailscale0 from 2001:db8::/32 to any port 822 proto tcp'
[[ $(rules46) == "4 $LIMIT"$'\n6 allow in on tailscale0 from 2001:db8::/32 to any port 822 proto tcp\n6 deny from 2001:db8::/32 to any port 822\n'"6 $LIMIT" ]] ||
    fail "the to-do that keeps 2001:db8::/32 in on tailscale0: the rules are:"$'\n'"$(rules46)"
# no warning: a deny on another interface (it never meets tailscale0), answers that do not let that network
# in (the plan's "new SSH logins then come only from the sources answered above" says so), an allow of the
# operator's that lets it in before the deny
for c in "deny in on eth0 from 192.168.1.0/24 to any port 822|" "deny from 192.168.1.0/24 to any port 822|203.0.113.10" \
    "allow from 192.168.1.0/24 to any port 822 proto tcp;deny from 192.168.1.0/24 to any port 822|"; do
    IFS='|' read -r r ADMIN_IPS <<<"$c"
    IFS=';' read -ra FAKE4 <<<"$r"; FAKE4=("$TSR" "${FAKE4[@]}"); FAKE6=("$TSR"); fake_files
    fw "with an old tailnet rule before: $r (ADMIN_IPS '$ADMIN_IPS')" 0
    ! grep -qF 'come in on tailscale0 from' "$tmp/out" && ! grep -qF ' in on tailscale0 to any port 822 proto tcp  # ' <<<"$(rules46)" &&
        [[ ${MANUAL_TODO[*]} != *'in on tailscale0 from'* ]] ||
        fail "step_firewall with an old tailnet rule before: $r: rules"$'\n'"$(rules46)"$'\n'"todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
done
# a deny of a part of the tailnet's own range after it is its exception, as before: the cleanup waits,
# and no warning of this kind
ADMIN_IPS=''
FAKE4=("$TSR"); FAKE6=("$TSR" 'deny from fd7a:115c:a1e0:ab12::/64 to any port 822'); fake_files
fw 'with an old tailnet rule before a deny of a part of the tailnet' 1
rules46 | grep -qxF "6 $TSR" && ! grep -qF 'come in on tailscale0 from' "$tmp/out" ||
    fail "step_firewall with an old tailnet rule before a deny of a part of the tailnet: rules"$'\n'"$(rules46)"$'\n'"$(cat "$tmp/out")"
pass 'step_firewall: an old tailnet SSH rule is no exception of a deny of another network: the run that deletes it warns once that what comes in on tailscale0 from that network is refused, with the insert that keeps it in'

# A deny on "tailscale+" refuses the tailnet rule as one on tailscale0 does: the old SSH rule stays
ADMIN_IPS=''; PANEL_ACCESS=tailscale
FAKE4=("$LIMIT" 'deny in on tailscale+ to any port 822 proto tcp'); FAKE6=("$LIMIT" 'deny in on tailscale+ to any port 822 proto tcp'); fake_files
fw 'with an old limit rule before a deny on tailscale+' 1
grep -qF "the answers ask for 'allow in on tailscale0 to any port 822 proto tcp', but a UFW rule without the server-prep tag comes first for IPv4 and refuses it: deny in on tailscale+ to any port 822 proto tcp (number 2 in sudo ufw status numbered)" "$tmp/out" &&
    rules46 | grep -qxF "4 $LIMIT" && rules46 | grep -qxF "6 $LIMIT" ||
    fail "step_firewall with an old limit rule before a deny on tailscale+:"$'\n'"$(rules46)"$'\n'"$(cat "$tmp/out")"
apply_todo 'the to-do of a deny on tailscale+'
fw 'once the tailnet rule is above the deny on tailscale+' 0
[[ $(rules46) == "4 $TSR"$'\n4 deny in on tailscale+ to any port 822 proto tcp\n'"6 $TSR"$'\n6 deny in on tailscale+ to any port 822 proto tcp' ]] ||
    fail "step_firewall once the tailnet rule is above the deny on tailscale+: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: a deny on tailscale+ refuses the tailnet rule and holds the cleanup back'

# Two rules of earlier answers before a deny of a part of the admin network: both stay (the cleanup would
# delete both, so neither keeps that part in for the other)
ADMIN_IPS=192.168.1.0/24; PANEL_ACCESS=''
FAKE4=("$LIMIT" "allow from 192.168.0.0/16 to any port 822 proto tcp comment 'server-prep: ssh admin'" 'deny from 192.168.1.0/25 to any port 822')
FAKE6=("$LIMIT"); fake_files
fw 'with two rules of earlier answers before a deny of a part of the admin network' 1
rules46 | grep -qxF "4 $LIMIT" && rules46 | grep -qF '192.168.0.0/16' ||
    fail "step_firewall with two rules of earlier answers before a deny of a part of the admin network:"$'\n'"$(rules46)"
pass 'step_firewall: two rules of earlier answers before a deny of a part of the admin network both stay'

# An old EXTRA_PORTS rule for the SSH port (and its route copy) before a deny of a part of the new admin
# network: it lets that part in before the deny, as an old SSH rule would, so it stays (with the other
# rules of earlier answers on the SSH ports) until a rule of the operator's lets that part in above it.
# Its route copy goes (issue #249): a route rule filters forwarded traffic, not SSH to the host. The
# warning names the deny's number after that delete, which moves it up.
fake_v6 no
ADMIN_IPS=192.168.1.0/24; EXTRA_PORTS=''
OLD7="allow from 198.51.100.7 to any port 822 proto tcp comment 'server-prep: ssh admin'"
EX822="allow 822/tcp comment 'server-prep: extra'"
FAKE4=("$OLD7" "$EX822" "route allow 822/tcp comment 'server-prep: docker extra'" 'deny from 192.168.1.0/25 to any port 822'); FAKE6=(); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'Firewall cleanup .. deletes the UFW rules server-prep added for earlier answers:'*'route allow 822/tcp  # server-prep: docker extra'* &&
    $out == *'Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822: deleting allow 822/tcp would refuse new SSH logins from 192.168.1.0/25 (IPv4), which the answers let in: deny from 192.168.1.0/25 to any port 822 comes next'* &&
    $out != *'port 822 proto tcp  #'* && $out != *'                        allow 822/tcp  #'* ]] ||
    fail "ufw_plan_cleanup with an old extra rule for the SSH port before a deny of a part of the admin network: the plan is:"$'\n'"$out"
fw 'with an old extra rule for the SSH port before a deny of a part of the admin network' 1
rules46 | grep -qxF "4 $EX822" && rules46 | grep -qxF "4 $OLD7" && ! rules46 | grep -qF 'route allow 822/tcp' ||
    fail "step_firewall with an old extra rule for the SSH port before a deny: deleted a rule of earlier answers on the SSH port, or kept its route copy:"$'\n'"$(rules46)"
[[ $STEP_NOTES == *"deleted 1 UFW rule(s) of earlier answers: route allow 822/tcp (server-prep: docker extra)"* &&
    $STEP_NOTES == *"UFW rules of earlier answers kept: deleting allow 822/tcp would refuse new SSH logins from 192.168.1.0/25 (IPv4), which the answers let in: deny from 192.168.1.0/25 to any port 822 comes next; kept on the SSH port(s) 822: ${OLD7%% comment *} (server-prep: ssh admin); allow 822/tcp (server-prep: extra)"* ]] ||
    fail "step_firewall with an old extra rule for the SSH port before a deny: notes '$STEP_NOTES'"
grep -qF "the UFW rule server-prep added for earlier answers 'allow 822/tcp' lets 192.168.1.0/25 in on port 822 before a UFW rule without the server-prep tag, which refuses them for IPv4: deny from 192.168.1.0/25 to any port 822 (number 3 in sudo ufw status numbered)" "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *"keep them in with a rule of your own above it: sudo ufw insert 2 allow from 192.168.1.0/25 to any port 822 proto tcp; refuse them: sudo ufw delete allow 822/tcp comment 'server-prep: extra'"* ]] ||
    fail "step_firewall with an old extra rule for the SSH port before a deny: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
apply_keep 'the to-do of an old extra rule for the SSH port before a deny'
fw 'once the operator lets that part in above the old extra rule' 0
[[ $(rules46) == $'4 allow from 192.168.1.0/25 to any port 822 proto tcp\n4 deny from 192.168.1.0/25 to any port 822\n'"4 $NET24" ]] ||
    fail "step_firewall once the operator lets that part in above the old extra rule: the rules are:"$'\n'"$(rules46)"
fake_v6 yes
pass 'step_firewall: an old extra rule for the SSH port before a deny of a part of the admin network stays, like an old SSH rule; its route copy goes, and the warning names the number after that delete'

# An allow of the operator's from some source ports only, between an old admin rule and a deny of its
# network, does not let the admin in on every connection: the old rule stays (the fake ufw writes that
# source port in the rule file, as ufw does)
ADMIN_IPS=''
FAKE4=("$ADMIN_RULE" 'allow from 192.168.1.50 port 40000:41000 to any port 822 proto tcp' 'deny from 192.168.1.0/24 to any port 822'); FAKE6=(); fake_files
grep -qxF '### tuple ### allow tcp 822 0.0.0.0/0 40000:41000 192.168.1.50 in' "$UFW_DIR/user.rules" ||
    fail "the fake ufw does not write the source port of a rule:"$'\n'"$(cat "$UFW_DIR/user.rules")"
fw 'with an allow from some source ports between the old admin rule and a deny of its network' 1
rules46 | grep -qxF "4 $ADMIN_RULE" && [[ ${MANUAL_TODO[*]} == *"sudo ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'"* ]] ||
    fail "step_firewall with an allow from some source ports before the deny: rules"$'\n'"$(rules46)"$'\n'"todo '${MANUAL_TODO[*]}'"
pass 'step_firewall: an allow from some source ports only does not let the admin past a deny for the old SSH rule'

# An old limit rule before a deny of a part of the admin network in each IP version: one to-do per deny,
# whose insert keeps that part in above the old rule. ufw numbers the IPv6 rules after the IPv4 ones, and
# an insert moves the rules from its number on down by one, so the to-dos go from the highest number down:
# run in the order given, each number still names the old rule (an IPv4 insert first would put the IPv6
# one out of IPv6's range: "Invalid position"). (ufw_addr writes an IPv6 answer with python3.)
if [[ $have_py -eq 1 ]]; then
    ADMIN_IPS='192.168.1.0/24 2001:db8::/48'
    NET48="allow from 2001:db8::/48 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    FAKE4=("$LIMIT" 'deny from 192.168.1.0/25 to any port 822'); FAKE6=("$LIMIT" 'deny from 2001:db8::/56 to any port 822'); fake_files
    fw 'with an old limit rule before a deny of a part of the admin network, IPv4 and IPv6' 1
    rules46 | grep -qxF "4 $LIMIT" && rules46 | grep -qxF "6 $LIMIT" &&
        [[ ${MANUAL_TODO[*]} == *'sudo ufw insert 4 allow from 2001:db8::/56 to any port 822 proto tcp'*'sudo ufw insert 1 allow from 192.168.1.0/25 to any port 822 proto tcp'* &&
            ${MANUAL_TODO[*]} == *'Each sudo ufw insert moves the rules from its number on down by one'* ]] ||
        fail "step_firewall with an old limit rule before a deny in each IP version: rules"$'\n'"$(rules46)"$'\n'"todo '${MANUAL_TODO[*]}'"
    apply_keep 'the to-dos of an old limit rule before a deny in each IP version'
    fw 'once the operator lets both parts in above the old limit rule' 0
    [[ $(rules46) == $'4 allow from 192.168.1.0/25 to any port 822 proto tcp\n4 deny from 192.168.1.0/25 to any port 822\n'"4 $NET24"$'\n6 allow from 2001:db8::/56 to any port 822 proto tcp\n6 deny from 2001:db8::/56 to any port 822\n'"6 $NET48" ]] ||
        fail "step_firewall once the operator lets both parts in: the rules are:"$'\n'"$(rules46)"
    pass 'step_firewall: the to-dos that keep a part of the admin network in, IPv4 and IPv6, insert at numbers that hold in the order given'
else
    pass 'step_firewall: the to-dos that keep a part of the admin network in, IPv4 and IPv6: not checked (no python3)'
fi

# A block list of the operator's before the SSH rules (hundreds of "deny from ADDR" rules, IPv4 and IPv6):
# the step compares their addresses in Bash, with no python3 process, and gives the same result
ADMIN_IPS='192.168.1.50 198.51.100.7'
FAKE4=(); FAKE6=()
for i in $(seq 0 199); do FAKE4+=("deny from 10.$((i / 100)).$((i % 100)).7"); done
for i in $(seq 0 99); do FAKE6+=("deny from 2001:db8:$(printf '%x' "$i")::/48"); done
FAKE4+=("$LIMIT" 'deny from 192.168.1.0/25 to any port 822'); FAKE6+=("$LIMIT"); fake_files
rm -f "$tmp/py"
python3() { printf 'x' >> "$tmp/py"; command python3 "$@"; }
fw 'with a block list before the SSH rules' 1
unset -f python3
[[ ! -s $tmp/py ]] || fail "step_firewall with a block list started python3 $(wc -c < "$tmp/py") time(s)"
grep -qF "comes first for IPv4 and refuses it: deny from 192.168.1.0/25 to any port 822 (number 202 in sudo ufw status numbered)" "$tmp/out" &&
    rules46 | grep -qxF "4 $LIMIT" || fail "step_firewall with a block list:"$'\n'"$(cat "$tmp/out")"
pass 'step_firewall: a block list of the operator before the SSH rules starts no python3 process'

# The same block list after an old SSH rule that lets it in first: every deny is an exception of that rule,
# so the old rule stays, but the run names the first few (UFW_LIST_MAX) in its warnings and to-dos, and the
# rest in one warning and one to-do that count them (each one in the log), whose deletes refuse them all.
# After an old tailnet rule, a deny of one address bans that device: no warning of what comes in on
# tailscale0; denies of networks get the first few warnings and to-dos, and one of each for the rest.
fake_v6 no; ADMIN_IPS=''; PANEL_ACCESS=''
blk=(); for i in $(seq 1 200); do blk+=("deny from 198.51.100.$i"); done
blknets=(); for i in $(seq 1 40); do blknets+=("deny from 192.168.$i.0/24"); done
OLD16="allow from 198.51.100.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$OLD16" "${blk[@]}"); FAKE6=(); fake_files
: > "$LOG_FILE"
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *'deleting allow from 198.51.100.0/24 to any port 822 proto tcp would refuse new SSH logins from 198.51.100.1 (IPv4)'*'; and 195 more like these' ]] ||
    fail "ufw_plan_cleanup with an old admin rule before a block list: the plan is:"$'\n'"$out"
fw 'with an old admin rule before a block list' 1
[[ $(grep -c 'lets 198.51.100.[0-9]* in on port 822 before' "$tmp/out") -eq 5 && ${#MANUAL_TODO[@]} -eq 7 &&
    $(grep -c "^UFW: '" "$LOG_FILE") -eq 195 && $STEP_NOTES == *'; and 195 more like these'* ]] &&
    grep -qF '!! and 195 more like these: rules of yours that refuse sources the UFW rules server-prep added for earlier answers let in first' "$tmp/out" &&
    [[ ${MANUAL_TODO[5]} == "UFW: 195 more rule(s) of yours refuse SSH sources that rules server-prep added for earlier answers let in before them"*"Or refuse them all: sudo ufw delete allow from 198.51.100.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'" &&
    ${MANUAL_TODO[0]} == *'deny from 198.51.100.200. '* ]] && rules46 | grep -qxF "4 $OLD16" ||
    fail "step_firewall with an old admin rule before a block list: $(grep -c '!!' "$tmp/out") warning(s), ${#MANUAL_TODO[@]} to-do(s), notes '$STEP_NOTES': $(printf '%s | ' "${MANUAL_TODO[@]}")"
fake_cmd 'the to-do that refuses them all' "sudo ufw delete allow from 198.51.100.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'"
fw 'once the old admin rule before a block list is deleted by hand' 0
FAKE4=("$TSR" "${blk[@]}" "${blknets[@]}"); FAKE6=(); fake_files
: > "$LOG_FILE"
fw 'with an old tailnet rule before a block list of addresses and networks' 0
[[ $(grep -c 'come in on tailscale0 from any address' "$tmp/out") -eq 5 && $(grep -c 'come in on tailscale0 from any address, and .* refuses those from 198.51' "$tmp/out") -eq 0 &&
    $(grep -c "^UFW: '" "$LOG_FILE") -eq 35 && ${#MANUAL_TODO[@]} -eq 7 &&
    ${MANUAL_TODO[5]} == "UFW: 35 more rule(s) of yours now refuse new SSH logins that come in on tailscale0 from networks the answers let in"* ]] &&
    grep -qF '!! and 35 more rule(s) of yours now refuse new SSH logins that come in on tailscale0' "$tmp/out" ||
    fail "step_firewall with an old tailnet rule before a block list: $(grep -c '!!' "$tmp/out") warning(s), ${#MANUAL_TODO[@]} to-do(s): $(printf '%s | ' "${MANUAL_TODO[@]}")"$'\n'"$(cat "$tmp/out")"
fake_v6 yes
pass 'step_firewall: a block list after an old SSH rule gives a few warnings and to-dos and counts the rest (each in the log); after an old tailnet rule, a deny of one address is no loss'

# ufw skips an insert whose key it has. SSH open to everyone, then the operator's deny of 192.168.1.0/24,
# then ADMIN_IPS=192.168.1.0/24 (its rule comes after the deny, which refuses it: the old limit rule stays),
# then ADMIN_IPS=192.168.0.0/16: the insert that keeps 192.168.1.0/24 in above the deny has the key of the
# rule of the run before, after the deny. The to-do deletes that one first, so its insert works, and the
# next run is OK.
fake_v6 no; ADMIN_IPS=''; FAKE4=(); FAKE6=(); fake_files
fw 'with SSH open to everyone' 0
fake_cmd "the operator's deny of a network" 'sudo ufw deny from 192.168.1.0/24 to any port 822'
ADMIN_IPS=192.168.1.0/24
fw 'with the admin network after the deny of it' 1
ADMIN_IPS=192.168.0.0/16
fw 'with a wider admin network, and the rule of the run before after the deny' 1
[[ ${MANUAL_TODO[*]} == *"keep them in with a rule of your own above it: sudo ufw delete allow from 192.168.1.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin', then sudo ufw insert 1 allow from 192.168.1.0/24 to any port 822 proto tcp; refuse them: "* ]] ||
    fail "step_firewall with a wider admin network: todo '${MANUAL_TODO[*]}'"
apply_keep 'the to-do whose insert has the key of a rule of the run before'
fw 'once the to-do kept 192.168.1.0/24 in above the deny' 0
[[ $(rules46) == $'4 allow from 192.168.1.0/24 to any port 822 proto tcp\n4 deny from 192.168.1.0/24 to any port 822\n'"4 allow from 192.168.0.0/16 to any port 822 proto tcp comment 'server-prep: ssh admin'" ]] ||
    fail "step_firewall once the to-do kept 192.168.1.0/24 in above the deny: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: the to-do that keeps a part in deletes a rule with the key of its insert first, so ufw does not skip it'

# One run with both kinds of to-do: a deny that refuses a new SSH rule (ufw_warn_shadowed, insert 1), and a
# deny that makes an old SSH rule its exception (ufw_warn_exceptions, insert 3, after the operator's ban of
# 192.168.2.200). They come in one order, from the highest number down: run as given, the ban still comes
# before the rule that keeps 192.168.2.128/25 in. (Insert 1 first would have put that rule above the ban.)
fake_v6 no; ADMIN_IPS='192.168.1.50 192.168.2.0/23'
FAKE4=('deny from 192.168.1.0/24 to any port 822' 'deny from 192.168.2.200 to any port 822'
    "allow from 192.168.2.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'" 'deny from 192.168.2.128/25 to any port 822'); FAKE6=(); fake_files
fw 'with a deny that refuses a new SSH rule and one that makes an old SSH rule its exception' 1
seen_kinds=""
for t in "${MANUAL_TODO[@]}"; do
    if [[ $t == *'keep them in with'* ]]; then
        [[ $t == *'Each sudo ufw insert moves the rules from its number on down by one'* ]] || fail "the to-do of the exception does not say in which order to run the inserts: $t"
        re="keep them in with [^:]*: (sudo ufw insert [0-9]+ [^;]+); refuse them: "
        [[ $t =~ $re ]] || fail "the to-do of the exception: $t"
        fake_cmd 'the to-dos of one run with both kinds, in the order given' "${BASH_REMATCH[1]}"; seen_kinds+="exception "
    elif [[ $t == *'or put the SSH rule above it: '* ]]; then
        [[ $t == *'Each sudo ufw insert moves the rules from its number on down by one'* ]] || fail "the to-do of the deny that comes first does not say in which order to run the inserts: $t"
        re='or put the SSH rule above it: sudo ufw delete (.+), then (sudo ufw insert [0-9]+ .+)$'
        [[ $t =~ $re ]] || fail "the to-do of the deny that comes first: $t"
        ins="${BASH_REMATCH[2]}"
        fake_cmd 'the to-dos of one run with both kinds, in the order given' "sudo ufw delete ${BASH_REMATCH[1]}"
        fake_cmd 'the to-dos of one run with both kinds, in the order given' "$ins"; seen_kinds+="shadowed "
    fi
done
[[ $seen_kinds == 'exception shadowed ' ]] || fail "the to-dos of one run with both kinds: order '$seen_kinds': $(printf '%s | ' "${MANUAL_TODO[@]}")"
[[ $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n4 deny from 192.168.2.200 to any port 822\n4 allow from 192.168.2.128/25 to any port 822 proto tcp\n'"4 allow from 192.168.2.0/24 to any port 822 proto tcp comment 'server-prep: ssh admin'"$'\n4 deny from 192.168.2.128/25 to any port 822\n'"4 allow from 192.168.2.0/23 to any port 822 proto tcp comment 'server-prep: ssh admin'" ]] ||
    fail "the to-dos of one run with both kinds, in the order given: the rules are:"$'\n'"$(rules46)"
fw 'once the to-dos of both kinds are run' 0
pass 'step_firewall: the to-dos of a deny that comes first and of an exception go from the highest number down together, so the inserts run in the order given keep the ban in place'

# ufw_flush_insert_todos: each insert number as the operator sees it in the order given. A to-do with inserts
# at 9 and 3, then one at 5: the one at 5 lands one lower once the insert at 3 has run
UFW_IT_TEXT=(); UFW_IT_MAX=(); MANUAL_TODO=()
ufw_queue_insert_todo "B: $(ufw_mark_inserts 'sudo ufw insert 5 allow from 192.168.1.0/26 to any port 822 proto tcp')${UFW_ORDER}"
ufw_queue_insert_todo "A: $(ufw_mark_inserts 'sudo ufw insert 9 allow from 192.168.2.0/26 to any port 822 proto tcp; sudo ufw delete deny 822, then sudo ufw insert 3 allow from 192.168.3.0/26 to any port 822 proto tcp')${UFW_ORDER}"
ufw_queue_insert_todo 'C: no insert'"${UFW_ORDER}"
ufw_flush_insert_todos
note=". Each sudo ufw insert moves the rules from its number on down by one: the to-dos give them from the highest number down, so run them in that order"
[[ ${#MANUAL_TODO[@]} -eq 3 && ${MANUAL_TODO[0]} == "A: sudo ufw insert 9 allow from 192.168.2.0/26 to any port 822 proto tcp; sudo ufw delete deny 822, then sudo ufw insert 3 allow from 192.168.3.0/26 to any port 822 proto tcp$note" &&
    ${MANUAL_TODO[1]} == "B: sudo ufw insert 6 allow from 192.168.1.0/26 to any port 822 proto tcp$note" && ${MANUAL_TODO[2]} == 'C: no insert' && ${#UFW_IT_TEXT[@]} -eq 0 ]] ||
    fail "ufw_flush_insert_todos: $(printf '%s | ' "${MANUAL_TODO[@]}")"
pass 'ufw_flush_insert_todos gives the queued to-dos from the highest number down, each number as the operator sees it then'

# The operator's own SSH rule moved above their deny keeps its comment, quoted for the shell even with a '
fake_v6 no; ADMIN_IPS=192.168.1.50
FAKE4=('deny from 192.168.1.0/24 to any port 822' "limit from 192.168.1.50 to any port 822 proto tcp comment 'bob's laptop'"); FAKE6=(); fake_files
fw "with the operator's own SSH rule with a ' in its comment after their deny" 0
re="or put the SSH rule above it: sudo ufw delete (.+), then sudo ufw insert ([0-9]+ .+)$"
for t in "${MANUAL_TODO[@]}"; do [[ $t =~ $re ]] && break; done
[[ ${BASH_REMATCH[2]:-} == "1 limit from 192.168.1.50 to any port 822 proto tcp comment 'bob'\\''s laptop'" ]] ||
    fail "the to-do that moves the operator's rule with a ' in its comment: $(printf '%s | ' "${MANUAL_TODO[@]}")"
del="${BASH_REMATCH[1]}"; words=(); eval "words=(${BASH_REMATCH[2]})"
[[ ${words[*]: -2:1} == comment && ${words[*]: -1} == "bob's laptop" ]] || fail "the shell reads that comment as: ${words[*]}"
read -ra w <<<"$del"; ufw delete "${w[@]}" > /dev/null; ufw insert "${words[@]}" > /dev/null
[[ $(rules46) == "4 limit from 192.168.1.50 to any port 822 proto tcp comment 'bob's laptop'"$'\n4 deny from 192.168.1.0/24 to any port 822' ]] ||
    fail "the to-do that moves the operator's rule with a ' in its comment: the rules are:"$'\n'"$(rules46)"
fake_v6 yes; ADMIN_IPS=192.168.1.50
pass "step_firewall: the to-do that moves the operator's own SSH rule above their deny quotes its comment for the shell"

# A deny or reject rule the step does not manage with the key of a wanted SSH rule holds it with another
# action (ufw_keep_held). With UFW off, it refuses no one yet, and turning UFW on would refuse those new SSH
# logins as a deny that comes first would (ufw_shadowed): UFW stays off, with the same warning, note and
# to-do, and the step fails; the dry run does not turn it on either. "deny 822" (every protocol) has
# another key than "limit 822/tcp": ufw_shadowed's, which keeps UFW off as well. Once the to-do's command
# replaced the deny, a run turns UFW on.
stays_off() {   # stays_off LABEL: step_firewall left UFW off, with the warning, note and to-do of a rule that would refuse SSH
    [[ $FAKE_UP -eq 0 && " ${CALLS[*]} " != *' enable '* ]] || fail "step_firewall $1: turned UFW on: $(printf '%s; ' "${CALLS[@]}")"
    grep -qF 'UFW stays off: turning it on now would refuse the new SSH logins named above, which UFW does not filter yet. Do not run sudo ufw enable before the commands of the to-do' "$tmp/out" &&
        [[ $STEP_NOTES == *'UFW not enabled: a UFW rule the firewall step does not manage would refuse SSH rules the answers ask for'* &&
        $STEP_NOTES != *'UFW enabled'* && ${MANUAL_TODO[*]} == *'UFW: the firewall step left UFW off'*'Do not run sudo ufw enable before: run the commands of that to-do first'* ]] ||
        fail "step_firewall $1: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
}
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0
fake_v6 yes
for r in 'deny 822/tcp' 'reject 822/tcp' 'deny log 822/tcp' 'deny 822'; do
    FAKE4=("$r"); FAKE6=("$r"); fake_files; FAKE_UP=0
    DRY_RUN=1
    fw "dry run with UFW off and the operator's $r where limit 822/tcp is wanted" 1
    ! grep -qF '[dry-run] ufw --force enable' "$tmp/out" ||
        fail "step_firewall: the dry run would turn UFW on although the operator's $r would refuse SSH:"$'\n'"$(cat "$tmp/out")"
    DRY_RUN=0
    fw "with UFW off and the operator's $r where limit 822/tcp is wanted" 1
    stays_off "with UFW off and the operator's $r where limit 822/tcp is wanted"
done
FAKE4=('deny 822/tcp'); FAKE6=('deny 822/tcp'); fake_files; FAKE_UP=0
fw "with UFW off and the operator's deny 822/tcp" 1
grep -qF "the answers ask for 'limit 822/tcp', but a UFW rule without the server-prep tag is in its place and stays: deny 822/tcp" "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *"sudo ufw limit 822/tcp comment 'server-prep: ssh'"* ]] ||
    fail "step_firewall with UFW off and the operator's deny 822/tcp: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
fake_cmd "the to-do command that replaces the operator's deny 822/tcp" "sudo ufw limit 822/tcp comment 'server-prep: ssh'"
fw "with UFW off, once the to-do's command replaced the operator's deny 822/tcp" 0
[[ $FAKE_UP -eq 1 && $STEP_NOTES == *'UFW enabled'* && $(rules46) == "4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall with UFW off, once the deny 822/tcp is replaced: UFW up $FAKE_UP, notes '$STEP_NOTES', rules:"$'\n'"$(rules46)"
# the admin address denied on its own key
ADMIN_IPS=192.168.1.50
FAKE4=('deny from 192.168.1.50 to any port 822 proto tcp'); FAKE6=(); fake_files; FAKE_UP=0
fw "with UFW off and the operator's deny of the admin address on 822/tcp" 1
stays_off "with UFW off and the operator's deny of the admin address on 822/tcp"
grep -qF "the answers ask for 'allow from 192.168.1.50 to any port 822 proto tcp', but a UFW rule without the server-prep tag is in its place and stays: deny from 192.168.1.50 to any port 822 proto tcp" "$tmp/out" ||
    fail "step_firewall with UFW off and the operator's deny of the admin address: no warning:"$'\n'"$(cat "$tmp/out")"
# per IP version: a deny for IPv6 alone. The step adds the wanted rule for IPv4, and UFW stays off: on,
# it would refuse every new IPv6 SSH login the answers let in.
ADMIN_IPS=''
FAKE4=(); FAKE6=('deny 822/tcp'); fake_files; FAKE_UP=0
fw "with UFW off and the operator's deny 822/tcp for IPv6 alone" 1
stays_off "with UFW off and the operator's deny 822/tcp for IPv6 alone"
[[ $(rules46) == "4 $LIMIT"$'\n6 deny 822/tcp' ]] ||
    fail "step_firewall with UFW off and the operator's deny 822/tcp for IPv6 alone: the rules are:"$'\n'"$(rules46)"
# rule files that do not show the operator's deny or reject (ufw_held_state says unseen): its IP versions
# are unknown, so it counts as refusing in each (by its action in ufw show added)
for r in 'deny 822/tcp' 'reject 822/tcp'; do
    FAKE4=("$r"); FAKE6=(); FAKE_HIDE=("4 $r"); fake_files; FAKE_UP=0
    fw "with UFW off and the operator's $r the rule files do not show" 1
    stays_off "with UFW off and the operator's $r the rule files do not show"
done
FAKE_HIDE=()
# an allow where the answers ask for limit lets SSH in: UFW goes on (the answer is not applied, a warning)
FAKE4=('allow 822/tcp'); FAKE6=('allow 822/tcp'); fake_files; FAKE_UP=0
fw "with UFW off and the operator's allow 822/tcp where limit 822/tcp is wanted" 0
[[ $FAKE_UP -eq 1 && $STEP_NOTES == *'UFW enabled'* && $STEP_NOTES == *'not applied: limit 822/tcp'* ]] ||
    fail "step_firewall with UFW off and the operator's allow 822/tcp: UFW up $FAKE_UP, notes '$STEP_NOTES'"
# during a move of the SSH port from 22 (the firewall step runs before the SSH step): the temporary rule
# of 22 is a wanted SSH rule, and sshd still listens on 22 alone. The operator's deny 22/tcp holds it, so
# UFW stays off; the rule of the new port is added. Once the move is done, 22 is not wanted any more.
CURRENT_SSH_PORTS='22 '; PENDING=1
FAKE4=('deny 22/tcp'); FAKE6=('deny 22/tcp'); fake_files; FAKE_UP=0
fw 'moving SSH from 22, with UFW off and the operator deny 22/tcp' 1
stays_off 'moving SSH from 22, with UFW off and the operator deny 22/tcp'
grep -qF "the answers ask for 'limit 22/tcp', but a UFW rule without the server-prep tag is in its place and stays: deny 22/tcp" "$tmp/out" &&
    rules46 | grep -qxF "4 $LIMIT" && rules46 | grep -qxF "6 $LIMIT" ||
    fail "step_firewall moving SSH from 22 with the operator deny 22/tcp: rules"$'\n'"$(rules46)"$'\n'"$(cat "$tmp/out")"
CURRENT_SSH_PORTS='822 '; PENDING=0
fw 'once the move from 22 is done, with UFW off and the operator deny 22/tcp' 0
[[ $FAKE_UP -eq 1 && $STEP_NOTES == *'UFW enabled'* ]] ||
    fail "step_firewall once the move from 22 is done: UFW up $FAKE_UP, notes '$STEP_NOTES'"
pass 'step_firewall: with UFW off, a deny or reject rule with the key of a wanted SSH rule keeps UFW off (each IP version, during a move too), as a deny that comes first does'

# With UFW off, the operator's rule with the key of a wanted SSH rule and another action that lets SSH in (a
# limit where the answers ask for allow, an allow where they ask for limit) after a deny of theirs that
# refuses those logins first: UFW stays off too, and the to-do moves their rule above the deny as it is.
# Then a run turns UFW on: with ufw_keep_held's command run too (the answer applied), or without it.
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; PENDING=0; DRY_RUN=0
fake_v6 yes
ADMIN_IPS=192.168.1.50
FAKE4=('deny from 192.168.1.0/24 to any port 822' 'limit from 192.168.1.50 to any port 822 proto tcp'); FAKE6=(); fake_files; FAKE_UP=0
fw "with UFW off, the operator's limit for the admin after their deny of its network" 1
stays_off "with UFW off, the operator's limit for the admin after their deny of its network"
grep -qF 'comes first for IPv4 and refuses it: deny from 192.168.1.0/24 to any port 822' "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *'or put the SSH rule above it: sudo ufw delete limit from 192.168.1.50 to any port 822 proto tcp, then sudo ufw insert 1 limit from 192.168.1.50 to any port 822 proto tcp'* ]] ||
    fail "step_firewall with UFW off and the operator's limit after their deny: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
apply_todo "the to-do that moves the operator's limit above their deny"
fake_cmd "ufw_keep_held's command" "sudo ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
fw "with UFW off, once the admin rule is above the deny of its network" 0
[[ $FAKE_UP -eq 1 && $STEP_NOTES == *'UFW enabled'* && $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822' ]] ||
    fail "step_firewall with UFW off, once the admin rule is above the deny: UFW up $FAKE_UP, notes '$STEP_NOTES', rules:"$'\n'"$(rules46)"
ADMIN_IPS=''
FAKE4=('deny 800:900/tcp' 'allow 822/tcp'); FAKE6=('deny 800:900/tcp' 'allow 822/tcp'); fake_files; FAKE_UP=0
fw "with UFW off, the operator's allow 822/tcp after their deny 800:900/tcp" 1
stays_off "with UFW off, the operator's allow 822/tcp after their deny 800:900/tcp"
grep -qF 'comes first for IPv4 and refuses it: deny 800:900/tcp' "$tmp/out" && grep -qF 'comes first for IPv6 and refuses it: deny 800:900/tcp' "$tmp/out" ||
    fail "step_firewall with UFW off and the operator's allow 822/tcp after their deny 800:900/tcp: no warning:"$'\n'"$(cat "$tmp/out")"
apply_todo "the to-dos that move the operator's allow 822/tcp above their deny 800:900/tcp"
fw "with UFW off, once the operator's allow 822/tcp is above their deny 800:900/tcp" 0
[[ $FAKE_UP -eq 1 && $STEP_NOTES == *'UFW enabled'* && $STEP_NOTES == *'not applied: limit 822/tcp'* &&
    $(rules46) == $'4 allow 822/tcp\n4 deny 800:900/tcp\n6 allow 822/tcp\n6 deny 800:900/tcp' ]] ||
    fail "step_firewall with UFW off, once the operator's allow 822/tcp is above their deny: UFW up $FAKE_UP, notes '$STEP_NOTES', rules:"$'\n'"$(rules46)"
pass "step_firewall: with UFW off, the operator's rule in the place of a wanted SSH rule that lets SSH in, after a deny that refuses it first, keeps UFW off"

# With UFW off, denies of parts that together hold the admin network keep UFW off as one deny of all of it
# does; the to-do puts the SSH rule above the first of them
ADMIN_IPS=192.168.1.0/24
FAKE4=('deny from 192.168.1.0/25 to any port 822' 'deny from 192.168.1.128/25 to any port 822'); FAKE6=(); fake_files; FAKE_UP=0
fw 'with UFW off and denies of the two halves of the admin network' 1
stays_off 'with UFW off and denies of the two halves of the admin network'
grep -qF 'comes first for IPv4 and refuses it: deny from 192.168.1.0/25 to any port 822' "$tmp/out" ||
    fail "step_firewall with UFW off and denies of the two halves of the admin network: no warning:"$'\n'"$(cat "$tmp/out")"
apply_todo 'the to-do of denies of the two halves of the admin network'
fw 'with UFW off, once the admin rule is above both halves' 0
[[ $FAKE_UP -eq 1 && $(rules46) == "4 $NET24"$'\n4 deny from 192.168.1.0/25 to any port 822\n4 deny from 192.168.1.128/25 to any port 822' ]] ||
    fail "step_firewall with UFW off, once the admin rule is above both halves: UFW up $FAKE_UP, rules:"$'\n'"$(rules46)"
pass 'step_firewall: with UFW off, denies of parts that together hold an SSH source keep UFW off'

# UFW off is for SSH alone: the operator's deny 8080/tcp where the answers open 8080/tcp refuses no SSH
# login, so the run turns UFW on (the answer is not applied: a warning and a to-do)
ADMIN_IPS=''; EXTRA_PORTS=8080/tcp
FAKE4=('deny 8080/tcp'); FAKE6=('deny 8080/tcp'); fake_files; FAKE_UP=0
fw "with UFW off and the operator's deny 8080/tcp where the answers open 8080/tcp" 0
[[ $FAKE_UP -eq 1 && $STEP_NOTES == *'UFW enabled'* && $STEP_NOTES == *'not applied: allow 8080/tcp'* &&
    $STEP_NOTES != *'UFW not enabled'* ]] ||
    fail "step_firewall with UFW off and the operator's deny 8080/tcp: UFW up $FAKE_UP, notes '$STEP_NOTES'"
EXTRA_PORTS=''; FAKE_UP=1
pass "step_firewall: with UFW off, a deny of the operator's in the place of a wanted rule that is not SSH's lets the run turn UFW on"

# A deny with "proto tcp" has the key of the rule that keeps its sources in: ufw would skip an insert of
# that rule ("Skipping inserting existing rule"), so the to-do gives that rule alone, which ufw puts in the
# deny's place. For an old limit rule before such a deny of a part of the admin network, and for an old
# tailnet rule before such a deny on tailscale0 of another network.
ADMIN_IPS=192.168.1.0/24
FAKE4=("$LIMIT" 'deny from 192.168.1.128/25 to any port 822 proto tcp'); FAKE6=("$LIMIT"); fake_files
fw 'with an old limit rule before a deny with proto tcp of a part of the admin network' 1
[[ ${MANUAL_TODO[*]} == *'keep them in with a rule of your own in its place (it refuses only them, and ufw replaces it with a rule of the same addresses, port and protocol): sudo ufw allow from 192.168.1.128/25 to any port 822 proto tcp; refuse them: '* &&
    ${MANUAL_TODO[*]} != *'sudo ufw insert'* ]] ||
    fail "step_firewall with an old limit rule before a deny with proto tcp: todo '${MANUAL_TODO[*]}'"
apply_keep 'the to-do of an old limit rule before a deny with proto tcp'
fw 'once the operator lets that part in, in the place of their deny with proto tcp' 0
[[ $(rules46) == $'4 allow from 192.168.1.128/25 to any port 822 proto tcp\n'"4 $NET24" ]] ||
    fail "step_firewall once the operator lets that part in, in the place of their deny: the rules are:"$'\n'"$(rules46)"
ADMIN_IPS=''
FAKE4=("$TSR" 'deny in on tailscale0 from 192.168.1.0/24 to any port 822 proto tcp'); FAKE6=("$TSR"); fake_files
fw 'with an old tailnet rule before a deny with proto tcp on tailscale0 of another network' 0
[[ ${MANUAL_TODO[*]} == *'keep them in with a rule of your own in its place (it refuses only them, and ufw replaces it with a rule of the same addresses, port and protocol): sudo ufw allow in on tailscale0 from 192.168.1.0/24 to any port 822 proto tcp'* &&
    ${MANUAL_TODO[*]} != *'sudo ufw insert'* ]] ||
    fail "step_firewall with an old tailnet rule before a deny with proto tcp on tailscale0: todo '${MANUAL_TODO[*]}'"
fake_cmd 'the to-do that keeps 192.168.1.0/24 in on tailscale0' 'sudo ufw allow in on tailscale0 from 192.168.1.0/24 to any port 822 proto tcp'
[[ $(rules46) == $'4 allow in on tailscale0 from 192.168.1.0/24 to any port 822 proto tcp\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "the to-do that keeps 192.168.1.0/24 in on tailscale0: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: for a deny with the key of the rule that keeps its sources in, the to-do gives that rule, which takes its place'

# The old tailnet rule before a deny of another network in each IP version: one to-do each, the IPv6 one
# (the higher number) first. Run in that order, each insert lands above its deny; the IPv4 one first would
# put the IPv6 number out of IPv6's range ("Invalid position").
FAKE4=("$TSR" 'deny from 203.0.113.0/24 to any port 822'); FAKE6=("$TSR" 'deny from 2001:db8::/32 to any port 822'); fake_files
fw 'with an old tailnet rule before a deny of another network, IPv4 and IPv6' 0
n=0; re='keep them in with a rule of your own above it: sudo ufw (insert [0-9]+ allow in on tailscale0 from [^ ]+ to any port 822 proto tcp)'
for t in "${MANUAL_TODO[@]}"; do
    [[ $t =~ $re ]] || continue
    fake_cmd 'the to-dos of an old tailnet rule, IPv4 and IPv6' "sudo ufw ${BASH_REMATCH[1]}"
    n=$((n + 1))
done
[[ $n -eq 2 && ${MANUAL_TODO[*]} == *'Each sudo ufw insert moves the rules from its number on down by one'* &&
    $(rules46) == $'4 allow in on tailscale0 from 203.0.113.0/24 to any port 822 proto tcp\n4 deny from 203.0.113.0/24 to any port 822\n'"4 $LIMIT"$'\n6 allow in on tailscale0 from 2001:db8::/32 to any port 822 proto tcp\n6 deny from 2001:db8::/32 to any port 822\n'"6 $LIMIT" ]] ||
    fail "the to-dos of an old tailnet rule, IPv4 and IPv6 ($n run): todo '${MANUAL_TODO[*]}', rules:"$'\n'"$(rules46)"
pass 'step_firewall: the to-dos of an old tailnet rule, IPv4 and IPv6, run in the order given, put each insert above its deny'

# A delete of the old tailnet rule that fails: no warning that a deny now refuses what came in with it
real_run="$(declare -f run)"
run() { [[ $* == *' delete '* ]] && return 1; "$@" >> "$LOG_FILE" 2>&1; }
FAKE4=("$TSR" 'deny from 203.0.113.0/24 to any port 822'); FAKE6=("$TSR"); fake_files
fw 'with an old tailnet rule before a deny of another network, and a delete that fails' 1
eval "$real_run"
! grep -qF 'deleted the UFW rule server-prep added for earlier answers' "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} != *'keep them in with'* && $STEP_NOTES != *'refused from now on'* && $STEP_NOTES == *'could not delete: allow in on tailscale0'* ]] ||
    fail "step_firewall with a delete of the old tailnet rule that fails: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
pass 'step_firewall: when the delete of an old tailnet rule fails, it says nothing of what that rule let in'

# A rule of the operator's that holds a wanted SSH rule back on purpose (no SSH over IPv6), and answers that
# leave the rules of earlier answers: no answer says "IPv4 only", so the to-do also gives the deletes of the
# rules of earlier answers it keeps, those on the SSH port. The others (an old extra port and its route
# copy) go in the same run (issue #249). Once the operator runs the deletes, the run is OK, and still warns
# of the deny.
apply_dels() {   # apply_dels LABEL: runs the deletes the to-do of kept rules of earlier answers gives
    local t one n=0 re='delete them yourself once you know the SSH rules that stay let you in \(sessions already open stay up\): (.+)$'
    local -a list=()
    for t in "${MANUAL_TODO[@]}"; do
        [[ $t =~ $re ]] || continue
        mapfile -t list <<<"${BASH_REMATCH[1]//; sudo ufw /$'\n'sudo ufw }"
        for one in "${list[@]}"; do fake_cmd "$1" "$one"; n=$((n + 1)); done
    done
    [[ $n -gt 0 ]] || fail "$1: no to-do gives the deletes: $(printf '%s | ' "${MANUAL_TODO[@]}")"
}
ADMIN_IPS=''
EX9000="allow 9000/tcp comment 'server-prep: extra'"; RX9000="route allow 9000/tcp comment 'server-prep: docker extra'"
FAKE4=("$OLD" "$EX9000" "$RX9000"); FAKE6=('deny from ::/0 to any port 822' "$EX9000" "$RX9000"); fake_files
fw 'with no SSH over IPv6 on purpose and rules of earlier answers' 1
[[ ${MANUAL_TODO[*]} == *"Or, when the rule that blocks it is there on purpose, delete them yourself once you know the SSH rules that stay let you in (sessions already open stay up): sudo ufw delete allow from 203.0.113.4 to any port 822 proto tcp comment 'server-prep: ssh admin' "* &&
    ${MANUAL_TODO[*]} != *'9000/tcp'* && $(rules46) != *'9000/tcp'* ]] ||
    fail "step_firewall with no SSH over IPv6 on purpose: todo '${MANUAL_TODO[*]}', rules:"$'\n'"$(rules46)"
apply_dels 'the deletes of the rules of earlier answers'
fw 'once the rules of earlier answers are deleted by hand' 0
[[ $(rules46) == "4 $LIMIT"$'\n6 deny from ::/0 to any port 822\n'"6 $LIMIT" && $STEP_NOTES == *'not applied for IPv6: limit 822/tcp'* ]] ||
    fail "step_firewall once the rules of earlier answers are deleted by hand: notes '$STEP_NOTES', rules:"$'\n'"$(rules46)"
pass 'step_firewall: the to-do of kept rules of earlier answers gives their deletes, for a rule that holds the answers back on purpose'

# UFW off, and a rule of the operator's that refuses SSH for one IP version on purpose (no SSH over IPv6),
# while the SSH rule the answers ask for lets SSH in for the other one: UFW stays off, but the to-do names
# that SSH rule and says the operator may turn UFW on themselves, so a rule there on purpose does not keep
# the firewall off for good. Once they do, the next run leaves UFW on and warns of their rule. Their rule
# for IPv6 alone is named in the words that add it ("from ::/0"), as ufw_keep_held names such a rule. The
# same for "deny 822/tcp" for IPv6 alone, in the place of the wanted limit rule. With no SSH rule of the
# answers left to log in through, the to-do does not offer it.
ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; EXPOSE_WEB=no; EXTRA_PORTS=''; CURRENT_SSH_PORTS='822 '; PENDING=0; DRY_RUN=0
fake_v6 yes
for c in "deny from ::/0 to any port 822|comes first for IPv6 and refuses it: deny from ::/0 to any port 822 (number 2 among the rules of" \
    "deny 822/tcp|is in its place and stays: deny from ::/0 to any port 822 proto tcp"; do
    IFS='|' read -r r said <<<"$c"
    FAKE4=(); FAKE6=("$r"); fake_files; FAKE_UP=0
    fw "with UFW off and the operator's $r for IPv6 alone, on purpose" 1
    stays_off "with UFW off and the operator's $r for IPv6 alone, on purpose"
    grep -qF "$said" "$tmp/out" && grep -qF 'Do not run sudo ufw enable before the commands of the to-do, unless that rule refuses those logins on purpose (see the to-do)' "$tmp/out" &&
        [[ ${MANUAL_TODO[*]} == *'Or, when that rule refuses those logins on purpose (no SSH over IPv6, say), and you log in through an SSH rule the answers ask for that it leaves alone, limit 822/tcp (IPv4), turn UFW on yourself: sudo ufw enable. The firewall step then leaves UFW on, and warns of that rule on each run'* ]] ||
        fail "step_firewall with UFW off and the operator's $r for IPv6 alone: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
    [[ $(rules46) == "4 $LIMIT"$'\n'"6 $r"* ]] || fail "step_firewall with UFW off and the operator's $r for IPv6 alone: the rules are:"$'\n'"$(rules46)"
    fake_cmd "sudo ufw enable, with the operator's $r for IPv6 alone" 'sudo ufw enable'
    fw "once the operator turned UFW on, with their $r for IPv6 alone" 0
    [[ $FAKE_UP -eq 1 && $STEP_NOTES == *'not applied'* && $STEP_NOTES != *'UFW not enabled'* ]] && ! grep -qF 'UFW stays off' "$tmp/out" &&
        grep -qF "${said%% (number*}" "$tmp/out" ||
        fail "step_firewall once the operator turned UFW on, with their $r for IPv6 alone: UFW up $FAKE_UP, notes '$STEP_NOTES'"$'\n'"$(cat "$tmp/out")"
done
# no SSH rule of the answers lets SSH in anywhere: no such offer
for c in 'deny 822/tcp|deny 822/tcp|' "deny from 192.168.1.0/24 to any port 822||192.168.1.50"; do
    IFS='|' read -r r4 r6 ADMIN_IPS <<<"$c"
    FAKE4=("$r4"); FAKE6=(); [[ -z $r6 ]] || FAKE6=("$r6"); fake_files; FAKE_UP=0
    fw "with UFW off and the operator's $r4, which leaves no SSH rule of the answers" 1
    stays_off "with UFW off and the operator's $r4, which leaves no SSH rule of the answers"
    [[ ${MANUAL_TODO[*]} != *'turn UFW on yourself'* ]] && ! grep -qF 'unless that rule refuses those logins on purpose' "$tmp/out" ||
        fail "step_firewall with UFW off and the operator's $r4: offers to turn UFW on: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
done
ADMIN_IPS=''; FAKE_UP=1
pass "step_firewall: with UFW off, a rule of the operator's that refuses SSH for one IP version on purpose gets a to-do that names the SSH rule left and lets them turn UFW on, after which the run leaves UFW on"

# An old SSH port that the answers open too (443 with EXPOSE_WEB, an EXTRA_PORTS entry), without SSH sources:
# the https or extra rule takes the place of its temporary rule (ufw_want), so it is that port's SSH opening
# until the move is done, as the temporary rule is (ufw_ssh_opening). EXPOSE_WEB or EXTRA_PORTS no longer
# decides what a deny of the operator's on that port does: in the place of that rule (deny 443/tcp), it keeps
# UFW off; after an old admin rule on that port that lets in an address of the network it refuses, it keeps
# that rule. As with EXPOSE_WEB=no, where the temporary rule is the wanted one.
SSH_PORT=822; ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; PENDING=1; DRY_RUN=0
fake_v6 yes
for web in yes no; do
    EXPOSE_WEB=$web; CURRENT_SSH_PORTS='443 '; EXTRA_PORTS=''
    FAKE4=('deny 443/tcp'); FAKE6=('deny 443/tcp'); fake_files; FAKE_UP=0
    fw "moving SSH from 443, with UFW off, the operator's deny 443/tcp and EXPOSE_WEB=$web" 1
    stays_off "moving SSH from 443, with UFW off, the operator's deny 443/tcp and EXPOSE_WEB=$web"
    rules46 | grep -qxF '4 deny 443/tcp' && rules46 | grep -qxF '6 deny 443/tcp' ||
        fail "step_firewall moving SSH from 443 with the operator's deny 443/tcp, EXPOSE_WEB=$web: the rules are:"$'\n'"$(rules46)"
    FAKE4=("allow from 192.168.1.50 to any port 443 proto tcp comment 'server-prep: ssh admin'" 'deny from 192.168.1.0/24 to any port 443')
    FAKE6=(); fake_files; FAKE_UP=1
    fw "moving SSH from 443, an old admin rule on 443 before the operator's deny of its network, EXPOSE_WEB=$web" 1
    rules46 | grep -qxF "4 allow from 192.168.1.50 to any port 443 proto tcp comment 'server-prep: ssh admin'" &&
        [[ $STEP_NOTES == *'UFW rules of earlier answers kept'* ]] ||
        fail "step_firewall moving SSH from 443, an old admin rule before a deny, EXPOSE_WEB=$web: notes '$STEP_NOTES', rules:"$'\n'"$(rules46)"
done
EXPOSE_WEB=no
for ex in 2222 ''; do
    EXTRA_PORTS=$ex; CURRENT_SSH_PORTS='2222 '
    FAKE4=(); FAKE6=("allow from 2001:db8::50 to any port 2222 proto tcp comment 'server-prep: ssh admin'" 'deny from 2001:db8::/64 to any port 2222')
    fake_files; FAKE_UP=1
    fw "moving SSH from 2222, an old IPv6 admin rule on 2222 before the operator's deny of its network, EXTRA_PORTS='$ex'" 1
    rules46 | grep -qxF "6 allow from 2001:db8::50 to any port 2222 proto tcp comment 'server-prep: ssh admin'" ||
        fail "step_firewall moving SSH from 2222, EXTRA_PORTS='$ex': deleted the old IPv6 admin rule:"$'\n'"$(rules46)"
done
CURRENT_SSH_PORTS='822 '; EXTRA_PORTS=''; PENDING=0; FAKE_UP=1
pass "step_firewall: the rule in the place of an old SSH port's temporary rule counts as SSH's: a deny of the operator's keeps UFW off or the old rule, whatever EXPOSE_WEB and EXTRA_PORTS say"

# A rule of the operator's with another key that comes before that https or extra rule (deny 443, a deny of a
# range of ports): ufw_shadowed counts it as one that refuses that port's SSH opening (ufw_ssh_opening, not
# the SSH comment alone), whatever EXPOSE_WEB says. With UFW off it keeps UFW off; with UFW on, an old SSH rule
# of server-prep's on that port before it is its exception and stays (ufw_exceptions), and the step fails.
SSH_PORT=822; ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''; PENDING=1; DRY_RUN=0
fake_v6 yes
for c in 'yes|443|443||deny 443' 'yes|443|443||deny 400:500/tcp' 'no|2222|2222|2222|deny 2000:2300/tcp'; do
    IFS='|' read -r web port cur ex r <<<"$c"
    EXPOSE_WEB=$web; CURRENT_SSH_PORTS="$cur "; EXTRA_PORTS=$ex
    FAKE4=("$r"); FAKE6=("$r"); fake_files; FAKE_UP=0
    fw "moving SSH from $port, with UFW off and the operator's $r before the rule in the place of its temporary rule" 1
    stays_off "moving SSH from $port, with UFW off and the operator's $r before the rule in the place of its temporary rule"
    FAKE4=("allow from 192.168.1.50 to any port $port proto tcp comment 'server-prep: ssh admin'" "$r")
    FAKE6=("$r"); fake_files; FAKE_UP=1
    fw "moving SSH from $port, an old admin rule on $port before the operator's $r" 1
    rules46 | grep -qxF "4 allow from 192.168.1.50 to any port $port proto tcp comment 'server-prep: ssh admin'" &&
        [[ $STEP_NOTES == *'UFW rules of earlier answers kept'* ]] ||
        fail "step_firewall moving SSH from $port, an old admin rule before the operator's $r: notes '$STEP_NOTES', rules:"$'\n'"$(rules46)"
done
CURRENT_SSH_PORTS='822 '; EXTRA_PORTS=''; EXPOSE_WEB=no; PENDING=0; FAKE_UP=1
pass "step_firewall: the operator's rule with another key before the rule in the place of an old SSH port's temporary rule refuses that port's SSH opening: UFW stays off, or the old SSH rule on that port stays"

# With UFW off during a move of the SSH port, the to-do that leaves UFW off never offers "sudo ufw enable"
# because of a temporary rule of the old port: the SSH step of the same run moves SSH off that port, and
# while UFW is off, phase B cannot delete that rule. Once the move is done, ufw enable would let the
# operator's deny refuse the only SSH port, while the old port is open with nothing behind it.
SSH_PORT=822; CURRENT_SSH_PORTS='22 '; ADMIN_IPS=192.168.1.50; PENDING=1
FAKE4=('deny from 192.168.1.0/24 to any port 800:900 proto tcp'); FAKE6=(); fake_files; FAKE_UP=0
fw "moving SSH from 22, with UFW off and the operator's deny of the admin network on 800:900" 1
stays_off "moving SSH from 22, with UFW off and the operator's deny of the admin network on 800:900"
rules46 | grep -qxF "4 allow from 192.168.1.50 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'" &&
    [[ ${MANUAL_TODO[*]} != *'turn UFW on yourself'* ]] && ! grep -qF 'unless that rule refuses those logins on purpose' "$tmp/out" ||
    fail "step_firewall moving SSH from 22 with UFW off and a deny of the admin network: offers to turn UFW on: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"$'\n'"$(rules46)"
CURRENT_SSH_PORTS='822 '; ADMIN_IPS=''; PENDING=0; FAKE_UP=1
pass "step_firewall: with UFW off during a move of the SSH port, the to-do never offers ufw enable because of the old port's temporary rule"

# --- what an answer that is not applied holds back, on the rule files (issue #249) ------------------------------
# Each case above where an answer is not applied (a rule of the operator's with another action, for both IP
# versions or one, or one the rule files do not show; a deny that comes first) or a rule of earlier answers is
# a deny's exception holds back only the rules of earlier answers on the SSH ports: the others go in the same
# run, the plan and the dry run list them, and the result follows what stays.
fake_v6 yes; FAKE_UP=1; FAKE_SKIP=''; FAKE_FAIL=''; FAKE_HIDE=(); DRY_RUN=0
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN=''; PANEL_ACCESS=''; PANEL_IP=''; PENDING=0
OLD10="allow from 203.0.113.10 to any port 822 proto tcp comment 'server-prep: ssh admin'"
HTTP="allow 80/tcp comment 'server-prep: http'"
DHTTP="route allow 80/tcp comment 'server-prep: docker http'"
# The operator's deny 80/tcp where EXPOSE_WEB=yes asks to allow it, in both rule files, in user6.rules alone
# (the step adds allow 80/tcp for IPv4), or in neither (the files do not show it), and an admin address removed
# from ADMIN_IPS: its SSH rule goes, in the plan, the dry run and the run, the deny stays, the run warns and
# exits 0. An IP version the deny holds, or a rule the files do not show, is not missing after the adds
# (ufw_missing_rules): that answer is not applied, and on another port than SSH's it holds nothing back.
ADMIN_IPS=192.168.1.50; EXPOSE_WEB=yes; EXTRA_PORTS=''
for c in 'both|deny 80/tcp|deny 80/tcp|' 'IPv6 alone||deny 80/tcp|' 'neither|deny 80/tcp|deny 80/tcp|hide'; do
    IFS='|' read -r where d4 d6 hide <<<"$c"
    FAKE4=("$ADMIN_RULE" "$OLD10"); [[ -z $d4 ]] || FAKE4+=("$d4")
    FAKE6=("$d6"); FAKE_HIDE=(); [[ -z $hide ]] || FAKE_HIDE=('4 deny 80/tcp' '6 deny 80/tcp'); fake_files
    out="$(ufw_plan_cleanup 2>&1)"
    [[ $out == *"                        ${OLD10%% comment *}  # server-prep: ssh admin"* && $out != *'earlier answers stay'* && $out != *'keeps'* ]] ||
        fail "ufw_plan_cleanup with the operator's deny 80/tcp in $where rule file(s): the plan is:"$'\n'"$out"
    DRY_RUN=1
    fw "dry run with the operator's deny 80/tcp in $where rule file(s)" 0
    grep -qxF "  [dry-run] ufw --force delete ${OLD10%% comment *} comment server-prep: ssh admin" "$tmp/out" ||
        fail "step_firewall: the dry run with the operator's deny 80/tcp in $where rule file(s) keeps the old SSH rule:"$'\n'"$(cat "$tmp/out")"
    DRY_RUN=0
    fw "with the operator's deny 80/tcp in $where rule file(s)" 0
    ! rules46 | grep -qF 203.0.113.10 && rules46 | grep -qx '6 deny 80/tcp' && { [[ -z $d4 ]] || rules46 | grep -qx '4 deny 80/tcp'; } ||
        fail "step_firewall with the operator's deny 80/tcp in $where rule file(s): the rules are:"$'\n'"$(rules46)"
    [[ $STEP_NOTES == *"deleted 1 UFW rule(s) of earlier answers: ${OLD10%% comment *} (server-prep: ssh admin)"* &&
        $STEP_NOTES == *'not applied: allow 80/tcp'* && $STEP_NOTES != *'earlier answers kept'* ]] ||
        fail "step_firewall with the operator's deny 80/tcp in $where rule file(s): notes '$STEP_NOTES'"
done
FAKE_HIDE=(); FAKE4=("$ADMIN_RULE"); FAKE6=('deny 80/tcp'); fake_files
fw "with the operator's deny 80/tcp in user6.rules alone, again" 0
rules46 | grep -qxF "4 $HTTP" || fail "step_firewall did not add allow 80/tcp for IPv4:"$'\n'"$(rules46)"
EXPOSE_WEB=no
pass "step_firewall: the operator's deny 80/tcp, for both IP versions, one or in no rule file, no longer keeps the SSH rule of a removed admin address"

# The operator's allow 822/tcp for IPv6 alone where the answers ask for limit (no SSH sources): the step adds
# limit 822/tcp for IPv4, the answer is not applied for IPv6, on the SSH port. The old admin rule stays, 80/tcp
# and its route copy (EXPOSE_WEB went from yes to no) go, the run fails.
ADMIN_IPS=''
FAKE4=("$ADMIN_RULE" "$HTTP" "$DHTTP"); FAKE6=('allow 822/tcp' "$HTTP" "$DHTTP"); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"                        ${HTTP%% comment *}  # server-prep: http"* && $out == *"                        ${DHTTP%% comment *}  # server-prep: docker http"* &&
    $out == *'Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822: a UFW rule the firewall step does not manage blocks limit 822/tcp'* &&
    $out != *'port 822 proto tcp  #'* ]] ||
    fail "ufw_plan_cleanup with the operator's allow 822/tcp for IPv6 alone: the plan is:"$'\n'"$out"
fw "with the operator's allow 822/tcp for IPv6 alone where limit is wanted" 1
[[ $(rules46) == "4 $ADMIN_RULE"$'\n'"4 $LIMIT"$'\n6 allow 822/tcp' ]] ||
    fail "step_firewall with the operator's allow 822/tcp for IPv6 alone: the rules are:"$'\n'"$(rules46)"
[[ $STEP_NOTES == *"UFW rules of earlier answers kept: not applied: limit 822/tcp; kept on the SSH port(s) 822: ${ADMIN_RULE%% comment *} (server-prep: ssh admin)"* &&
    $STEP_NOTES == *'deleted 2 UFW rule(s) of earlier answers'* ]] ||
    fail "step_firewall with the operator's allow 822/tcp for IPv6 alone: notes '$STEP_NOTES'"
pass "step_firewall: the operator's rule with another action for IPv6 alone keeps the rules of earlier answers on the SSH port, and only those"

# A deny of the admin network that comes first (SSH was open to everyone, rate-limited; EXPOSE_WEB went from
# yes to no): the old limit rule stays, 80/tcp and its route copy go, in the plan, the dry run and the run,
# which fails. Those deletes move the deny up: the warning and the to-do name its number after them, the dry
# run's too (it deletes nothing, but names what the run names), and the to-do's commands put the new SSH rule
# right above it. The next run deletes the limit rule.
ADMIN_IPS=192.168.1.50
FAKE4=("$LIMIT" "$HTTP" "$DHTTP" 'deny from 192.168.1.0/24 to any port 822'); FAKE6=("$LIMIT" "$HTTP" "$DHTTP"); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"                        ${HTTP%% comment *}  # server-prep: http"* &&
    $out == *'Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822: a UFW rule the firewall step does not manage blocks allow from 192.168.1.50 to any port 822 proto tcp'* &&
    $out != *'limit 822/tcp  #'* ]] ||
    fail "ufw_plan_cleanup with a deny of the admin network that comes first: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run with a deny of the admin network that comes first, and 80/tcp of earlier answers' 1
grep -qxF '  [dry-run] ufw --force delete allow 80/tcp comment server-prep: http' "$tmp/out" && ! grep -qF 'delete limit 822/tcp' "$tmp/out" ||
    fail "step_firewall: the dry run with a deny of the admin network that comes first:"$'\n'"$(cat "$tmp/out")"
grep -qF 'comes first for IPv4 and refuses it: deny from 192.168.1.0/24 to any port 822 (number 2 in sudo ufw status numbered)' "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *'then sudo ufw insert 2 allow from 192.168.1.50 to any port 822 proto tcp'* ]] ||
    fail "step_firewall: the dry run with a deny that comes first does not name its number after the deletes of 80/tcp: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with a deny of the admin network that comes first, and 80/tcp of earlier answers' 1
[[ $(rules46) == "4 $LIMIT"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"4 $ADMIN_RULE"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall with a deny of the admin network that comes first, and 80/tcp of earlier answers: the rules are:"$'\n'"$(rules46)"
grep -qF 'comes first for IPv4 and refuses it: deny from 192.168.1.0/24 to any port 822 (number 2 in sudo ufw status numbered)' "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *'then sudo ufw insert 2 allow from 192.168.1.50 to any port 822 proto tcp'* ]] ||
    fail "step_firewall with a deny that comes first, after the deletes of 80/tcp: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
apply_todo 'the to-do of a deny that comes first, after the deletes of 80/tcp'
[[ $(rules46) == "4 $LIMIT"$'\n'"4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"6 $LIMIT" ]] ||
    fail "the to-do of a deny that comes first, after the deletes of 80/tcp: the rules are:"$'\n'"$(rules46)"
fw 'once the new SSH rule is above the deny' 0
[[ $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822' ]] ||
    fail "step_firewall once the new SSH rule is above the deny: the rules are:"$'\n'"$(rules46)"
pass 'step_firewall: a deny that comes first keeps the rules of earlier answers on the SSH port, and only those; its warning and to-do name its number after the deletes'

# An old admin rule that a deny of its network makes an exception, once the answers open SSH to everyone, after
# 80/tcp of earlier answers, and another old SSH rule (of an address the deny does not cover) after the deny:
# both rules on the SSH port stay, as for an answer on the SSH port that is not applied, 80/tcp and its route
# copy go, and the run fails. The warning and the to-do name the deny's number after the deletes, the dry
# run's too. Once the to-do's command makes the old admin rule the operator's, the next run deletes the other
# old SSH rule.
ADMIN_IPS=''
FAKE4=("$HTTP" "$ADMIN_RULE" 'deny from 192.168.1.0/24 to any port 822' "$DHTTP" "$OLD10"); FAKE6=("$HTTP" "$DHTTP"); fake_files
DRY_RUN=1
fw 'dry run with an old admin rule a deny makes an exception, and 80/tcp of earlier answers' 1
grep -qF "lets 192.168.1.50 in on port 822 before a UFW rule without the server-prep tag, which refuses them for IPv4: deny from 192.168.1.0/24 to any port 822 (number 2 in sudo ufw status numbered)" "$tmp/out" &&
    [[ ${MANUAL_TODO[*]} == *'(number 2 in sudo ufw status numbered after the firewall step: check it there)'* ]] ||
    fail "step_firewall: the dry run with an old admin rule a deny makes an exception does not name its number after the deletes of 80/tcp: todo '${MANUAL_TODO[*]}'"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"                        ${HTTP%% comment *}  # server-prep: http"* &&
    $out == *'Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822: deleting allow from 192.168.1.50 to any port 822 proto tcp would refuse new SSH logins from 192.168.1.50 (IPv4), which the answers let in: deny from 192.168.1.0/24 to any port 822 comes next'* &&
    $out != *'port 822 proto tcp  #'* ]] ||
    fail "ufw_plan_cleanup with an old admin rule a deny makes an exception, and 80/tcp of earlier answers: the plan is:"$'\n'"$out"
fw 'with an old admin rule a deny makes an exception, and 80/tcp of earlier answers' 1
[[ $(rules46) == "4 $ADMIN_RULE"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"4 $OLD10"$'\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall with an old admin rule a deny makes an exception, and 80/tcp of earlier answers: the rules are:"$'\n'"$(rules46)"
grep -qF "lets 192.168.1.50 in on port 822 before a UFW rule without the server-prep tag, which refuses them for IPv4: deny from 192.168.1.0/24 to any port 822 (number 2 in sudo ufw status numbered)" "$tmp/out" &&
    [[ $STEP_NOTES == *"UFW rules of earlier answers kept: deleting ${ADMIN_RULE%% comment *} would refuse new SSH logins from 192.168.1.50 (IPv4), which the answers let in: deny from 192.168.1.0/24 to any port 822 comes next; kept on the SSH port(s) 822: ${ADMIN_RULE%% comment *} (server-prep: ssh admin); ${OLD10%% comment *} (server-prep: ssh admin)"* &&
    $STEP_NOTES == *'deleted 2 UFW rule(s) of earlier answers'* ]] ||
    fail "step_firewall with an old admin rule a deny makes an exception, and 80/tcp of earlier answers: notes '$STEP_NOTES'"$'\n'"$(cat "$tmp/out")"
apply_keep 'the to-do of an old admin rule a deny makes an exception, after the deletes of 80/tcp'
fw 'once the old admin rule is the operator'"'"'s, after the deletes of 80/tcp' 0
[[ $(rules46) == "4 allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'"$'\n4 deny from 192.168.1.0/24 to any port 822\n'"4 $LIMIT"$'\n'"6 $LIMIT" ]] ||
    fail "step_firewall once the old admin rule is the operator's: the rules are:"$'\n'"$(rules46)"
pass "step_firewall: a deny's exception keeps the rules of earlier answers on the SSH port, and only those; its warning names the deny's number after the deletes"

# A wanted EXTRA_PORTS range that holds the SSH port (2000:2300/tcp holds 2222), with the operator's deny of that
# range in its place, after the admin's SSH rule and the SSH rule of an address removed from ADMIN_IPS. A range
# never takes the place of an SSH rule (ufw_ssh_opening), and the admin's rule comes before the deny, so nothing
# holds SSH back: the removed address's rule goes, in the plan, the dry run and the run, which warns about the
# range and exits 0, and so does the re-run. Counting the range held that rule back and failed every run.
SSH_PORT=2222; CURRENT_SSH_PORTS='2222 '; LISTEN=''; ADMIN_IPS=192.168.1.50; EXPOSE_WEB=no; EXTRA_PORTS=2000:2300/tcp; PENDING=0
A50="allow from 192.168.1.50 to any port 2222 proto tcp comment 'server-prep: ssh admin'"
A10="allow from 203.0.113.10 to any port 2222 proto tcp comment 'server-prep: ssh admin'"
FAKE4=("$A50" "$A10" 'deny 2000:2300/tcp'); FAKE6=('deny 2000:2300/tcp'); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"                        ${A10%% comment *}  # server-prep: ssh admin"* && $out != *'earlier answers stay'* && $out != *'keeps'* ]] ||
    fail "ufw_plan_cleanup with the operator's deny of an extra range that holds the SSH port, after the admin's rule: the plan is:"$'\n'"$out"
DRY_RUN=1
fw "dry run with the operator's deny of an extra range that holds the SSH port, after the admin's rule" 0
grep -qxF "  [dry-run] ufw --force delete ${A10%% comment *} comment server-prep: ssh admin" "$tmp/out" ||
    fail "step_firewall: the dry run with the operator's deny of an extra range after the admin's rule keeps the SSH rule of a removed address:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw "with the operator's deny of an extra range that holds the SSH port, after the admin's rule" 0
! rules46 | grep -qF 203.0.113.10 && rules46 | grep -qxF "4 $A50" && rules46 | grep -qx '4 deny 2000:2300/tcp' && rules46 | grep -qx '6 deny 2000:2300/tcp' ||
    fail "step_firewall with the operator's deny of an extra range after the admin's rule: the rules are:"$'\n'"$(rules46)"
grep -qF "the answers ask for 'allow 2000:2300/tcp', but a UFW rule without the server-prep tag is in its place" "$tmp/out" &&
    [[ $STEP_NOTES == *"deleted 1 UFW rule(s) of earlier answers: ${A10%% comment *} (server-prep: ssh admin)"* && $STEP_NOTES != *'earlier answers kept'* ]] ||
    fail "step_firewall with the operator's deny of an extra range after the admin's rule: notes '$STEP_NOTES'"$'\n'"$(cat "$tmp/out")"
before="$(rules46)"
fw "re-run with the operator's deny of an extra range that holds the SSH port, after the admin's rule" 0
[[ $(rules46) == "$before" ]] || fail "step_firewall: the re-run with the operator's deny of an extra range changed the rules:"$'\n'"$(rules46)"
# The same deny before the SSH rules, while SSH moves from 2222 to 822 without SSH sources: it refuses the
# temporary rule of 2222 first (ufw_shadowed), an SSH rule of the answers that is not applied. So the rules of
# earlier answers on the SSH ports stay, 80/tcp goes and the run fails.
SSH_PORT=822; CURRENT_SSH_PORTS='2222 '; LISTEN='2222 '; ADMIN_IPS=''; PENDING=1
FAKE4=('deny 2000:2300/tcp' "$A10" "$HTTP"); FAKE6=('deny 2000:2300/tcp' "$HTTP"); fake_files
fw "with the operator's deny of an extra range that holds the old SSH port, before its temporary rule" 1
rules46 | grep -qxF "4 $A10" && ! rules46 | grep -qF '80/tcp' ||
    fail "step_firewall with the operator's deny of an extra range before the temporary rule: the rules are:"$'\n'"$(rules46)"
[[ $STEP_NOTES == *"UFW rules of earlier answers kept: not applied: limit 2222/tcp; kept on the SSH port(s) 822, 2222: ${A10%% comment *} (server-prep: ssh admin)"* &&
    $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow 80/tcp (server-prep: http)'* ]] ||
    fail "step_firewall with the operator's deny of an extra range before the temporary rule: notes '$STEP_NOTES'"$'\n'"$(cat "$tmp/out")"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN=''; EXTRA_PORTS=''; PENDING=0
pass "step_firewall: the operator's deny of an extra range that holds the SSH port holds the cleanup back only when it refuses an SSH rule of the answers first"

# The same with an extra port that is the SSH port itself (EXTRA_PORTS=822, or 22 while SSH moves from 22),
# with SSH sources: the extra rule "allow 822/tcp" takes no temporary rule's place, so it is no SSH opening,
# and the operator's deny 822/tcp in its place holds nothing back while the admin's SSH rule comes before it.
# The SSH rule of a removed address goes, as with the range, in the plan and the run. Without SSH sources,
# "allow 22/tcp" takes the place of the temporary rule of 22, and the same deny keeps the rules on the SSH ports.
A50="allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
A10="allow from 203.0.113.10 to any port 822 proto tcp comment 'server-prep: ssh admin'"
T22="allow from 192.168.1.50 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN=''; ADMIN_IPS=192.168.1.50; EXPOSE_WEB=no; EXTRA_PORTS=822; PENDING=0
FAKE4=("$A50" "$A10" 'deny 822/tcp'); FAKE6=('deny 822/tcp'); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"                        ${A10%% comment *}  # server-prep: ssh admin"* && $out != *'earlier answers stay'* && $out != *'keeps'* ]] ||
    fail "ufw_plan_cleanup with the operator's deny 822/tcp where EXTRA_PORTS=822, after the admin's rule: the plan is:"$'\n'"$out"
fw "with the operator's deny 822/tcp where EXTRA_PORTS=822, after the admin's rule" 0
! rules46 | grep -qF 203.0.113.10 && rules46 | grep -qxF "4 $A50" ||
    fail "step_firewall with the operator's deny 822/tcp where EXTRA_PORTS=822: the rules are:"$'\n'"$(rules46)"
CURRENT_SSH_PORTS='22 '; LISTEN='22 '; EXTRA_PORTS=22; PENDING=1
FAKE4=("$T22" "$A50" "$A10" 'deny 22/tcp'); FAKE6=('deny 22/tcp'); fake_files
fw "moving SSH from 22, with the operator's deny 22/tcp where EXTRA_PORTS=22, after the temporary admin rule of 22" 0
! rules46 | grep -qF 203.0.113.10 && rules46 | grep -qxF "4 $T22" && rules46 | grep -qxF "4 $A50" ||
    fail "step_firewall moving SSH from 22 with the operator's deny 22/tcp where EXTRA_PORTS=22: the rules are:"$'\n'"$(rules46)"
ADMIN_IPS=''
FAKE4=("$A10" 'deny 22/tcp'); FAKE6=('deny 22/tcp'); fake_files
fw "moving SSH from 22 without SSH sources, with the operator's deny 22/tcp where EXTRA_PORTS=22" 1
rules46 | grep -qxF "4 $A10" ||
    fail "step_firewall moving SSH from 22 without SSH sources, with the operator's deny 22/tcp: the rules are:"$'\n'"$(rules46)"
SSH_PORT=822; CURRENT_SSH_PORTS='822 '; LISTEN=''; EXTRA_PORTS=''; PENDING=0
pass "step_firewall: an extra port on the SSH port, beside SSH rules with sources, holds the cleanup back no more than a range does"

# Only the rules the run deletes count for what it warns about: those it keeps on the SSH ports stay open. The
# operator's allow 822/tcp for IPv6 where the answers ask for limit (no SSH sources) keeps the old tailnet rule
# on 822, so a deny of another network after it refuses nothing that came in on tailscale0: the plan, the dry
# run and the run say nothing of it, and 80/tcp of earlier answers goes.
ADMIN_IPS=''
TSR="allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"
FAKE4=("$TSR" "$HTTP" 'deny from 203.0.113.0/24'); FAKE6=("$TSR" "$HTTP" 'allow 822/tcp'); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"                        ${HTTP%% comment *}  # server-prep: http"* && $out != *"${TSR%% comment *}  #"* &&
    $out == *'Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822'* && $out != *'on tailscale0 from'* ]] ||
    fail "ufw_plan_cleanup with the old tailnet rule kept on the SSH port and a deny after it: the plan is:"$'\n'"$out"
DRY_RUN=1
fw 'dry run with the old tailnet rule kept on the SSH port and a deny after it' 1
grep -qxF '  [dry-run] ufw --force delete allow 80/tcp comment server-prep: http' "$tmp/out" && ! grep -qF 'on tailscale0 from' "$tmp/out" ||
    fail "step_firewall: the dry run with the old tailnet rule kept on the SSH port and a deny after it:"$'\n'"$(cat "$tmp/out")"
DRY_RUN=0
fw 'with the old tailnet rule kept on the SSH port and a deny after it' 1
rules46 | grep -qxF "4 $TSR" && rules46 | grep -qxF "6 $TSR" && ! rules46 | grep -qF '80/tcp' && ! grep -qF 'on tailscale0 from' "$tmp/out" &&
    [[ $STEP_NOTES != *'on tailscale0 from'* && ${MANUAL_TODO[*]} != *'on tailscale0 from'* ]] ||
    fail "step_firewall with the old tailnet rule kept on the SSH port and a deny after it: notes '$STEP_NOTES'"$'\n'"$(rules46)"$'\n'"$(cat "$tmp/out")"
# A wanted limit rule ufw skips for IPv6 (a kernel that cannot rate-limit IPv6), while an old SSH rule for IPv6
# on 822 is kept (the old IPv4 admin rule is a deny's exception): it stays open there, so the plan does not warn
# that the deletes may stay, and the run deletes 80/tcp.
FAKE_SKIP='6:limit'
FAKE4=("$ADMIN_RULE" 'deny from 192.168.1.0/24 to any port 822' 'limit 822/tcp' "$HTTP")
FAKE6=("allow from 2001:db8::4 to any port 822 proto tcp comment 'server-prep: ssh admin'" "$HTTP"); fake_files
out="$(ufw_plan_cleanup 2>&1)"
[[ $out == *"                        ${HTTP%% comment *}  # server-prep: http"* && $out != *'have it for IPv4'* ]] ||
    fail "ufw_plan_cleanup with a limit rule ufw skips for IPv6 and an old IPv6 SSH rule kept: the plan is:"$'\n'"$out"
fw 'with a limit rule ufw skips for IPv6 and an old IPv6 SSH rule kept' 1
rules46 | grep -qxF "6 allow from 2001:db8::4 to any port 822 proto tcp comment 'server-prep: ssh admin'" && ! rules46 | grep -qF '80/tcp' &&
    [[ $STEP_NOTES == *'deleted 1 UFW rule(s) of earlier answers: allow 80/tcp (server-prep: http)'* && $STEP_NOTES != *'no new rule for'* ]] ||
    fail "step_firewall with a limit rule ufw skips for IPv6 and an old IPv6 SSH rule kept: notes '$STEP_NOTES'"$'\n'"$(rules46)"
FAKE_SKIP=''
pass 'step_firewall: the rules kept on the SSH ports count neither for the tailnet warning nor for a rule missing in one IP version'
