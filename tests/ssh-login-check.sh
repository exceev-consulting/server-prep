#!/usr/bin/env bash
# shellcheck disable=SC2034   # ASSUME_YES, FORCE, LOG_FILE... are read by the sourced functions
# Tests what --yes and --yes --force answer (issue #65): confirm() returns each question's own default
# under --yes, and yes only with --force; the Docker restart and the SSH step's no-key guard follow it.
# Then the automatic login check that replaces the operator's test in a run with --yes: the sshd -T
# matcher (AllowUsers, DenyUsers, the groups, PubkeyAuthentication, AuthenticationMethods) and the
# AuthorizedKeysFile paths on sample text, the UFW rule matcher on sample `ufw status verbose` lines,
# during a move of the SSH port, the operator's UFW rule that refuses the new SSH rule first or in its
# place, read from sample rule files (issue #247), ssh_login_check with fake sshd, ss, ufw and
# ssh-keyscan, and
# step_ssh's choice: phase B and the timer stopped when the check passes; the old port, its temporary
# UFW rules and the rollback timer kept when it fails; with --yes --force and no admin key, the check
# skips only its key check; a file sshd reads before 00-server-prep.conf (issue #204) is reported in
# each case, and a failed check's to-do points to it. Only a temporary folder is written: no root
# needed, nothing on the host is touched.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! tmp="$(mktemp -d)" || [[ -z $tmp || ! -d $tmp ]]; then
    printf 'not ok: mktemp -d failed, no temporary directory for the SSH login check tests\n'
    exit 1
fi
trap 'rm -rf "$tmp"' EXIT

# Load the real functions without starting a run (see tests/exit-status.sh).
# shellcheck disable=SC1091
. "$SCRIPT_DIR/server-prep.sh" --yes

fail() { printf 'not ok: %s\n' "$*"; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }
LOG_FILE="$tmp/run.log"
# Never the host's UFW files, rules or addresses: the login check reads the rule files during a move of the
# SSH port (ufw_ssh_refused). UFW_ADDED is what "ufw show added" prints; the server's own addresses are
# web-01's, as `ip -o addr show` lists them.
UFW_DIR="$tmp/ufw"; UFW_DEFAULTS="$tmp/ufw/default-ufw"; UFW_PROC_IPV6="$tmp"
mkdir -p "$UFW_DIR" || fail "cannot create $UFW_DIR"
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"
UFW_ADDED=''
ufw_added() { [[ -n $UFW_ADDED ]] && printf "Added user rules (see 'ufw status' for running firewall):\n%s\n" "$UFW_ADDED"; }
ip() {
    [[ $* == '-o addr show' ]] || return 0
    printf '%s\n' '1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever' \
        '2: eth0    inet 192.168.1.10/24 brd 192.168.1.255 scope global eth0\       valid_lft forever preferred_lft forever'
}
: > "$LOG_FILE"

# --- confirm: --yes gives the default, --yes --force gives yes ---------------------------------------
[[ $ASSUME_YES -eq 1 && $INTERACTIVE -eq 0 && $FORCE -eq 0 ]] || fail "--yes gave ASSUME_YES=$ASSUME_YES INTERACTIVE=$INTERACTIVE FORCE=$FORCE"
confirm 'Restart now?' no > /dev/null && fail 'confirm: --yes answered yes to a default-no question'
confirm 'Proceed?' yes > /dev/null || fail 'confirm: --yes answered no to a default-yes question'
out="$(confirm 'Restart now?' no)"
[[ $out == *'Restart now? no (--yes keeps the default)'* ]] || fail "confirm: --yes does not say what it answered: '$out'"
FORCE=1
confirm 'Restart now?' no > /dev/null || fail 'confirm: --yes --force answered no to a default-no question'
confirm 'Proceed?' yes > /dev/null || fail 'confirm: --yes --force answered no to a default-yes question'
FORCE=0
st=0
out="$( (confirm 'No default?') 2>&1)" || st=$?
[[ $st -eq 1 && $out == *'confirm: no default'* ]] || fail "confirm without a default gave status $st: '$out'"
pass 'confirm: --yes answers each default, --yes --force answers yes, and a question without a default stops the run'

# The flags as parsed from the command line, in a fresh shell
got="$(bash -c '. "$1" --yes --force; echo "$ASSUME_YES $INTERACTIVE $FORCE"' _ "$SCRIPT_DIR/server-prep.sh" 2>&1)"
[[ $got == '1 0 1' ]] || fail "--yes --force gave '$got', want ASSUME_YES=1 INTERACTIVE=0 FORCE=1"
pass '--yes --force sets ASSUME_YES and FORCE'

# --- step_docker: running containers restart only with --yes --force --------------------------------
if command -v jq > /dev/null 2>&1; then
    real_have="$(declare -f have)"
    have() { [[ $1 == docker || $1 == jq ]]; }
    docker() { [[ "$*" == 'ps -q' ]] && printf 'c1\nc2\n'; return 0; }
    pkg_install() { :; }
    pkg_from() { return 1; }        # Docker not from download.docker.com: its repository is left as it is
    docker_repo() { fail 'step_docker set up the Docker repository'; }
    OS_ID=debian; OS_CODENAME=trixie
    write_file() { cat > /dev/null; changed; }
    run() { printf '%s\n' "$*" >> "$tmp/calls"; }
    # this host's daemon.json, if any, reads as {}: the step always has log rotation to add
    cat() { if [[ "$*" == /etc/docker/daemon.json ]]; then echo '{}'; else command cat "$@"; fi; }
    INSTALL_DOCKER=yes; DRY_RUN=0
    expect_docker_restart() {   # expect_docker_restart FORCE yes|no
        FORCE="$1"; STEP_NOTES=''; MANUAL_TODO=(); : > "$tmp/calls"
        step_docker > "$tmp/docker-out" 2>&1 || fail "step_docker failed with FORCE=$1: $(cat "$tmp/docker-out")"
        if [[ $2 == yes ]]; then
            grep -qx 'systemctl restart docker' "$tmp/calls" || fail "--yes --force did not restart Docker: $(paste -sd';' "$tmp/calls")"
        else
            grep -q 'restart docker' "$tmp/calls" && fail '--yes restarted Docker with running containers'
            [[ ${MANUAL_TODO[*]} == *'Restart Docker when convenient'* ]] || fail "--yes left no todo to restart Docker: ${MANUAL_TODO[*]}"
        fi
    }
    expect_docker_restart 0 no
    expect_docker_restart 1 yes
    pass 'step_docker: --yes keeps running containers up and adds a todo, --yes --force restarts Docker'
    FORCE=0
    eval "$real_have"
    unset -f docker pkg_install pkg_from docker_repo write_file run cat
