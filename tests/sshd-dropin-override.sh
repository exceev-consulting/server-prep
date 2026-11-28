#!/usr/bin/env bash
# shellcheck disable=SC2034   # ADMIN_USER, SSH_PORT... are read by the sourced functions
# Tests sshd_dropin_overrides and sshd_override_text (issue #204), which the audit (ssh.dropin_override,
# ssh.root_login) and the SSH step use to find a line sshd reads before 00-server-prep.conf and keeps
# instead of server-prep's value, such as the 00-dokploy.conf that Dokploy's server Security dialog
# writes. Both scripts have their own copy: they must match. Then the cases run on sample files in a
# temporary folder: Include lines in the main file (issue #238) and in the files it includes, and a
# sshd_config.d that only root can list (issue #250). When sshd is installed, sshd -T reads the layouts
# of nested Include lines too and must keep the values the function says. Then the audit's
# ssh.dropin_override and the SSH step's report (ssh_report_overrides) on some of them. No root needed,
# nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() { printf 'not ok: %s\n' "$*"; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

if ! tmp="$(mktemp -d)" || [[ -z $tmp || ! -d $tmp ]]; then
    fail 'mktemp -d failed, no temporary directory for the sshd drop-in tests'
fi
# chmod first: a case makes a folder that cannot be listed, which rm could not empty
trap 'chmod -R u+rwx "$tmp" 2> /dev/null; rm -rf "$tmp"' EXIT

# server-audit.sh runs its checks on load, so it cannot be sourced: take the two functions only.
fns() { sed -n '/^sshd_dropin_overrides() {/,/^}/p; /^sshd_override_text() {/,/^}/p' "$1"; }
audit_fns="$(fns "$SCRIPT_DIR/server-audit.sh")"
prep_fns="$(fns "$SCRIPT_DIR/server-prep.sh")"
[[ -n $audit_fns ]] || fail 'sshd_dropin_overrides or sshd_override_text not found in server-audit.sh'
[[ $audit_fns == "$prep_fns" ]] || fail 'server-prep.sh and server-audit.sh have different copies of sshd_dropin_overrides and sshd_override_text'
pass 'server-prep.sh and server-audit.sh have the same sshd_dropin_overrides and sshd_override_text'
eval "$audit_fns"