else
    printf 'skip: step_docker restart (jq not found)\n'
fi

# --- ssh_glob, ssh_host_match, ssh_user_match: OpenSSH's patterns -----------------------------------
real_yes="$(declare -f yes_)"   # the script's own yes_, which ufw_wanted_rules calls: back after these tests
yes_() { "$@" || fail "want a match: $*"; }
no_() { "$@" && fail "want no match: $*"; return 0; }
yes_ ssh_glob admin admin
yes_ ssh_glob admin 'adm*'
yes_ ssh_glob admin 'a?min'
no_ ssh_glob admin '[ab]dmin'          # [ is literal in OpenSSH
yes_ ssh_glob '[ab]dmin' '[ab]dmin'
no_ ssh_glob admin Admin               # user names compare as they are
yes_ ssh_host_match localhost 127.0.0.1 '127.0.0.0/8'
yes_ ssh_host_match localhost 127.0.0.1 '0.0.0.0/0'
yes_ ssh_host_match localhost 127.0.0.1 '127.0.0.1/32'
yes_ ssh_host_match localhost 127.0.0.1 '127.0.0.*'
yes_ ssh_host_match localhost 127.0.0.1 'LOCALHOST'
yes_ ssh_host_match localhost 127.0.0.1 '192.0.2.1,*'
no_ ssh_host_match localhost 127.0.0.1 '198.51.100.2,100.64.0.0/10'
no_ ssh_host_match localhost 127.0.0.1 '10.0.0.0/8'
no_ ssh_host_match localhost 127.0.0.1 '::1/128'
no_ ssh_host_match localhost 127.0.0.1 '!127.0.0.1,*'
no_ ssh_host_match localhost 127.0.0.1 '*,!localhost'
yes_ ssh_user_match admin localhost 127.0.0.1 admin
yes_ ssh_user_match admin localhost 127.0.0.1 'admin@127.0.0.0/8'
yes_ ssh_user_match admin localhost 127.0.0.1 '*@localhost'
no_ ssh_user_match admin localhost 127.0.0.1 'admin@192.168.1.0/24'
no_ ssh_user_match admin localhost 127.0.0.1 'root@127.0.0.1'
eval "$real_yes"
pass 'ssh_glob, ssh_host_match and ssh_user_match read wildcards, CIDRs, negations and user@host like OpenSSH'

# --- sshd_login_refused: "sshd -T -C user=admin,..." output, as OpenSSH 10 prints it ------------------
# what 00-server-prep.conf gives with a panel on Tailscale and a public IP
T_PREP='port 822
permitrootlogin no
pubkeyauthentication yes
authorizedkeysfile .ssh/authorized_keys .ssh/authorized_keys2
allowusers admin
allowusers root@198.51.100.2,100.64.0.0/10
authenticationmethods publickey'
refused() {   # refused LABEL WANT ("" = allowed) EXTRA_SSHD_T [GROUPS]
    local got
    got="$(printf '%s\n%s\n' "$T_PREP" "$3" | sshd_login_refused admin "${4:-admin sudo}" localhost 127.0.0.1)"
    if [[ -z $2 ]]; then
        [[ -z $got ]] || fail "sshd_login_refused $1: refused with '$got', want allowed"
    else
        [[ $got == *"$2"* ]] || fail "sshd_login_refused $1: gave '$got', want '$2'"
    fi
}
refused "server-prep's config" '' ''
got="$(printf 'port 822\nallowusers root@198.51.100.2\n' | sshd_login_refused admin 'admin sudo' localhost 127.0.0.1)"
[[ $got == 'AllowUsers does not list admin for 127.0.0.1' ]] || fail "sshd_login_refused, root only in AllowUsers: gave '$got'"
refused 'AllowUsers admin@ the loopback' '' 'allowusers admin@127.0.0.0/8'
refused 'DenyUsers adm*' 'DenyUsers has adm*' 'denyusers adm*'
refused 'DenyUsers for another user' '' 'denyusers bob'
refused 'AllowGroups wheel' 'AllowGroups lists no group of admin' 'allowgroups wheel'
refused 'AllowGroups sudo' '' 'allowgroups sudo'
refused 'AllowGroups and a user with no group' 'AllowGroups lists no group of admin' 'allowgroups sudo' ' '
refused 'DenyGroups su*' 'DenyGroups has su* (group sudo)' 'denygroups su*'
refused 'PubkeyAuthentication no' 'PubkeyAuthentication is no' 'pubkeyauthentication no'
refused 'AuthenticationMethods with a password' 'asks for more than a key' 'authenticationmethods publickey,password'
refused 'AuthenticationMethods with a key-only list' '' 'authenticationmethods publickey,password publickey'
refused 'AuthenticationMethods any' '' 'authenticationmethods any'
pass 'sshd_login_refused names the AllowUsers, DenyUsers, group, PubkeyAuthentication or AuthenticationMethods line that refuses the admin, and nothing for server-prep'"'"'s config'

# --- authorized_keys_paths: the AuthorizedKeysFile files of the admin --------------------------------
got="$(authorized_keys_paths admin /home/admin 1001 <<<"$T_PREP" | paste -sd' ' -)"
[[ $got == '/home/admin/.ssh/authorized_keys /home/admin/.ssh/authorized_keys2' ]] ||
    fail "authorized_keys_paths: the default gave '$got'"
got="$(printf 'authorizedkeysfile %%h/k /etc/ssh/keys/%%u /k/%%U/%%%%h none\n' |
    authorized_keys_paths admin '/home/a&b' 1001 | paste -sd' ' -)"
[[ $got == '/home/a&b/k /etc/ssh/keys/admin /k/1001/%h' ]] || fail "authorized_keys_paths: tokens gave '$got'"
got="$(authorized_keys_paths admin /home/admin 1001 <<<'authorizedkeysfile none')"
[[ -z $got ]] || fail "authorized_keys_paths: none gave '$got'"
pass 'authorized_keys_paths expands %h, %u, %U and %%, puts a relative path under the home and skips none'

# --- ufw_allows_port: an ALLOW or LIMIT rule that lets the port in, on sample `ufw status verbose` ----
UFW_HEAD='Status: active
Logging: on (low)
Default: deny (incoming), allow (outgoing), disabled (routed)
New profiles: skip

To                         Action      From
--                         ------      ----'
ufw_rules() { printf '%s\n%s\n' "$UFW_HEAD" "$1"; }
allows() {   # allows LABEL yes|no PORT RULE-LINES
    local st=0
    ufw_rules "$4" | ufw_allows_port "$3" || st=1
    if [[ $2 == yes ]]; then
        [[ $st -eq 0 ]] || fail "ufw_allows_port $1: no rule found for port $3"
    else
        [[ $st -ne 0 ]] || fail "ufw_allows_port $1: a rule found for port $3"
    fi
}
allows 'LIMIT from anywhere' yes 822 '822/tcp                    LIMIT IN    Anywhere                   # server-prep: ssh'
allows 'the IPv6 copy, from a network' yes 822 '822/tcp (v6)               ALLOW IN    2001:db8::/32'
allows 'on tailscale0' yes 822 '822/tcp on tailscale0      ALLOW IN    Anywhere                   # server-prep: ssh tailscale'
allows 'IPv6 on tailscale0' yes 822 '822/tcp (v6) on tailscale0 ALLOW IN    Anywhere (v6)'
allows 'both protocols, from an address' yes 822 '822                        ALLOW IN    198.51.100.2'
allows 'to one address of the server' yes 822 '192.168.1.50 822/tcp       ALLOW IN    Anywhere'
allows 'every port on an interface' yes 822 'Anywhere on tailscale0     ALLOW IN    Anywhere'
allows 'a profile on the port' yes 22 '22/tcp (OpenSSH)           ALLOW IN    Anywhere'
allows 'another port' no 822 '22/tcp                     LIMIT IN    Anywhere'
allows 'a longer port' no 822 '8220/tcp                   ALLOW IN    Anywhere'
allows 'a port that ends with it' no 822 '1822/tcp                   ALLOW IN    Anywhere'
allows 'udp only' no 822 '822/udp                    ALLOW IN    Anywhere'
allows 'DENY' no 822 '822/tcp                    DENY IN     Anywhere'
allows 'an outgoing rule' no 822 '822/tcp                    ALLOW OUT   Anywhere'
allows 'a route rule' no 822 'Anywhere                   ALLOW FWD   Anywhere'
allows 'a comment that names the port' no 822 '22/tcp                     ALLOW IN    Anywhere                   # 822/tcp ALLOW IN'
allows 'no rule' no 822 ''
# UFW applies the first rule that matches: a DENY or REJECT from any source before the ALLOW blocks
# the port, a ban of one source does not
L_LIMIT='822/tcp                    LIMIT IN    Anywhere                   # server-prep: ssh'
allows 'DENY before the LIMIT' no 822 "$(printf '%s\n%s' '822/tcp                    DENY IN     Anywhere' "$L_LIMIT")"
allows 'REJECT before the LIMIT' no 822 "$(printf '%s\n%s' '822/tcp                    REJECT IN   Anywhere' "$L_LIMIT")"
allows 'DENY of every port before the LIMIT' no 822 "$(printf '%s\n%s' 'Anywhere                   DENY IN     Anywhere' "$L_LIMIT")"
allows 'DENY before the LIMIT, plain ufw status' no 822 "$(printf '%s\n%s' '822/tcp                    DENY        Anywhere' '822/tcp                    LIMIT       Anywhere')"
allows 'IPv4 DENY before both LIMIT rules' no 822 "$(printf '%s\n%s\n%s' '822/tcp                    DENY IN     Anywhere' "$L_LIMIT" '822/tcp (v6)               LIMIT IN    Anywhere (v6)')"
allows 'DENY after the LIMIT' yes 822 "$(printf '%s\n%s' "$L_LIMIT" '822/tcp                    DENY IN     Anywhere')"
allows 'DENY of one source before the LIMIT (a ban)' yes 822 "$(printf '%s\n%s' '822/tcp                    DENY IN     198.51.100.2' "$L_LIMIT")"
allows 'REJECT of one source on every port before the LIMIT' yes 822 "$(printf '%s\n%s' 'Anywhere                   REJECT IN   198.51.100.2' "$L_LIMIT")"
allows 'DENY of another port before the LIMIT' yes 822 "$(printf '%s\n%s' '22/tcp                     DENY IN     Anywhere' "$L_LIMIT")"
allows 'outgoing DENY before the LIMIT' yes 822 "$(printf '%s\n%s' '822/tcp                    DENY OUT    Anywhere' "$L_LIMIT")"
allows 'IPv6 DENY after the IPv4 LIMIT' yes 822 "$(printf '%s\n%s' "$L_LIMIT" '822/tcp (v6)               DENY IN     Anywhere (v6)')"
pass 'ufw_allows_port finds an incoming ALLOW or LIMIT rule for the port, the IPv6 copy, an interface, a profile or every port, and nothing else'
pass 'ufw_allows_port fails when a DENY or REJECT from any source comes first, and skips a ban of one source'