# What the SSH step writes (sshd_prep_conf), with the panel reaching root over Tailscale and its IP
OWN='# Managed by server-prep.sh
Port 822
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitEmptyPasswords no
AuthenticationMethods publickey
UsePAM yes
X11Forwarding no
MaxAuthTries 3
LogLevel VERBOSE
AllowUsers admin root@100.64.0.0/10 root@fd7a:115c:a1e0::/48 root@192.0.2.10'
# The main file of Debian and Ubuntu: comments, then the Include, then the rest (read after the drop-ins)
MAIN='# This is the sshd server system-wide configuration file.
Include /etc/ssh/sshd_config.d/*.conf
#Port 22
KbdInteractiveAuthentication no
UsePAM yes
X11Forwarding yes
PrintMotd no
Subsystem sftp /usr/lib/openssh/sftp-server

# BEGIN server-prep root access
Match Address 100.64.0.0/10,fd7a:115c:a1e0::/48,192.0.2.10
    PermitRootLogin prohibit-password
# END server-prep root access'
# What Dokploy 0.31 writes to 00-dokploy.conf when its SSH tab is saved on a prepared server
DOKPLOY='# Managed by Dokploy
PasswordAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin prohibit-password
MaxAuthTries 3'

n=0
# The sample files name /etc/ssh as on a server. sshd_dropin_overrides reads the files that the
# Include lines name, so setup and put write the sample folder there instead: an Include line with
# a blank in its path would need quotes, hence the check.
[[ $tmp != *[[:space:]]* ]] || fail "the temporary folder '$tmp' has a blank: set TMPDIR to a folder without one"
at() { printf '%s\n' "${1//\/etc\/ssh\//"$ssh"/}"; }   # at TEXT: TEXT with /etc/ssh/ in the sample folder
setup() {   # setup: a fresh /etc/ssh copy in the temporary folder, server-prep's file and the main file
    n=$((n + 1))
    ssh="$tmp/$n/ssh"
    mkdir -p "$ssh/sshd_config.d"
    at "$MAIN" > "$ssh/sshd_config"
    printf '%s\n' "$OWN" > "$ssh/sshd_config.d/00-server-prep.conf"
}
put() { at "$2" > "$ssh/$1"; }   # put PATH-UNDER-ssh TEXT
expect() {   # expect LABEL WANT [OWN-FILE]: the phrase of sshd_override_text ("" = nothing found)
    local got
    got="$(sshd_dropin_overrides "$ssh/sshd_config.d" ${3:+"$3"} | sshd_override_text)"
    [[ $got == "$2" ]] || fail "$1: got '$got', want '$2'"
    pass "$1"
}
ends() {   # ends LABEL WANT: like expect, but the walk must end within 20 seconds (a loop must not hang it)
    local got
    got="$(timeout 20 bash -c "$audit_fns"$'\n''sshd_dropin_overrides "$1" | sshd_override_text' _ "$ssh/sshd_config.d")" ||
        fail "$1: the walk did not end (status $?)"
    [[ $got == "$2" ]] || fail "$1: got '$got', want '$2'"
    pass "$1"
}
# What sshd does with the values: it keeps the first value of most keywords, and adds up Port and AllowUsers
KEEP=': sshd keeps these values, not those of 00-server-prep.conf'
ADDS=': sshd uses these values as well as those of 00-server-prep.conf'

setup
expect 'only server-prep and the stock main file' ''

setup; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect "Dokploy's 00-dokploy.conf sorts before 00-server-prep.conf and changes PermitRootLogin" \
    "00-dokploy.conf is read first and sets PermitRootLogin prohibit-password$KEEP"
got="$(sshd_dropin_overrides "$ssh/sshd_config.d")"
[[ $got == "$ssh/sshd_config.d/00-dokploy.conf"$'\t'PermitRootLogin$'\t'prohibit-password ]] ||
    fail "the raw line is FILE<TAB>Keyword<TAB>value, got '$got'"
pass 'the raw line is FILE<TAB>Keyword<TAB>value, with the full path'

setup; put sshd_config.d/00-dokploy.conf '# Managed by Dokploy
PasswordAuthentication yes
ChallengeResponseAuthentication yes
PermitRootLogin prohibit-password
MaxAuthTries 6'
expect 'every setting Dokploy changes is named, in file order (ChallengeResponseAuthentication is the old name of KbdInteractiveAuthentication)' \
    "00-dokploy.conf is read first and sets PasswordAuthentication yes, ChallengeResponseAuthentication yes, PermitRootLogin prohibit-password, MaxAuthTries 6$KEEP"

setup; put sshd_config.d/50-cloud-init.conf 'PasswordAuthentication yes
PermitRootLogin yes'
expect 'a drop-in that sorts after 00-server-prep.conf changes nothing (sshd keeps the first value)' ''

setup; put sshd_config.d/00-Zed.conf 'PermitRootLogin yes'
expect 'byte order, whatever the locale: 00-Zed.conf sorts before 00-server-prep.conf' \
    "00-Zed.conf is read first and sets PermitRootLogin yes$KEEP"

setup; put sshd_config.d/00-a.conf 'PermitRootLogin no'; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect "an earlier file with server-prep's own value wins over Dokploy's: nothing changes" ''

setup; put sshd_config.d/00-dokploy.conf 'permitrootlogin=No
PasswordAuthentication   NO
MaxAuthTries = 3
#PermitRootLogin yes
   # PasswordAuthentication yes'
expect "the same values in another case or with '=', and comments, change nothing" ''

setup; put sshd_config.d/00-a.conf "PermitRootLogin yes"$'\r'"
MaxAuthTries 3 # a comment"
expect 'a CRLF line end and a trailing comment are not part of the value' "00-a.conf is read first and sets PermitRootLogin yes$KEEP"

setup; put sshd_config.d/00-a.conf 'X11Forwarding yes
PrintMotd yes
UsePAM no'
expect 'keywords server-prep does not check are left out' ''

setup; put sshd_config.d/00-a.conf 'Match Address 192.0.2.0/24
    PermitRootLogin yes
    PasswordAuthentication yes'
expect 'lines after a Match are conditional, not global' ''
put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect "a Match ends with its file: the next drop-in starts global, so Dokploy's lines count" \
    "00-dokploy.conf is read first and sets PermitRootLogin prohibit-password$KEEP"
setup; put sshd_config.d/00-a.conf 'Match User deploy
    PasswordAuthentication yes
Match all
PermitRootLogin yes'
expect "the lines after 'Match all' count: sshd applies them to every connection" "00-a.conf is read first and sets PermitRootLogin yes$KEEP"

setup; put sshd_config.d/00-a.conf 'Port 822
Port 2222
AllowUsers admin
AllowUsers deploy'
expect "Port and AllowUsers add up: only the values server-prep does not set count, and server-prep's still apply" \
    "00-a.conf is read first and adds Port 2222, AllowUsers deploy$ADDS"

setup; put sshd_config.d/00-ops.conf 'AllowUsers deploy'
expect "AllowUsers alone: sshd allows deploy too, server-prep's users stay allowed" \
    "00-ops.conf is read first and adds AllowUsers deploy$ADDS"

setup; put sshd_config.d/00-a.conf 'AllowUsers deploy
PermitRootLogin yes'
expect 'a value set and a value added: each one said as it is' \
    '00-a.conf is read first and sets PermitRootLogin yes and adds AllowUsers deploy: sshd keeps the values set instead of those of 00-server-prep.conf, and uses the values added along with them'

setup; put sshd_config.d/00-a.conf 'AuthenticationMethods any'
expect 'AuthenticationMethods any instead of publickey' "00-a.conf is read first and sets AuthenticationMethods any$KEEP"

setup; put sshd_config "# the main file
PermitRootLogin yes
Include /etc/ssh/sshd_config.d/*.conf
PasswordAuthentication yes"
expect 'in the main file, the lines before the Include count, the ones after it do not' \
    "sshd_config sets PermitRootLogin yes before its Include line$KEEP"

setup; put sshd_config "PermitRootLogin yes
Include /etc/ssh/sshd_config.d/*.conf"; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect 'the main file comes first, then the drop-ins, each file once' \
    "sshd_config sets PermitRootLogin yes before its Include line$KEEP"
put sshd_config.d/00-dokploy.conf "${DOKPLOY/MaxAuthTries 3/MaxAuthTries 9}"
expect 'two files: one phrase each, joined with "; "' \
    "sshd_config sets PermitRootLogin yes before its Include line; 00-dokploy.conf is read first and sets MaxAuthTries 9$KEEP"

NOINC='sshd_config has no Include line for 00-server-prep.conf: sshd reads none of the settings in 00-server-prep.conf'
setup; put sshd_config 'PermitRootLogin yes
PasswordAuthentication yes'; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect 'a main file without an Include: sshd reads no drop-in, so that is all there is to say' "$NOINC"
got="$(sshd_dropin_overrides "$ssh/sshd_config.d")"
[[ $got == "$ssh/sshd_config"$'\t'Include$'\t' ]] || fail "no Include: the raw line is MAIN<TAB>Include<TAB>, got '$got'"
pass 'no Include: the raw line is MAIN<TAB>Include<TAB>, and no line of the main file or of a drop-in'
setup; : > "$ssh/sshd_config"
expect 'an empty main file has no Include either' "$NOINC"
setup; put sshd_config 'Include sshd_config.d/*.conf'
expect 'an Include with a path relative to /etc/ssh counts' ''

setup; rm "$ssh/sshd_config.d/00-server-prep.conf"; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect 'no 00-server-prep.conf: nothing to compare with' ''
printf '%s\n' "$OWN" > "$tmp/own.conf"
expect "OWN as an argument (the step's text, before its first write): the drop-ins that would sort first count" \
    "00-dokploy.conf is read first and sets PermitRootLogin prohibit-password$KEEP" "$tmp/own.conf"

setup; ln -s 00-server-prep.conf "$ssh/sshd_config.d/00-link.conf"
expect "a link to server-prep's own file changes nothing" ''

# --- Include lines that name files (issue #238): sshd reads them where they stand ------------------
raw() {   # raw LABEL WANT [OWN-FILE]: the lines of sshd_dropin_overrides, paths from the sample folder
    local got
    got="$(sshd_dropin_overrides "$ssh/sshd_config.d" ${3:+"$3"})"
    got="${got//"$ssh/"/}"
    [[ $got == "$2" ]] || fail "$1: got '$got', want '$2'"
    pass "$1"
}
T=$'\t'
CLOUD='Include /etc/ssh/sshd_config.d/50-cloud-init.conf'
GLOB='Include /etc/ssh/sshd_config.d/*.conf'

setup; put sshd_config "# a hand-made main file
$CLOUD
PermitRootLogin yes
$GLOB"; put sshd_config.d/50-cloud-init.conf 'PasswordAuthentication yes'
expect 'a selective Include: the file it names, then the next lines of the main file, are read before 00-server-prep.conf' \
    "50-cloud-init.conf is read first and sets PasswordAuthentication yes; sshd_config sets PermitRootLogin yes before its Include line$KEEP"
raw 'the lines come in the order sshd reads them' \
    "sshd_config.d/50-cloud-init.conf${T}PasswordAuthentication${T}yes
sshd_config${T}PermitRootLogin${T}yes"
put sshd_config "MaxAuthTries 6
$CLOUD
PermitRootLogin yes
$GLOB"
raw 'a line of the main file before the selective Include comes first' \
    "sshd_config${T}MaxAuthTries${T}6
sshd_config.d/50-cloud-init.conf${T}PasswordAuthentication${T}yes
sshd_config${T}PermitRootLogin${T}yes"

setup; put sshd_config "Include /etc/ssh/sshd_config.d/00-a.conf
$GLOB"; put sshd_config.d/00-a.conf 'AllowUsers deploy
MaxAuthTries 6'
raw 'a file read twice, by its name then by the glob, counts once' \
    "sshd_config.d/00-a.conf${T}AllowUsers${T}deploy
sshd_config.d/00-a.conf${T}MaxAuthTries${T}6"
put sshd_config "Include /etc/ssh/sshd_config.d/00-a.conf
Include /etc/ssh/sshd_config.d/./*.conf"
raw 'a file read twice under two paths (/./ in one) counts once, under the first' \
    "sshd_config.d/00-a.conf${T}AllowUsers${T}deploy
sshd_config.d/00-a.conf${T}MaxAuthTries${T}6"
put sshd_config "$GLOB"; ln -s 00-a.conf "$ssh/sshd_config.d/00-b.conf"
raw 'a link to a drop-in read already counts once' \
    "sshd_config.d/00-a.conf${T}AllowUsers${T}deploy
sshd_config.d/00-a.conf${T}MaxAuthTries${T}6"

setup; put sshd_config "PasswordAuthentication yes
Include /etc/ssh/sshd_config.d/00-server-prep.conf
PermitRootLogin yes
$GLOB"; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect 'an Include of 00-server-prep.conf by name: what comes after it is read after it' \
    "sshd_config sets PasswordAuthentication yes before its Include line$KEEP"

setup; put sshd_config "Include extra.conf
$GLOB"; put extra.conf 'MaxAuthTries 6'
expect 'a file outside sshd_config.d, by a path relative to /etc/ssh, read before the glob: named by its full path' \
    "$ssh/extra.conf is read first and sets MaxAuthTries 6$KEEP"
raw 'its line names its path' "extra.conf${T}MaxAuthTries${T}6"
put sshd_config 'Include = "my extra.conf" /etc/ssh/sshd_config.d/*.conf # cloud images and panels'
put 'my extra.conf' 'MaxAuthTries 6'
expect "two patterns on one Include line, one in quotes with a blank, an '=' and a comment: read in turn" \
    "$ssh/my extra.conf is read first and sets MaxAuthTries 6$KEEP"
put sshd_config 'include my\ extra.conf sshd_config.d/*.conf'
expect 'a blank escaped with \ and the keyword in lower case' "$ssh/my extra.conf is read first and sets MaxAuthTries 6$KEEP"
put sshd_config 'Include /etc/ssh/my\ extra.conf # /etc/ssh/sshd_config.d/*.conf'
expect 'a word that starts with # starts a comment: the glob after it is not read' "$NOINC"
setup; mkdir "$ssh/a" "$ssh/b"; put sshd_config "Include a/x.conf b/x.conf
$GLOB"; put a/x.conf 'MaxAuthTries 6'; put b/x.conf 'PermitRootLogin yes'
expect 'two files with one name in two folders: each is named by its path' \
    "$ssh/a/x.conf is read first and sets MaxAuthTries 6; $ssh/b/x.conf is read first and sets PermitRootLogin yes$KEEP"

setup; put sshd_config "$CLOUD
PermitRootLogin yes"; put sshd_config.d/50-cloud-init.conf 'PasswordAuthentication yes'
expect 'a selective Include and no glob: sshd reads 50-cloud-init.conf, never 00-server-prep.conf' "$NOINC"
raw 'then the raw line is MAIN<TAB>Include<TAB> alone' "sshd_config${T}Include${T}"
setup; put sshd_config 'Include /etc/ssh/sshd_config.d/5*.conf'
expect 'a glob that does not match 00-server-prep.conf does not reach it either' "$NOINC"

setup; put sshd_config 'Include sshd_config.d/*.conf'; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect 'a relative glob reads the drop-ins too' "00-dokploy.conf is read first and sets PermitRootLogin prohibit-password$KEEP"
setup; put sshd_config 'Include /etc/ssh//sshd_config.d/./*.conf'; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect 'the folder of a pattern is compared as a folder, not as text' \
    "00-dokploy.conf is read first and sets PermitRootLogin prohibit-password$KEEP"

setup; rm "$ssh/sshd_config"; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
expect 'no main file to read: the stock Include of sshd_config.d/*.conf is assumed' \
    "00-dokploy.conf is read first and sets PermitRootLogin prohibit-password$KEEP"

setup; put sshd_config "Include extra.conf
MaxAuthTries 6
$GLOB"; put extra.conf 'Match User deploy
    PermitRootLogin yes'
expect 'a Match in an included file ends with it: the main file goes on with global lines' \
    "sshd_config sets MaxAuthTries 6 before its Include line$KEEP"

# An Include inside a Match block: sshd reads its files for that Match only (sshd -T -C user=git)
setup; put sshd_config "Match User git
    Include /etc/ssh/git.conf
    PermitRootLogin yes
Match all
$GLOB"; put git.conf 'PasswordAuthentication yes'
expect 'an Include in a Match block is conditional, like the lines around it' ''
put sshd_config "Match User git
    Include /etc/ssh/sshd_config.d/00-a.conf
Match all
$GLOB"; put sshd_config.d/00-a.conf 'MaxAuthTries 6'
expect 'a file read in a Match block, then by the glob: the second read is global and counts' \
    "00-a.conf is read first and sets MaxAuthTries 6$KEEP"
setup; put sshd_config "Match all
Include extra.conf
PermitRootLogin yes
$GLOB"; put extra.conf 'PasswordAuthentication yes'
expect "an Include and a line after 'Match all' count" \
    "$ssh/extra.conf is read first and sets PasswordAuthentication yes; sshd_config sets PermitRootLogin yes before its Include line$KEEP"

setup; put sshd_config.d/00-a.conf 'Include /etc/ssh/sshd_config.d/00-a.conf
MaxAuthTries 6'
ends 'a drop-in that includes itself counts once (sshd refuses such a loop), then the glob goes on' \
    "00-a.conf is read first and sets MaxAuthTries 6$KEEP"

# No 00-server-prep.conf yet: the SSH step passes the text it is about to write (OWN)
setup; rm "$ssh/sshd_config.d/00-server-prep.conf"; put sshd_config "MaxAuthTries 6
Include /etc/ssh/sshd_config.d/00-server-prep.conf
PermitRootLogin yes
$GLOB"
expect 'no 00-server-prep.conf yet and an Include of it by name: sshd will read it there' \
    "sshd_config sets MaxAuthTries 6 before its Include line$KEEP" "$tmp/own.conf"
put sshd_config "$CLOUD
PermitRootLogin yes
$GLOB"; put sshd_config.d/50-cloud-init.conf 'PasswordAuthentication yes'
expect "no 00-server-prep.conf yet and the issue's layout: the glob reaches it at its place" \
    "50-cloud-init.conf is read first and sets PasswordAuthentication yes; sshd_config sets PermitRootLogin yes before its Include line$KEEP" \
    "$tmp/own.conf"
put sshd_config "$CLOUD
PermitRootLogin yes"
expect 'no 00-server-prep.conf yet and no pattern that matches it' "$NOINC" "$tmp/own.conf"

# --- Include lines inside included files (issue #250): sshd reads them where they stand too ---------
# sshd itself, when it is installed: sshd -T runs without root with a host key of its own (-h). On a
# layout with absolute patterns only (sshd looks for a relative one in the real /etc/ssh), it must keep
# the value the function says for each setting that server-prep checks, else the one of OWN.
SSHD=""
if [[ -x /usr/sbin/sshd ]] && command -v ssh-keygen > /dev/null &&
    ssh-keygen -q -t ed25519 -N '' -f "$tmp/host_key" > /dev/null 2>&1 &&
    setup && /usr/sbin/sshd -T -f "$ssh/sshd_config" -h "$tmp/host_key" > /dev/null 2>&1; then
    SSHD=/usr/sbin/sshd
fi
sshd_agrees() {   # sshd_agrees LABEL: sshd -T keeps the values that the function says
    local over sv k want got
    if [[ -z $SSHD ]]; then printf 'skip: sshd -T on %s (no sshd that runs without root here)\n' "$1"; return; fi
    over="$(sshd_dropin_overrides "$ssh/sshd_config.d")"
    sv="$("$SSHD" -T -f "$ssh/sshd_config" -h "$tmp/host_key" 2>&1)" || fail "$1: sshd -T rejects the layout: $sv"
    for k in permitrootlogin passwordauthentication kbdinteractiveauthentication authenticationmethods maxauthtries port; do
        if [[ $k == port ]]; then   # Port adds up
            want="$({ awk '$1 == "Port" { print $2 }' <<<"$OWN"; awk -F'\t' 'tolower($2) == "port" { print $3 }' <<<"$over"; } | sort -un | paste -sd' ')"
            got="$(awk '$1 == "port" { print $2 }' <<<"$sv" | sort -un | paste -sd' ')"
        else
            want="$(awk -F'\t' -v k="$k" 'tolower($2) == k { print tolower($3); exit }' <<<"$over")"
            [[ -n $want ]] || want="$(awk -v k="$k" 'tolower($1) == k { print tolower($2); exit }' <<<"$OWN")"
            got="$(awk -v k="$k" '$1 == k { print $2; exit }' <<<"$sv")"
        fi
        # an older sshd may not print a keyword; without-password is the old name of prohibit-password
        [[ -z $got || ${got/without-password/prohibit-password} == "$want" ]] || fail "$1: sshd -T keeps $k $got, the function says $want"
    done
    pass "$1: sshd -T keeps the same values"
}

setup; mkdir "$ssh/extra"; put sshd_config.d/00-a.conf 'Include /etc/ssh/extra/*.conf'; put extra/root.conf 'PermitRootLogin yes'
expect 'an Include inside a drop-in: sshd reads its files there, before 00-server-prep.conf' \
    "$ssh/extra/root.conf is read first and sets PermitRootLogin yes$KEEP"
raw 'its line names the file that the Include reads' "extra/root.conf${T}PermitRootLogin${T}yes"
sshd_agrees 'an Include inside a drop-in'

setup; put sshd_config.d/00-a.conf 'Include /etc/ssh/sshd_config.d/50-cloud-init.conf'; put sshd_config.d/50-cloud-init.conf 'PasswordAuthentication yes
Port 2222'
expect 'a drop-in that sorts after 00-server-prep.conf counts when an earlier drop-in includes it, and only once' \
    '50-cloud-init.conf is read first and sets PasswordAuthentication yes and adds Port 2222: sshd keeps the values set instead of those of 00-server-prep.conf, and uses the values added along with them'
sshd_agrees 'a drop-in that an earlier drop-in includes'

setup; mkdir "$ssh/extra"; put sshd_config.d/00-a.conf 'Include /etc/ssh/extra/x.conf
PermitRootLogin yes'; put extra/x.conf 'MaxAuthTries 6
Match User deploy
    PasswordAuthentication yes'
raw 'the lines of the included file come first, and its Match block ends with it' \
    "extra/x.conf${T}MaxAuthTries${T}6
sshd_config.d/00-a.conf${T}PermitRootLogin${T}yes"
sshd_agrees 'a Match block in a nested file'

setup; put sshd_config.d/00-a.conf 'MaxAuthTries 6
Include /etc/ssh/sshd_config.d/00-server-prep.conf
PermitRootLogin yes'
expect 'an Include of 00-server-prep.conf by name inside a drop-in: what follows it is read after it' \
    "00-a.conf is read first and sets MaxAuthTries 6$KEEP"
sshd_agrees 'an Include of 00-server-prep.conf inside a drop-in'
mkdir "$ssh/extra"; put sshd_config.d/00-a.conf 'Include /etc/ssh/extra/x.conf
PermitRootLogin yes'; put extra/x.conf 'MaxAuthTries 6
Include /etc/ssh/sshd_config.d/00-server-prep.conf'
expect 'two levels down, the walk ends there too' "$ssh/extra/x.conf is read first and sets MaxAuthTries 6$KEEP"
sshd_agrees 'an Include of 00-server-prep.conf two levels down'
rm "$ssh/sshd_config.d/00-server-prep.conf"
expect 'no 00-server-prep.conf yet: an Include of it by name in a nested file reaches it there' \
    "$ssh/extra/x.conf is read first and sets MaxAuthTries 6$KEEP" "$tmp/own.conf"

setup; mkdir "$ssh/extra"; put sshd_config.d/00-a.conf 'Match User git
    Include /etc/ssh/extra/git.conf
Match all
Include /etc/ssh/extra/all.conf'; put extra/git.conf 'PasswordAuthentication yes'; put extra/all.conf 'MaxAuthTries 6'
expect "inside a drop-in, an Include in a Match block is conditional, and one after 'Match all' counts" \
    "$ssh/extra/all.conf is read first and sets MaxAuthTries 6$KEEP"
sshd_agrees 'Include lines in and after a Match block of a drop-in'
setup; mkdir "$ssh/extra"; put sshd_config "Match User git
    Include /etc/ssh/extra/r.conf
Match all
$GLOB"; put sshd_config.d/00-a.conf 'Include /etc/ssh/extra/r.conf'; put extra/r.conf 'PermitRootLogin yes'
expect 'a file read in a Match block of the main file, then by an Include in a drop-in: the second read is global and counts' \
    "$ssh/extra/r.conf is read first and sets PermitRootLogin yes$KEEP"
sshd_agrees 'a file read in a Match block, then by a nested Include'

# sshd refuses an Include loop and a 17th Include level below the main file ("Too many recursive
# configuration includes"): the walk reads each file once and stops at sshd's 16 levels, so it ends.
setup; mkdir "$ssh/extra"; put sshd_config.d/00-a.conf 'Include /etc/ssh/extra/b.conf'; put extra/b.conf 'Include /etc/ssh/sshd_config.d/00-a.conf
PermitRootLogin yes'
ends 'a loop of two files: each one counts once and the walk ends' "$ssh/extra/b.conf is read first and sets PermitRootLogin yes$KEEP"
put extra/b.conf 'Include /etc/ssh/extra/b.conf
PermitRootLogin yes'
ends 'a nested file that includes itself counts once' "$ssh/extra/b.conf is read first and sets PermitRootLogin yes$KEEP"
setup; mkdir "$ssh/extra"; put sshd_config.d/00-a.conf 'Include /etc/ssh/extra/2.conf'   # 00-a.conf is level 1
for ((i = 2; i < 16; i++)); do put "extra/$i.conf" "Include /etc/ssh/extra/$((i + 1)).conf"; done
put extra/16.conf 'MaxAuthTries 6'
expect 'a file 16 Include levels below the main file is read, as sshd reads it' "$ssh/extra/16.conf is read first and sets MaxAuthTries 6$KEEP"
sshd_agrees '16 Include levels'
put extra/16.conf 'MaxAuthTries 6
Include /etc/ssh/extra/17.conf'; put extra/17.conf 'PermitRootLogin yes'
ends 'a 17th level is not read, and the walk goes on to 00-server-prep.conf' "$ssh/extra/16.conf is read first and sets MaxAuthTries 6$KEEP"

setup; mkdir "$ssh/extra" "$ssh/sshd_config.d/extra"; put sshd_config.d/00-a.conf 'Include extra/r.conf'
put extra/r.conf 'PermitRootLogin yes'; put sshd_config.d/extra/r.conf 'MaxAuthTries 6'
expect "a relative pattern inside a drop-in is in /etc/ssh, as in the main file, not in the drop-in's folder" \
    "$ssh/extra/r.conf is read first and sets PermitRootLogin yes$KEEP"

# --- the audit's ssh.dropin_override and ssh.root_login's ROOT_BY: their lines of server-audit.sh ----
audit_ssh="$(sed -n '/^    SSH_OVR=""$/,/^    ROOT_BY_MSG=/p; /^    # sshd keeps the first value it reads: a file read before/,/^    fi$/p' "$SCRIPT_DIR/server-audit.sh")"
[[ $audit_ssh == *'SSH_OVR=""'*ROOT_BY_MSG=*ssh.dropin_override*'    fi' ]] || fail 'the lines of ssh.dropin_override not found in server-audit.sh'
result() { printf '%s %s|%s\n' "$1" "$2" "$4"; }   # result ID STATUS TITLE MESSAGE [FIX], as in the audit
need_root_note() { [[ $IS_ROOT -eq 1 ]] || echo " (run as root for an exact result)"; }
audit_says() {   # audit_says LABEL WANT-RESULT WANT-ROOT_BY: those lines run on the sample folder
    local IS_ROOT=0 SSH_OVR ROOT_BY ROOT_BY_MSG ovr_files got etc=/etc/ssh
    [[ $(id -u) -ne 0 ]] || IS_ROOT=1
    got="$(eval "${audit_ssh//\/etc\/ssh\//"$ssh"/}"; printf 'ROOT_BY=%s\n' "$ROOT_BY")"
    got="${got//"$ssh"/$etc}"
    [[ $got == "$2"$'\n'"ROOT_BY=$3" ]] || fail "$1: got '$got', want '$2', ROOT_BY=$3"
    pass "$1"
}
setup; mkdir "$ssh/extra"; put sshd_config.d/00-a.conf 'Include /etc/ssh/extra/*.conf'; put extra/root.conf 'PermitRootLogin yes'
audit_says 'the audit warns about a nested Include, and ssh.root_login names its file by its path' \
    "ssh.dropin_override WARN|/etc/ssh/extra/root.conf is read first and sets PermitRootLogin yes$KEEP" /etc/ssh/extra/root.conf

# --- a sshd_config.d that only root can list (mode 0711; 0311 on a folder this test owns) -----------
if [[ $(id -u) -eq 0 ]]; then
    printf 'skip: a sshd_config.d that only root can list (root can list any folder)\n'
else
    setup; put sshd_config.d/00-dokploy.conf "$DOKPLOY"; put sshd_config "PermitRootLogin yes
$GLOB"; chmod 0311 "$ssh/sshd_config.d"
    [[ ! -r $ssh/sshd_config.d ]] || fail 'a folder of mode 0311 can still be listed here'
    expect "a sshd_config.d that cannot be listed: the glob still reaches 00-server-prep.conf, so no 'no Include line'" \
        "sshd_config sets PermitRootLogin yes before its Include line$KEEP"
    audit_says 'the audit says it cannot list the drop-ins (INFO), and ssh.root_login names no file' \
        'ssh.dropin_override INFO|Cannot list the files in /etc/ssh/sshd_config.d, so a drop-in read before 00-server-prep.conf cannot be seen (run as root for an exact result)' ''
    # mode 0700 seen by another user (0200 here): 00-server-prep.conf cannot be seen either, so whether
    # the SSH step ran cannot be told, and the audit must not say it has not run
    chmod 0200 "$ssh/sshd_config.d"
    [[ ! -e $ssh/sshd_config.d/00-server-prep.conf ]] || fail 'a file in a folder of mode 0200 can still be seen here'
    audit_says 'a sshd_config.d that cannot even be opened: the same INFO, not "has not run here"' \
        'ssh.dropin_override INFO|Cannot list the files in /etc/ssh/sshd_config.d, so a drop-in read before 00-server-prep.conf cannot be seen (run as root for an exact result)' ''
    chmod 0755 "$ssh/sshd_config.d"
fi

# --- the SSH step's report: a warning, a note and a to-do that name the file ------------------------
# Load the real functions without starting a run (see tests/exit-status.sh).
# shellcheck disable=SC1091
. "$SCRIPT_DIR/server-prep.sh" --yes
LOG_FILE=/dev/null ADMIN_USER=admin SSH_PORT=822 PANEL_PUBKEY="ssh-ed25519 AAAA panel" PANEL_ACCESS=tailscale,public PANEL_IP=192.0.2.10
compute_root_sources
setup; put sshd_config.d/00-dokploy.conf "$DOKPLOY"
STEP_NOTES="" MANUAL_TODO=()
ssh_report_overrides "$ssh/sshd_config.d" > "$tmp/warn.out" 2>&1 || fail 'ssh_report_overrides finds nothing with 00-dokploy.conf'
grep -qF '00-dokploy.conf is read first and sets PermitRootLogin prohibit-password' "$tmp/warn.out" ||
    fail "ssh_report_overrides prints no warning naming 00-dokploy.conf: $(cat "$tmp/warn.out")"
[[ $STEP_NOTES == *'00-dokploy.conf is read first and sets PermitRootLogin prohibit-password'* ]] ||
    fail "the step's note does not name 00-dokploy.conf: $STEP_NOTES"
[[ ${#MANUAL_TODO[@]} -eq 1 && ${MANUAL_TODO[0]} == *00-dokploy.conf*'sudo sshd -t'* ]] ||
    fail "the step's to-do does not name 00-dokploy.conf and the sshd -t check: ${MANUAL_TODO[*]}"
[[ $SSH_OVERRIDE_FILES == 00-dokploy.conf ]] || fail "SSH_OVERRIDE_FILES is '$SSH_OVERRIDE_FILES', want 00-dokploy.conf"
pass "the SSH step warns, notes and adds a to-do naming 00-dokploy.conf, compared with the text it writes (sshd_prep_conf)"
[[ ${MANUAL_TODO[0]} != *"Dokploy's server Security dialog"* ]] ||
    fail "PANEL=${PANEL}: the to-do names Dokploy's dialog on another panel: ${MANUAL_TODO[0]}"
STEP_NOTES="" MANUAL_TODO=()
PANEL=dokploy ssh_report_overrides "$ssh/sshd_config.d" > /dev/null 2>&1
[[ ${MANUAL_TODO[0]:-} == *"Dokploy's server Security dialog writes 00-dokploy.conf"* ]] ||
    fail "PANEL=dokploy: the to-do does not say which Dokploy dialog writes 00-dokploy.conf: ${MANUAL_TODO[*]}"
pass "the to-do names Dokploy's Security dialog only when the panel is Dokploy"
# SSH_OVERRIDE_FILES, for the to-do of a failed login check of --yes: each file once, in sshd's read order
setup; put sshd_config.d/00-dokploy.conf "$DOKPLOY"; put sshd_config.d/00-a.conf $'MaxAuthTries 6\nAllowUsers deploy'
ssh_report_overrides "$ssh/sshd_config.d" > /dev/null 2>&1
[[ $SSH_OVERRIDE_FILES == '00-a.conf, 00-dokploy.conf' ]] ||
    fail "two files read first: SSH_OVERRIDE_FILES is '$SSH_OVERRIDE_FILES', want '00-a.conf, 00-dokploy.conf'"
pass 'SSH_OVERRIDE_FILES names each file read first once, in the order sshd reads them'
setup
STEP_NOTES="" MANUAL_TODO=()
if ssh_report_overrides "$ssh/sshd_config.d" > /dev/null 2>&1 || [[ -n $STEP_NOTES || ${#MANUAL_TODO[@]} -gt 0 || -n $SSH_OVERRIDE_FILES ]]; then
    fail "ssh_report_overrides reports something without another file: $STEP_NOTES ${MANUAL_TODO[*]} files '$SSH_OVERRIDE_FILES'"
fi
pass 'the SSH step says nothing when no file is read first'
setup; put sshd_config.d/00-a.conf 'Port 22'
STEP_NOTES="" MANUAL_TODO=()
if ssh_report_overrides "$ssh/sshd_config.d" > /dev/null 2>&1 || [[ -n $STEP_NOTES || ${#MANUAL_TODO[@]} -gt 0 ]]; then
    fail "ssh_report_overrides reports a Port line, which the step comments out itself: $STEP_NOTES ${MANUAL_TODO[*]}"
fi
expect 'the audit still counts that Port line' "00-a.conf is read first and adds Port 22$ADDS"
put sshd_config "Port 22
$GLOB"; rm "$ssh/sshd_config.d/00-a.conf"
if ssh_report_overrides "$ssh/sshd_config.d" > /dev/null 2>&1 || [[ -n $STEP_NOTES || ${#MANUAL_TODO[@]} -gt 0 ]]; then
    fail "ssh_report_overrides reports a Port line of the main file, which the step comments out itself: $STEP_NOTES ${MANUAL_TODO[*]}"
fi
pass 'the SSH step leaves out the Port lines of the main file and of sshd_config.d/*.conf, which write_sshd_config comments out itself'
setup; put sshd_config "Include extra.conf
$GLOB"; put extra.conf 'Port 22'
STEP_NOTES="" MANUAL_TODO=()
ssh_report_overrides "$ssh/sshd_config.d" > /dev/null 2>&1 || fail 'ssh_report_overrides leaves out the Port line of a file that an Include names, which the step does not edit'
[[ ${#MANUAL_TODO[@]} -eq 1 && ${MANUAL_TODO[0]} == *"$ssh/extra.conf is read first and adds Port 22"* ]] ||
    fail "the to-do does not name that file by its path: ${MANUAL_TODO[*]}"
[[ $SSH_OVERRIDE_FILES == "$ssh/extra.conf" ]] || fail "SSH_OVERRIDE_FILES is '$SSH_OVERRIDE_FILES', want '$ssh/extra.conf'"
pass 'the SSH step reports the Port line of a file that an Include names, by its path: the step does not edit that file'
setup; put sshd_config 'PermitRootLogin no'
STEP_NOTES="" MANUAL_TODO=()
ssh_report_overrides "$ssh/sshd_config.d" > /dev/null 2>&1 || fail 'ssh_report_overrides says nothing about a main file without an Include'
[[ ${#MANUAL_TODO[@]} -eq 1 && ${MANUAL_TODO[0]} == *'no Include line'*"'Include /etc/ssh/sshd_config.d/*.conf'"*'sudo sshd -t'* ]] ||
    fail "no Include: the step's to-do does not say to add the Include line: ${MANUAL_TODO[*]}"
[[ $SSH_OVERRIDE_FILES == sshd_config ]] || fail "no Include: SSH_OVERRIDE_FILES is '$SSH_OVERRIDE_FILES', want sshd_config"
pass 'no Include: the SSH step says sshd reads none of the drop-ins and to add the Include line'

printf 'ok: all sshd drop-in override cases\n'