# --- ssh_login_check: each check, with fake sshd, ss, ufw and ssh-keyscan ---------------------------
test_home="$tmp/home/admin"   # not "home": the functions under test have a local of that name
mkdir -p "$test_home/.ssh"
ssh-keygen -q -t ed25519 -N '' -C admin@example.com -f "$tmp/admin-key" > /dev/null || fail 'ssh-keygen could not make a test key'
ADMIN_USER='admin'
SSH_PORT=822
getent() { [[ "$*" == 'passwd admin' ]] && printf 'admin:x:1001:1001::%s:/bin/bash\n' "$test_home"; }
id() {
    case "$*" in
        '-u admin') echo 1001 ;;
        '-Gn admin') echo 'admin sudo' ;;
        *) command id "$@" ;;
    esac
}
ssh_listen_ports() { printf '%s' "$LISTEN"; }
sshd() {
    case "$1" in
        -t) return "${SSHD_T_RC:-0}" ;;
        -T) [[ $* == *user=root* ]] && { printf 'permitrootlogin no\n'; return 0; }
            [[ -n $SSHD_T ]] && printf '%s\n' "$SSHD_T"; return "${SSHD_T_RC:-0}" ;;
    esac
}
timeout() { shift; "$@"; }
ufw_status() { [[ -n $UFW_OUT ]] && printf '%s\n' "$UFW_OUT"; }   # empty: UFW missing or off
ADMIN_IPS=''; PANEL_ACCESS=''; PANEL_IP=''   # ufw_allow_ssh then wants SSH from anywhere: a rule is needed
ssh-keyscan() {   # stdout gets the host keys after a key exchange; the banner comment goes to stderr
    [[ "$*" == "-T 10 -p $SSH_PORT 127.0.0.1" ]] || return 1
    printf '# 127.0.0.1:%s SSH-2.0-OpenSSH_10.0\n' "$SSH_PORT" >&2
    [[ $KEYSCAN -eq 1 ]] && printf '[127.0.0.1]:%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample\n' "$SSH_PORT"
    return 0
}
reset_check() {   # every check passes
    LISTEN='822 22 '; SSHD_T="$T_PREP"; SSHD_T_RC=0; KEYSCAN=1; UFW_OUT=''
    printf 'from="198.51.100.2" %s\n' "$(cat "$tmp/admin-key.pub")" > "$test_home/.ssh/authorized_keys"
}
expect_check() {   # expect_check LABEL ok|fail [TEXT in SSH_CHECK_FAILED, or in SSH_CHECK_PASSED when ok]
    local st=0
    ssh_login_check > "$tmp/check-out" 2>&1 || st=$?
    if [[ $2 == ok ]]; then
        [[ $st -eq 0 && -z $SSH_CHECK_FAILED && $SSH_CHECK_PASSED == *"${3:-}"* ]] ||
            fail "ssh_login_check $1: status $st, failed '$SSH_CHECK_FAILED', passed '$SSH_CHECK_PASSED'"
    else
        [[ $st -ne 0 && $SSH_CHECK_FAILED == *"$3"* ]] ||
            fail "ssh_login_check $1: status $st, failed '$SSH_CHECK_FAILED', want '$3'"
        local -a each=()
        local e
        mapfile -t each < <(sed 's/; /\n/g' <<<"$3")
        for e in "${each[@]}"; do
            grep -qF "login check: $e" "$tmp/check-out" || fail "ssh_login_check $1: the failed check '$e' is not shown: $(cat "$tmp/check-out")"
        done
    fi
}
reset_check
expect_check 'with everything in place' ok 'sshd listens on 822; sshd allows a key login of admin; admin has 1 SSH key(s); SSH handshake on 127.0.0.1:822'
for t in 'sshd listens on 822' 'sshd allows a key login of admin' 'admin has 1 SSH key(s)' 'SSH handshake on 127.0.0.1:822'; do
    grep -qF "login check: $t" "$tmp/check-out" || fail "ssh_login_check does not show the check '$t'"
    grep -qF "OK: login check: $t" "$LOG_FILE" || fail "ssh_login_check does not log the check '$t'"
done
reset_check; LISTEN='22 '
expect_check 'with sshd not on the new port' fail 'sshd does not listen on 822 (it listens on: 22)'
reset_check; SSHD_T="$(printf '%s\n' "$T_PREP" | grep -v '^allowusers admin$')"
expect_check 'with the admin missing from AllowUsers' fail 'sshd refuses a key login of admin: AllowUsers does not list admin'
reset_check; SSHD_T=''; SSHD_T_RC=255
expect_check 'with sshd -T failing' fail 'sshd -T could not read the configuration for admin'
[[ $SSH_CHECK_FAILED != *'SSH key'* && $SSH_CHECK_PASSED == *"admin has 1 SSH key(s) (OpenSSH's default AuthorizedKeysFile, as sshd -T failed)"* ]] ||
    fail "ssh_login_check with sshd -T failing: the keys are not counted in the default files: failed '$SSH_CHECK_FAILED', passed '$SSH_CHECK_PASSED'"
reset_check; SSHD_T=''; SSHD_T_RC=255; : > "$test_home/.ssh/authorized_keys"
expect_check 'with sshd -T failing and no key' fail "sshd -T could not read the configuration for admin; admin has no SSH key in its authorized_keys (OpenSSH's default AuthorizedKeysFile, as sshd -T failed)"
reset_check; printf '# no key yet\n' > "$test_home/.ssh/authorized_keys"
expect_check 'with no key for the admin' fail 'admin has no SSH key in its authorized_keys'
[[ $SSH_CHECK_FAILED != *AuthorizedKeysCommand* ]] || fail "ssh_login_check with no key: names an AuthorizedKeysCommand: '$SSH_CHECK_FAILED'"
reset_check; printf '# no key yet\n' > "$test_home/.ssh/authorized_keys"
SSHD_T="$(printf '%s\nauthorizedkeyscommand none\n' "$T_PREP")"
expect_check 'with no key and AuthorizedKeysCommand none' fail 'admin has no SSH key in its authorized_keys'
reset_check; printf '# no key yet\n' > "$test_home/.ssh/authorized_keys"
SSHD_T="$(printf '%s\nauthorizedkeyscommand /usr/local/bin/fetch-keys %%u\n' "$T_PREP")"
expect_check 'with keys from an AuthorizedKeysCommand' fail 'admin has no SSH key in its AuthorizedKeysFile (keys from AuthorizedKeysCommand are not checked)'
reset_check; rm -f "$test_home/.ssh/authorized_keys"; cp "$tmp/admin-key.pub" "$test_home/.ssh/authorized_keys2"
expect_check 'with the key in authorized_keys2' ok 'admin has 1 SSH key(s)'
rm -f "$test_home/.ssh/authorized_keys2"
reset_check; KEYSCAN=0
expect_check 'with no SSH handshake' fail 'no SSH handshake on 127.0.0.1:822'
reset_check; LISTEN=''; KEYSCAN=0
expect_check 'with two checks failing' fail 'sshd does not listen on 822 (it listens on: nothing); no SSH handshake on 127.0.0.1:822'
pass 'ssh_login_check logs each check and fails, naming it, when sshd is not on the new port, refuses the admin, the admin has no key or no handshake works'

# The handshake goes to 127.0.0.1, which UFW always lets in: an active UFW needs its own rule for the
# new port, or a --only ssh run after the port changed would close the old port behind it
reset_check; UFW_OUT="$(ufw_rules '822/tcp                    LIMIT IN    Anywhere')"
expect_check 'with UFW letting the new port in' ok 'UFW lets port 822 in'
reset_check; UFW_OUT="$(ufw_rules '22/tcp                     LIMIT IN    Anywhere')"
expect_check 'with UFW active and no rule for the new port' fail 'UFW is active and no ALLOW or LIMIT rule lets port 822 in, or a DENY or REJECT rule for it comes first (the firewall step adds the ALLOW or LIMIT rule)'
reset_check; UFW_OUT="$(ufw_rules "$(printf '%s\n%s' '822/tcp                    DENY IN     Anywhere' '822/tcp                    LIMIT IN    Anywhere')")"
expect_check 'with UFW denying the new port before its LIMIT rule' fail 'UFW is active and no ALLOW or LIMIT rule lets port 822 in, or a DENY or REJECT rule for it comes first'
reset_check; UFW_OUT="$(ufw_rules '' | sed 's/Default: deny (incoming)/Default: allow (incoming)/')"
expect_check 'with UFW letting every port in by default' ok 'SSH handshake on 127.0.0.1:822'
[[ $SSH_CHECK_PASSED != *UFW* ]] || fail "ssh_login_check, UFW default allow: a UFW check ran: '$SSH_CHECK_PASSED'"
reset_check; UFW_OUT="$(ufw_rules '')"; PANEL_ACCESS=cloudflared
expect_check 'with SSH only through the Cloudflare tunnel' ok 'UFW needs no rule for 822: SSH comes only through the Cloudflare tunnel, on loopback'
PANEL_ACCESS=''
reset_check
expect_check 'with UFW off' ok 'admin has 1 SSH key(s)'
[[ $SSH_CHECK_PASSED != *UFW* ]] || fail "ssh_login_check, UFW off: a UFW check ran: '$SSH_CHECK_PASSED'"
pass 'ssh_login_check fails when UFW is active and lets the new port in by no rule or denies it first, and needs none when UFW is off, lets everything in or SSH comes only through the tunnel'

# During a move of the SSH port (phase B closes the old one: SSH_OLD_PORTS), the operator's deny of the
# admin's network that comes before the new SSH rule (issue #247). ufw status verbose shows it as a DENY of
# a network, which ufw_allows_port skips (a ban looks the same), so the check passed and phase B deleted the
# temporary rule of 22, the admin's only SSH opening. The rule files show the order: the check fails, and
# the old port and its temporary rule stay. So it does for a deny of one admin address in the place of its
# SSH rule while another admin address is let in. Without a move, nothing closes: as before. Once the SSH
# rule is above the deny, it passes.
hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
write_rules() {   # write_rules FILE TUPLE...: a rule file with these tuples, laid out as ufw writes it
    local t
    {
        printf '*filter\n:ufw-user-input - [0:0]\n### RULES ###\n'
        for t in "${@:2}"; do printf '\n### tuple ### %s\n-A ufw-user-input -p tcp -j ACCEPT\n' "$t"; done
        printf '\n### END RULES ###\nCOMMIT\n'
    } > "$1"
}
T_TEMP="allow tcp 22 0.0.0.0/0 any 192.168.1.50 in comment=$(hex 'server-prep: server-prep-temp admin')"
T_DENY='deny any any 0.0.0.0/0 any 192.168.1.0/24 in'
T_NEW="allow tcp 822 0.0.0.0/0 any 192.168.1.50 in comment=$(hex 'server-prep: ssh admin')"
A_TEMP="ufw allow from 192.168.1.50 to any port 22 proto tcp comment 'server-prep: server-prep-temp admin'"
A_NEW="ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'"
S_TEMP='22/tcp                     ALLOW IN    192.168.1.50               # server-prep: server-prep-temp admin'
S_DENY='Anywhere                   DENY IN     192.168.1.0/24'
S_NEW='822/tcp                    ALLOW IN    192.168.1.50               # server-prep: ssh admin'
write_rules "$UFW_DIR/user6.rules"
ADMIN_IPS=192.168.1.50; CURRENT_SSH_PORTS='22 '
write_rules "$UFW_DIR/user.rules" "$T_TEMP" "$T_DENY" "$T_NEW"
UFW_ADDED="$(printf '%s\n' "$A_TEMP" 'ufw deny from 192.168.1.0/24' "$A_NEW")"
reset_check; UFW_OUT="$(ufw_rules "$(printf '%s\n' "$S_TEMP" "$S_DENY" "$S_NEW")")"; SSH_OLD_PORTS='22 '
expect_check 'during a move, with a deny of the admin network before the new SSH rule' fail \
    "UFW lets port 822 in, but a UFW rule the firewall step does not manage refuses SSH rules the answers ask for there: 'allow from 192.168.1.50 to any port 822 proto tcp' for IPv4 (deny from 192.168.1.0/24) (the firewall step names it and gives the commands that apply the SSH rule: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --dry-run. When that rule is there on purpose, such as no SSH over IPv6, finish the move with an interactive run of the SSH step instead: it asks you to test a login from a second terminal)"
reset_check; UFW_OUT="$(ufw_rules "$(printf '%s\n' "$S_TEMP" "$S_DENY" "$S_NEW")")"; SSH_OLD_PORTS='822 '
expect_check 'without a move, with a deny of the admin network before the SSH rule' ok 'UFW lets port 822 in'
# the old port's rules are not the new port's SSH rules (ssh* comments only): the operator's deny of the
# admin network before the temporary rule of 22 does not fail the check while the new 822 rule is let in
write_rules "$UFW_DIR/user.rules" 'deny tcp 22 0.0.0.0/0 any 192.168.1.0/24 in' "$T_TEMP" "$T_NEW"
UFW_ADDED="$(printf '%s\n' 'ufw deny from 192.168.1.0/24 to any port 22 proto tcp' "$A_TEMP" "$A_NEW")"
reset_check; SSH_OLD_PORTS='22 '
UFW_OUT="$(ufw_rules "$(printf '%s\n' '22/tcp                     DENY IN     192.168.1.0/24' "$S_TEMP" "$S_NEW")")"
expect_check 'during a move, with a deny of the admin network before the temporary rule of the old port' ok 'UFW lets port 822 in'
write_rules "$UFW_DIR/user.rules" "$T_TEMP" "$T_NEW" "$T_DENY"
UFW_ADDED="$(printf '%s\n' "$A_TEMP" "$A_NEW" 'ufw deny from 192.168.1.0/24')"
reset_check; UFW_OUT="$(ufw_rules "$(printf '%s\n' "$S_TEMP" "$S_NEW" "$S_DENY")")"; SSH_OLD_PORTS='22 '
expect_check 'during a move, with the new SSH rule above the deny of the admin network' ok 'UFW lets port 822 in'
ADMIN_IPS='192.168.1.50 203.0.113.10'
write_rules "$UFW_DIR/user.rules" "$T_TEMP" 'deny tcp 822 0.0.0.0/0 any 192.168.1.50 in' \
    "allow tcp 822 0.0.0.0/0 any 203.0.113.10 in comment=$(hex 'server-prep: ssh admin')"
UFW_ADDED="$(printf '%s\n' "$A_TEMP" 'ufw deny from 192.168.1.50 to any port 822 proto tcp' \
    "ufw allow from 203.0.113.10 to any port 822 proto tcp comment 'server-prep: ssh admin'")"
reset_check; SSH_OLD_PORTS='22 '
UFW_OUT="$(ufw_rules "$(printf '%s\n' "$S_TEMP" '822/tcp                    DENY IN     192.168.1.50' \
    '822/tcp                    ALLOW IN    203.0.113.10               # server-prep: ssh admin')")"
expect_check 'during a move, with a deny of one admin address in the place of its SSH rule' fail \
    "UFW lets port 822 in, but a UFW rule the firewall step does not manage refuses SSH rules the answers ask for there: 'allow from 192.168.1.50 to any port 822 proto tcp' (deny from 192.168.1.50 to any port 822 proto tcp) (the firewall step names it and gives the commands that apply the SSH rule: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --dry-run. When that rule is there on purpose, such as no SSH over IPv6, finish the move with an interactive run of the SSH step instead: it asks you to test a login from a second terminal)"
# a rule of the operator's with the key of the new SSH rule, for one IP version: named in the words that add
# it for that version alone, as the firewall step's warning names it
ADMIN_IPS=''
write_rules "$UFW_DIR/user.rules" "limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in comment=$(hex 'server-prep: ssh')"
write_rules "$UFW_DIR/user6.rules" 'reject tcp 822 ::/0 any ::/0 in'
UFW_ADDED="$(printf '%s\n' "ufw limit 822/tcp comment 'server-prep: ssh'" 'ufw reject 822/tcp')"
reset_check; SSH_OLD_PORTS='22 '
UFW_OUT="$(ufw_rules "$(printf '%s\n' '822/tcp                    LIMIT IN    Anywhere                   # server-prep: ssh' \
    '822/tcp (v6)               REJECT IN   Anywhere (v6)')")"
expect_check 'during a move, with a reject of the new port for IPv6 alone in the place of its SSH rule' fail \
    "UFW lets port 822 in, but a UFW rule the firewall step does not manage refuses SSH rules the answers ask for there: 'limit 822/tcp' for IPv6 (reject from ::/0 to any port 822 proto tcp) (the firewall step names it"
ADMIN_IPS=''; CURRENT_SSH_PORTS=''; SSH_OLD_PORTS=''; UFW_ADDED=''; rm -f "$UFW_DIR/user.rules" "$UFW_DIR/user6.rules"
pass 'ssh_login_check fails during a move of the SSH port when a rule of the operator refuses an SSH rule of the answers first or in its place, which ufw status verbose cannot show'

# A ListenAddress without 0.0.0.0 or 127.0.0.1: the handshake failure says why
reset_check; KEYSCAN=0; SSHD_T="$(printf '%s\nlistenaddress 192.0.2.10:822\n' "$T_PREP")"
expect_check 'with sshd on another address only' fail "no SSH handshake on 127.0.0.1:822 (sshd's ListenAddress leaves out 127.0.0.1"
reset_check; KEYSCAN=0; SSHD_T="$(printf '%s\nlistenaddress [::]:822\nlistenaddress 0.0.0.0:822\n' "$T_PREP")"
expect_check 'with sshd on every address and no handshake' fail 'no SSH handshake on 127.0.0.1:822'
[[ $SSH_CHECK_FAILED != *ListenAddress* ]] || fail "ssh_login_check, sshd on 0.0.0.0: blames ListenAddress: '$SSH_CHECK_FAILED'"
pass 'ssh_login_check names ListenAddress when sshd listens on no address 127.0.0.1 can reach'

# nokey (--yes --force went past the no-key guard): only the key check is skipped, and the skip is logged
reset_check; : > "$test_home/.ssh/authorized_keys"
skip_text='key check skipped (--force): admin has no SSH key and can log in only on the console'
st=0; ssh_login_check nokey > "$tmp/check-out" 2>&1 || st=$?
[[ $st -eq 0 && -z $SSH_CHECK_FAILED && $SSH_CHECK_SKIPPED == "$skip_text" &&
    $SSH_CHECK_PASSED == 'sshd listens on 822; sshd allows a key login of admin; SSH handshake on 127.0.0.1:822' ]] ||
    fail "ssh_login_check nokey: status $st, failed '$SSH_CHECK_FAILED', skipped '$SSH_CHECK_SKIPPED', passed '$SSH_CHECK_PASSED'"
grep -qF "login check: $skip_text" "$tmp/check-out" || fail "ssh_login_check nokey: the skip is not shown: $(cat "$tmp/check-out")"
grep -qF "WARN: login check: $skip_text" "$LOG_FILE" || fail 'ssh_login_check nokey: the skip is not logged as a warning'
reset_check; : > "$test_home/.ssh/authorized_keys"; KEYSCAN=0
st=0; ssh_login_check nokey > "$tmp/check-out" 2>&1 || st=$?
[[ $st -ne 0 && $SSH_CHECK_FAILED == 'no SSH handshake on 127.0.0.1:822' && $SSH_CHECK_SKIPPED == "$skip_text" ]] ||
    fail "ssh_login_check nokey, no handshake: status $st, failed '$SSH_CHECK_FAILED', skipped '$SSH_CHECK_SKIPPED'"
reset_check
expect_check 'without nokey' ok 'admin has 1 SSH key(s)'
[[ -z $SSH_CHECK_SKIPPED ]] || fail "ssh_login_check without nokey skipped '$SSH_CHECK_SKIPPED'"
pass 'ssh_login_check nokey skips only the key check, logs the skip, and still fails on another check'

# --- step_ssh with --yes: the check decides between phase B and the rollback -------------------------
# Fakes for everything that would reach the host. write_sshd_config records the ports it writes; the
# old port is 22, the new one 822.
BACKUP_DIR="$tmp/backup"; mkdir -p "$BACKUP_DIR"
TS=20261115_120000
CURRENT_SSH_PORTS='22 '
DRY_RUN=0; SSH_SOCKET=0
compute_root_sources() { ROOT_SOURCES=(); }
sshd_port_dropins() { :; }
sshd_ports_in() { command cat > /dev/null; }   # this host's sshd_config adds no old port: only CURRENT_SSH_PORTS
backup_file() { :; }
write_sshd_config() { printf 'write_sshd_config %s\n' "$1" >> "$tmp/calls"; changed; }
run() { printf '%s\n' "$*" >> "$tmp/calls"; }
restart_ssh() { printf 'restart_ssh\n' >> "$tmp/calls"; }
ss() { printf 'LISTEN 0 128 0.0.0.0:822 0.0.0.0:*\n'; }
sleep() { :; }
ssh_close_old_ports() { printf 'ssh_close_old_ports\n' >> "$tmp/calls"; }
real_check="$(declare -f ssh_login_check)"
ssh_login_check() {
    SSH_CHECK_PASSED='sshd listens on 822'; SSH_CHECK_FAILED=''
    [[ $CHECK_RC -eq 0 ]] || SSH_CHECK_FAILED='no SSH handshake on 127.0.0.1:822'
    return "$CHECK_RC"
}
timer="server-prep-ssh-rollback-$TS.timer"
reset_step() {
    STEP_CHANGED=0; STEP_NOTES=''; MANUAL_TODO=(); FORCE=0; CHECK_RC=0
    : > "$tmp/calls"
    printf '%s\n' "$(cat "$tmp/admin-key.pub")" > "$test_home/.ssh/authorized_keys"
}
calls() { paste -sd';' - < "$tmp/calls"; }
no_yes() {   # as in tests/sshd-ports.sh: a todo for the SSH step has a dry run first and never --yes
    local t
    for t in "${MANUAL_TODO[@]}"; do
        [[ $t == *--yes* ]] && fail "$1: a todo proposes --yes for the SSH step: $t"
        [[ $t == *'--only ssh'* && $t != *--dry-run* ]] && fail "$1: a todo runs the SSH step without a dry run first: $t"
    done
    return 0
}
# The step's report of a file sshd reads before 00-server-prep.conf (issue #204) reads sample files in
# the temporary folder, never the host's /etc/ssh: its main file has the usual Include line, with a
# path relative to that folder, since the report follows it (sshd reads such a path in /etc/ssh).
eval "$(declare -f ssh_report_overrides | sed '1s/^ssh_report_overrides/real_report_overrides/')"
mkdir -p "$tmp/ssh/sshd_config.d"
printf 'Include sshd_config.d/*.conf\n' > "$tmp/ssh/sshd_config"
ssh_report_overrides() { real_report_overrides "$tmp/ssh/sshd_config.d"; }

reset_step
st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
[[ $st -eq 0 ]] || fail "step_ssh, check passed: status $st, notes '$STEP_NOTES'"
c="$(calls)"
[[ $c == *"systemd-run --on-active=600 --unit=server-prep-ssh-rollback-$TS"* && $c == *"systemctl stop $timer"* ]] ||
    fail "step_ssh, check passed: the timer is not armed then stopped: $c"
[[ $c == *'write_sshd_config 822;'* && $c == *'ssh_close_old_ports'* ]] || fail "step_ssh, check passed: no phase B: $c"
[[ $STEP_NOTES == *'automatic login check passed (sshd listens on 822)'* && $STEP_NOTES == *'old SSH port(s) 22 closed'* ]] ||
    fail "step_ssh, check passed: notes '$STEP_NOTES'"
[[ ${#MANUAL_TODO[@]} -eq 0 ]] || fail "step_ssh, check passed: todo '${MANUAL_TODO[*]}'"
pass 'step_ssh with --yes: a passed login check runs phase B and stops the rollback timer'

reset_step; CHECK_RC=1
st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
[[ $st -eq 1 ]] || fail "step_ssh, check failed: status $st, want 1"
c="$(calls)"
[[ $c == *"systemd-run --on-active=600 --unit=server-prep-ssh-rollback-$TS"* ]] || fail "step_ssh, check failed: no timer: $c"
[[ $c == *"stop $timer"* ]] && fail "step_ssh, check failed: the timer is stopped: $c"
[[ $c == *'write_sshd_config 822;'* || $c == *ssh_close_old_ports* ]] && fail "step_ssh, check failed: phase B ran: $c"
[[ $c =~ write_sshd_config\ 22\ +822\; ]] || fail "step_ssh, check failed: phase A did not keep port 22: $c"
[[ $STEP_NOTES == *'automatic login check failed (no SSH handshake on 127.0.0.1:822): old SSH port(s) 22 and their temporary UFW rules kept'* ]] ||
    fail "step_ssh, check failed: notes '$STEP_NOTES'"
[[ ${MANUAL_TODO[*]} == *'no SSH handshake'* && ${MANUAL_TODO[*]} == *"$timer"* && ${MANUAL_TODO[*]} == *"$SSH_AGAIN --dry-run"* ]] ||
    fail "step_ssh, check failed: the todo does not say which check failed, the timer and how to finish: ${MANUAL_TODO[*]}"
no_yes 'step_ssh, check failed'
pass 'step_ssh with --yes: a failed login check keeps the old port and its UFW rules, leaves the rollback timer armed and says how to finish'

reset_step; : > "$test_home/.ssh/authorized_keys"
st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
[[ $st -eq $SKIP_RC && $STEP_NOTES == *'aborted: no SSH key for admin'* && -z $(calls) ]] ||
    fail "step_ssh, no key, --yes: status $st, notes '$STEP_NOTES', calls '$(calls)'"
grep -qF 'Continue anyway (I have console/physical access)? no (--yes keeps the default)' "$tmp/step-out" ||
    fail "step_ssh, no key, --yes: the answer is not shown: $(cat "$tmp/step-out")"
pass 'step_ssh with --yes and no admin key: the guard keeps its default (no) and the step changes nothing'

# A file read before 00-server-prep.conf, such as Dokploy's (issue #204): a run with --yes reports it
# whatever the login check gives, and the to-do of a failed check points to it, since sshd -T applies it
over_text='00-dokploy.conf is read first and sets PermitRootLogin prohibit-password'
printf 'PermitRootLogin prohibit-password\n' > "$tmp/ssh/sshd_config.d/00-dokploy.conf"
reset_step
st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
c="$(calls)"
[[ $st -eq 0 && $c == *'write_sshd_config 822;'* && $c == *ssh_close_old_ports* && $c == *"systemctl stop $timer"* ]] ||
    fail "step_ssh, file read first, check passed: status $st, calls '$c'"
grep -qF "$over_text" "$tmp/step-out" || fail "step_ssh, file read first: no warning: $(cat "$tmp/step-out")"
[[ $STEP_NOTES == *"$over_text"* && ${#MANUAL_TODO[@]} -eq 1 && ${MANUAL_TODO[0]} == *"$over_text"* ]] ||
    fail "step_ssh, file read first, check passed: notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
pass 'step_ssh with --yes and a file read first: the step names it, and a passed login check still runs phase B'

reset_step; CHECK_RC=1
st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
c="$(calls)"
[[ $st -eq 1 && $c != *ssh_close_old_ports* && $c != *"stop $timer"* ]] ||
    fail "step_ssh, file read first, check failed: status $st, calls '$c'"
[[ ${#MANUAL_TODO[@]} -eq 2 && ${MANUAL_TODO[0]} == *"$over_text"* && ${MANUAL_TODO[1]} == *'no SSH handshake'* &&
    ${MANUAL_TODO[1]} == *'sees what the other SSH to-do reports about 00-dokploy.conf'* ]] ||
    fail "step_ssh, file read first, check failed: todo '${MANUAL_TODO[*]}'"
no_yes 'step_ssh, file read first, check failed'
pass 'step_ssh with --yes and a file read first: a failed login check keeps the old port, and its to-do points to that file'

reset_step; : > "$test_home/.ssh/authorized_keys"
st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
[[ $st -eq $SKIP_RC && -z $(calls) && $STEP_NOTES == *'aborted: no SSH key for admin'* &&
    ${#MANUAL_TODO[@]} -eq 1 && ${MANUAL_TODO[0]} == *"$over_text"* ]] ||
    fail "step_ssh, file read first, no key, --yes: status $st, calls '$(calls)', notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
pass 'step_ssh with --yes, no admin key and a file read first: the step changes nothing but still names that file'
rm -f "$tmp/ssh/sshd_config.d/00-dokploy.conf"

# --yes --force goes past the guard; the real login check then skips only its key check
eval "$real_check"
run_forced() {   # run_forced: step_ssh with --yes --force, no admin key and the real login check
    reset_step; : > "$test_home/.ssh/authorized_keys"; FORCE=1
    LISTEN='822 22 '; SSHD_T="$T_PREP"; SSHD_T_RC=0; KEYSCAN="$1"
    st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
    c="$(calls)"
}
run_forced 1
[[ $st -eq 0 && $c =~ write_sshd_config\ 22\ +822\; && $c == *systemd-run* && $c == *"systemctl stop $timer"* &&
    $c == *'write_sshd_config 822;'* && $c == *ssh_close_old_ports* ]] ||
    fail "step_ssh, no key, --yes --force: status $st, calls '$c', notes '$STEP_NOTES'"
grep -qF 'Continue anyway (I have console/physical access)? yes (--force)' "$tmp/step-out" ||
    fail "step_ssh, no key, --yes --force: the forced answer is not shown: $(cat "$tmp/step-out")"
grep -qF "login check: $skip_text" "$tmp/step-out" || fail "step_ssh, no key, --yes --force: the skip is not shown: $(cat "$tmp/step-out")"
[[ $STEP_NOTES == *'WARNING: admin has no SSH key'* &&
    $STEP_NOTES == *"automatic login check passed (sshd listens on 822; sshd allows a key login of admin; SSH handshake on 127.0.0.1:822); $skip_text"* &&
    $STEP_NOTES == *'old SSH port(s) 22 closed'* ]] ||
    fail "step_ssh, no key, --yes --force: notes '$STEP_NOTES'"
[[ ${#MANUAL_TODO[@]} -eq 1 && ${MANUAL_TODO[0]} == *'admin has no SSH key (--force skipped the key check'* && ${MANUAL_TODO[0]} == *'--only users --dry-run'* ]] ||
    fail "step_ssh, no key, --yes --force: todo '${MANUAL_TODO[*]}'"
no_yes 'step_ssh, no key, --yes --force'
pass 'step_ssh with --yes --force and no admin key: the login check skips only its key check and logs it, phase B runs and the timer stops'

run_forced 0
[[ $st -eq 1 && $c =~ write_sshd_config\ 22\ +822\; && $c == *systemd-run* && $c != *"stop $timer"* &&
    $c != *'write_sshd_config 822;'* && $c != *ssh_close_old_ports* ]] ||
    fail "step_ssh, no key, no handshake, --yes --force: status $st, calls '$c'"
[[ $STEP_NOTES == *"automatic login check failed (no SSH handshake on 127.0.0.1:822); $skip_text: old SSH port(s) 22 and their temporary UFW rules kept"* ]] ||
    fail "step_ssh, no key, no handshake, --yes --force: notes '$STEP_NOTES'"
[[ ${MANUAL_TODO[*]} == *'no SSH handshake'* && ${MANUAL_TODO[*]} != *'SSH key'* ]] ||
    fail "step_ssh, no key, no handshake, --yes --force: todo '${MANUAL_TODO[*]}'"
no_yes 'step_ssh, no key, no handshake, --yes --force'
pass 'step_ssh with --yes --force and no admin key: another failed check still keeps the old port and the rollback timer'

# --yes --force with a key: nothing is skipped, the key is counted
reset_step; FORCE=1
LISTEN='822 22 '; SSHD_T="$T_PREP"; SSHD_T_RC=0; KEYSCAN=1
st=0; step_ssh > "$tmp/step-out" 2>&1 || st=$?
[[ $st -eq 0 && $STEP_NOTES == *'admin has 1 SSH key(s)'* && $STEP_NOTES != *'key check skipped'* && ${#MANUAL_TODO[@]} -eq 0 ]] ||
    fail "step_ssh, key, --yes --force: status $st, notes '$STEP_NOTES', todo '${MANUAL_TODO[*]}'"
pass 'step_ssh with --yes --force and an admin key: the login check counts the key'
FORCE=0
