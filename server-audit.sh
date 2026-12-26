#!/usr/bin/env bash
# =============================================================================
# server-audit.sh - Security & deploy-panel readiness audit for Debian/Ubuntu servers (VPS or dedicated)
#
# Reworked from "VPS Security Audit Tool" v0.2.0 (https://github.com/nuver-labs/vps-audit),
# Copyright (c) 2024 Israel Abebe Kokiso, MIT License - see THIRD_PARTY_NOTICES.md.
# Main differences with the original:
#   - SSH checks use sshd's *effective* config (sshd -T), so drop-ins and
#     Match blocks (e.g. root allowed only from the panel / tunnel) are understood
#   - Port exposure looks at the bind address AND the firewall, instead of
#     counting every listening socket (localhost-only ports are not "public")
#   - Detects the Docker-bypasses-UFW problem
#   - Separates security updates from regular updates
#   - New checks: CrowdSec, fail2ban jail, kernel (sysctl) settings, AppArmor, auditd,
#     rkhunter, AIDE, UID 0 accounts, empty passwords, world-writable /etc
#     files, Docker hygiene, and a panel-readiness section (Coolify, Dokploy...)
#   - Outputs: console, text report, Markdown (--md), JSON (--json, format in docs/json-output.md), TSV (--tsv)
#
# Usage: sudo ./server-audit.sh [options]      (./server-audit.sh --help)
# Exit code: 0 = no FAIL, 1 = at least one FAIL, 2 = usage error
# =============================================================================

set -u   # no pipefail: "cmd | grep -q" would report SIGPIPE as failure

# Read every command's output in English, whatever language the server uses: ufw and free translate
# the "Status: active", "Default:" and "Swap:" lines the checks look for. ufw is Python, whose gettext
# reads LANGUAGE before LC_ALL, so LC_ALL=C alone is not enough. The audit's own text is English.
export LC_ALL=C
unset LANGUAGE

AUDIT_VERSION="1.0.0"
PROJECT_URL="https://github.com/exceev-consulting/server-prep"

# ----------------------------------------------------------------------------
# Configuration (override with environment variables)
# ----------------------------------------------------------------------------
RESOURCE_WARN=${RESOURCE_WARN:-70}     # % disk/memory usage for WARN
RESOURCE_FAIL=${RESOURCE_FAIL:-90}     # % disk/memory usage for FAIL
SERVICES_WARN=${SERVICES_WARN:-30}     # running services for WARN
SERVICES_FAIL=${SERVICES_FAIL:-45}     # running services for FAIL
LOGINS_WARN=${LOGINS_WARN:-20}         # failed SSH logins in 24h for WARN
LOGINS_FAIL=${LOGINS_FAIL:-200}        # failed SSH logins in 24h for FAIL
EXPOSED_WARN=${EXPOSED_WARN:-4}        # internet-exposed TCP ports for WARN
EXPOSED_FAIL=${EXPOSED_FAIL:-6}        # internet-exposed TCP ports for FAIL
PASSWORD_MINLEN=${PASSWORD_MINLEN:-12}
UNNEEDED_SERVICES=${UNNEEDED_SERVICES:-"avahi-daemon cups cups-browsed bluetooth ModemManager rpcbind telnet.socket vsftpd"}

OUT_DIR="."
JSON_OUT=""
MD_OUT=""
TSV_OUT=""
TXT_OUT=""
QUIET=0
COLOR=1
NETWORK=1

usage() {
    cat <<EOF
server-audit.sh v${AUDIT_VERSION} - security & deploy-panel readiness audit (Debian/Ubuntu)

Usage: sudo $0 [options]

  --out DIR        directory for the text report (default: current directory)
  --txt FILE       text report path (default: DIR/server-audit-<host>-<timestamp>.txt)
  --md FILE        also write a Markdown report
  --json FILE      also write a JSON report, format described in
                   ${PROJECT_URL}/blob/main/docs/json-output.md
  --tsv FILE       also write a TSV (id, status, title) - used by server-prep.sh
  --no-txt         do not write the text report
  --quiet          no console output (reports only)
  --no-color       disable colors
  --no-network     no public IP lookup, no GitHub release check
  -h, --help       this help

Run as root for complete results (sshd -T, firewall, shadow, docker...).
EOF
}

# need_value OPTION ARGC NEXT: exit 2 when OPTION is the last argument, its value is empty or another option
# follows it. Without it, `--json --no-network` wrote the JSON to a file named --no-network and still used the
# network, and `--json` alone stopped on an unbound variable with exit 1, the code of a failed check (issue #292).
# No option here means anything when empty: `--out ""` wrote the text report to /, and `--json ""` wrote no JSON.
# A file whose name starts with - is still reachable as ./-name.
need_value() {
    if [[ $2 -lt 2 || -z $3 || $3 == -* ]]; then
        echo "$1 needs a value (see --help)" >&2
        exit 2
    fi
}

NO_TXT=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --out) need_value "$1" $# "${2-}"; OUT_DIR="$2"; shift 2 ;;
        --txt) need_value "$1" $# "${2-}"; TXT_OUT="$2"; shift 2 ;;
        --md) need_value "$1" $# "${2-}"; MD_OUT="$2"; shift 2 ;;
        --json) need_value "$1" $# "${2-}"; JSON_OUT="$2"; shift 2 ;;
        --tsv) need_value "$1" $# "${2-}"; TSV_OUT="$2"; shift 2 ;;
        --no-txt) NO_TXT=1; shift ;;
        --quiet) QUIET=1; shift ;;
        --no-color) COLOR=0; shift ;;
        --no-network) NETWORK=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ -t 1 ]] || COLOR=0
if [[ $COLOR -eq 1 ]]; then
    C_GREEN=$'\033[0;32m'; C_RED=$'\033[0;31m'; C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[0;34m'; C_GRAY=$'\033[0;90m'; C_BOLD=$'\033[1m'; C_0=$'\033[0m'
else
    C_GREEN=""; C_RED=""; C_YELLOW=""; C_BLUE=""; C_GRAY=""; C_BOLD=""; C_0=""
fi

IS_ROOT=0; [[ $EUID -eq 0 ]] && IS_ROOT=1
HOST=$(hostname)
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
STARTED_AT=$(date -Is)
[[ -z "$TXT_OUT" ]] && TXT_OUT="${OUT_DIR}/server-audit-${HOST}-${TIMESTAMP}.txt"

# ----------------------------------------------------------------------------
# Result storage
# ----------------------------------------------------------------------------
R_ID=(); R_CAT=(); R_STATUS=(); R_TITLE=(); R_MSG=(); R_FIX=()
CURRENT_CAT="general"

out() { [[ $QUIET -eq 1 ]] || printf '%s\n' "$*"; }

# tty_safe TEXT: TEXT for the terminal. Tabs and newlines become spaces and any other control character a '?',
# as ls shows them, so an escape sequence in a file or process name never reaches the screen. Under LC_ALL=C,
# [[:cntrl:]] matches the C0 controls and DEL only, so the C1 controls in UTF-8 (U+0080 to U+009F, the bytes
# C2 80 to C2 9F) are replaced first: xterm and VTE terminals read U+009B as CSI and U+009D as OSC. Other UTF-8
# characters, such as 'é' or a no-break space, stay.
tty_safe() {
    local s="${1//[$'\t\n']/ }"
    s=${s//$'\xc2'[$'\x80'-$'\x9f']/?}
    printf '%s' "${s//[[:cntrl:]]/?}"
}

section() {
    CURRENT_CAT="$1"
    out ""
    out "${C_BLUE}${C_BOLD}== $2 ==${C_0}"
}

# result ID STATUS TITLE MESSAGE [FIX]
result() {
    local id="$1" status="$2" title="$3" msg="$4" fix="${5:-}" color
    R_ID+=("$id"); R_CAT+=("$CURRENT_CAT"); R_STATUS+=("$status")
    R_TITLE+=("$title"); R_MSG+=("$msg"); R_FIX+=("$fix")
    case "$status" in
        PASS) color=$C_GREEN ;; WARN) color=$C_YELLOW ;; FAIL) color=$C_RED ;; *) color=$C_GRAY ;;
    esac
    out "${color}[${status}]${C_0} $(tty_safe "$title") ${C_GRAY}- $(tty_safe "$msg")${C_0}"
    if [[ -n "$fix" && "$status" != "PASS" && "$status" != "INFO" ]]; then
        out "       ${C_GRAY}fix: $(tty_safe "$fix")${C_0}"
    fi
}

have() { command -v "$1" >/dev/null 2>&1; }
need_root_note() { [[ $IS_ROOT -eq 1 ]] || echo " (run as root for an exact result)"; }

# ver_gt A B: true when version A is newer than version B (1.10.0 > 1.9.2).
ver_gt() { [[ $1 != "$2" && $(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1) == "$1" ]]; }

# The server-prep version used on this server: server-prep.sh next to this audit, else the
# newest report of a real run. Prints nothing when neither exists.
prep_installed_version() {
    local dir="" v="" f=""
    dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
    if [[ -n $dir && -r $dir/server-prep.sh ]]; then
        v=$(sed -n 's/^PREP_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$dir/server-prep.sh" | head -1)
    fi
    if [[ -z $v ]]; then
        f=$(find /root/server-prep-reports -maxdepth 1 -name 'server-prep-report-*.md' ! -name '*-dryrun.md' \
              -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)
        [[ -n $f ]] && v=$(sed -n 's/^| server-prep | v\([0-9][0-9.]*\) |$/\1/p' "$f" | head -1)
    fi
    printf '%s' "$v"
}

# release_status INSTALLED: reads GitHub's list of releases (JSON, newest first) on stdin and prints
# STATUS, MESSAGE and FIX separated by a unit separator (\x1f). WARN only when a release newer than
# INSTALLED fixes a security problem (a "**Security fix:**" line in its notes, from CHANGELOG.md). The
# "Security" group of the generated notes does not count: the security label also marks new hardening.
release_status() {
    local installed="$1" json tag sec v latest="" fix
    local -a newer=() security=()
    json=$(cat)
    while IFS=$'\t' read -r tag sec; do
        v=${tag#v}
        [[ $v =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
        [[ -n $latest ]] || latest=$v
        if [[ -n $installed ]] && ver_gt "$v" "$installed"; then
            newer+=("$v")
            [[ $sec == 1 ]] && security+=("v$v")
        fi
    done < <(jq -r '.[]? | select((.draft or .prerelease) | not)
        | [.tag_name, (if ((.body // "") | test("\\*\\*security fix"; "i")) then 1 else 0 end)]
        | @tsv' <<<"$json" 2>/dev/null)
    local us=$'\x1f'
    if [[ -z $latest ]]; then
        printf 'INFO%sCould not read the list of releases%s\n' "$us" "$us"
        return
    fi
    fix="sudo ./server-prep.sh --upgrade (it checks every file against the release's SHA256SUMS and asks first; in a git clone: git pull), then follow the release notes of v${latest}"
    if [[ -z $installed ]]; then
        printf 'INFO%sLatest release is v%s. The server-prep version used here is unknown (no server-prep.sh next to the audit, no report)%s\n' \
            "$us" "$latest" "$us"
    elif (( ${#security[@]} > 0 )); then
        printf 'WARN%sThis server uses v%s. Newer releases fix a security problem: %s (latest v%s)%s%s\n' \
            "$us" "$installed" "${security[*]}" "$latest" "$us" "$fix"
    elif (( ${#newer[@]} > 0 )); then
        printf 'INFO%sv%s is out. This server uses v%s%s%s\n' "$us" "$latest" "$installed" "$us" "$fix"
    elif ver_gt "$installed" "$latest"; then
        printf 'INFO%sv%s is newer than the latest release v%s (a development copy)%s\n' "$us" "$installed" "$latest" "$us"
    else
        printf 'INFO%sv%s is the latest release%s\n' "$us" "$installed" "$us"
    fi
}

# third_party_uncovered PKG...: reads `apt-config dump` on stdin and prints the PKGs (crowdsec,
# cloudflared, telegraf, tailscale) whose repository is not in unattended-upgrades' Origins-Pattern
# or Allowed-Origins, so their security fixes are never installed by themselves. Unknown names are
# ignored. Origins are compared with their case, as unattended-upgrades does.
third_party_uncovered() {
    local dump pkg origin
    local -a out=()
    dump=$(grep -E '^Unattended-Upgrade::(Origins-Pattern|Allowed-Origins)' || true)
    for pkg in "$@"; do
        case $pkg in
            crowdsec) origin='packagecloud\.io/crowdsec/crowdsec' ;;
            cloudflared) origin='cloudflared' ;;
            telegraf) origin='InfluxDB' ;;
            tailscale) origin='Tailscale' ;;
            *) continue ;;
        esac
        grep -qE "\"(o|origin)=${origin}(,|\")|Allowed-Origins:: \"${origin}:" <<<"$dump" || out+=("$pkg")
    done
    printf '%s' "${out[*]}"
}

# repo_status TEXT: reads `apt-cache policy PKG` on stdin and prints where the installed version comes from:
# "pinned" when a source whose line contains TEXT offers it and a pin gives it priority 900, "unpinned" when such
# a source offers it at another priority, "other" when none does, nothing when PKG is not installed. apt shows a
# package pin (Package: crowdsec*) on the version line, never on the source lines below it.
repo_status() {
    awk -v t="$1" '
        /^ \*\*\* / { inst = 1; prio = $3; next }
        /^     [^ ]/ { inst = 0; next }
        inst && index($0, t) { from = 1 }
        END {
            if (prio == "") exit
            if (!from) print "other"; else if (prio == 900) print "pinned"; else print "unpinned"
        }'
}

# repo_keys TEXT [ROOT]: the signed-by value of each apt source entry for TEXT (a repository URL without its
# scheme), one per line: a key file, "-" for an entry without signed-by (any key apt trusts can sign it) or
# "inline" for a key written in a .sources file, plus "trusted" for an entry with trusted=yes (Trusted: yes), which
# makes apt skip the signature check whatever the key. Reads one-line .list files and deb822 .sources files, and
# skips commented and disabled entries. ROOT (tests) replaces /.
repo_keys() {
    local text="$1" root="${2:-}" f
    for f in "$root"/etc/apt/sources.list "$root"/etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] || continue
        awk -v t="$text" '
            /^[[:space:]]*deb[[:space:]]/ && index($0, t) {
                k = "-"
                if (match($0, /signed-by=[^ \t]+/)) { k = substr($0, RSTART + 10, RLENGTH - 10); sub(/].*/, "", k) }
                n = split(k, keys, ","); for (i = 1; i <= n; i++) print keys[i]
                o = ""; if (index($0, "[")) { o = substr($0, index($0, "[")); o = substr(o, 1, index(o, "]")) }
                if (tolower(o) ~ /trusted=yes/) print "trusted"
            }' "$f"
    done
    for f in "$root"/etc/apt/sources.list.d/*.sources; do
        [[ -f "$f" ]] || continue
        awk -v t="$text" '
            function stanza_end() {
                if (hit && on) { print (key == "" ? "-" : key); if (trusted) print "trusted" }
                hit = 0; key = ""; on = 1; trusted = 0
            }
            BEGIN { on = 1 }
            /^[[:space:]]*$/ { stanza_end(); next }
            /^#/ { next }
            tolower($0) ~ /^uris:/ { if (index($0, t)) hit = 1; next }
            tolower($0) ~ /^signed-by:/ { key = $0; sub(/^[^:]*:[[:space:]]*/, "", key); sub(/[[:space:]].*/, "", key)
                                          if (key == "") key = "inline"; next }
            tolower($0) ~ /^enabled:[[:space:]]*no/ { on = 0 }
            tolower($0) ~ /^trusted:[[:space:]]*yes/ { trusted = 1 }
            END { stanza_end() }' "$f"
    done
}

# key_fpr GNUPGHOME FILE: the fingerprint of the key in FILE, or nothing when FILE holds no key, more than one
# primary key or any secret key material: the test server-prep.sh's apt_repo_key makes before it trusts a key.
# GNUPGHOME is a throwaway folder, so /root/.gnupg is never touched.
key_fpr() {
    local out
    out=$(GNUPGHOME="$1" gpg --batch --no-autostart --show-keys --with-fingerprint --with-colons "$2" 2>/dev/null)
    awk -F: '$1=="pub" || $1=="sec" {n++} $1=="sec" || $1=="ssb" {s=1} $1=="fpr" && f=="" {f=$10}
             END {if (n==1 && !s) print f}' <<<"$out"
}

# ----------------------------------------------------------------------------
# Header / system info
# ----------------------------------------------------------------------------
# shellcheck disable=SC1091
. /etc/os-release 2>/dev/null || true
OS_PRETTY="${PRETTY_NAME:-unknown}"
KERNEL=$(uname -r)
PUBLIC_IP="skipped"
if [[ $NETWORK -eq 1 ]] && have curl; then
    PUBLIC_IP=$(curl -fsS -m 5 https://api.ipify.org 2>/dev/null || echo "unknown")
fi

out "${C_BLUE}${C_BOLD}server-audit v${AUDIT_VERSION}${C_0} ${C_GRAY}- $(date)${C_0}"
[[ $IS_ROOT -eq 1 ]] || out "${C_YELLOW}Not running as root: some checks will be partial.${C_0}"

section system "System"
result sys.info INFO "System" "${HOST} - ${OS_PRETTY} - kernel ${KERNEL} - public IP ${PUBLIC_IP}"

case "${ID:-}" in
    debian|ubuntu) result sys.os PASS "Operating system" "${OS_PRETTY} is supported" ;;
    *) if [[ "${ID_LIKE:-}" == *debian* ]]; then
           result sys.os WARN "Operating system" "${OS_PRETTY} is Debian-based but not tested"
       else
           result sys.os WARN "Operating system" "${OS_PRETTY} is not Debian/Ubuntu - many checks will not apply"
       fi ;;
esac

if [[ -f /var/run/reboot-required ]]; then
    pkgs=$(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)
    result sys.reboot WARN "Reboot required" "A reboot is pending to apply updates ${pkgs:+($pkgs)}" "sudo reboot"
else
    result sys.reboot PASS "Reboot required" "No reboot pending"
fi

# step: update
if have timedatectl; then
    if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]]; then
        result sys.time PASS "Time sync" "Clock is NTP-synchronized"
    else
        result sys.time WARN "Time sync" "Clock is not NTP-synchronized (TLS, logs and 2FA depend on it)" "apt install chrony"
    fi
fi

# lid_ignored: reads logind config text on stdin, in `systemd-analyze cat-config` order, and succeeds
# only when closing the lid is ignored on battery and on external power. The last assignment wins,
# HandleLidSwitch defaults to suspend, HandleLidSwitchExternalPower falls back to HandleLidSwitch
# when unset or empty, and commented lines (# or ;) never match. Test: tests/audit-logind-lid.sh.
lid_ignored() {
    awk '
        { sub(/\r$/, ""); sub(/[[:space:]]+$/, "") }
        /^[[:space:]]*HandleLidSwitch[[:space:]]*=/ { v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); lid = v }
        /^[[:space:]]*HandleLidSwitchExternalPower[[:space:]]*=/ { v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); ext = v }
        END {
            if (lid == "") lid = "suspend"
            if (ext == "") ext = lid
            exit !(lid == "ignore" && ext == "ignore")
        }
    '
}

# Laptop server mode (the laptop step). server-preconfig.sh masks the same sleep targets and sets
# HandleLidSwitch=ignore on every server, so the check runs only on a machine with a battery or with
# the laptop step's own drop-in (LAPTOP_MODE=yes), never as a "laptop" line on a VPS.
# step: laptop
HAS_BAT=0; ls /sys/class/power_supply/BAT* >/dev/null 2>&1 && HAS_BAT=1
if [[ $HAS_BAT -eq 1 || -f /etc/systemd/logind.conf.d/50-server-prep-lid.conf ]]; then
    # the configured files, not the running logind: the laptop step applies the lid setting at the next reboot
    LOGIND_CFG=$(systemd-analyze cat-config systemd/logind.conf 2>/dev/null) ||
        LOGIND_CFG=$(cat /etc/systemd/logind.conf /etc/systemd/logind.conf.d/*.conf 2>/dev/null)
    LAPTOP_BAD=()
    for lt in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
        [[ "$(systemctl is-enabled "$lt" 2>/dev/null)" == "masked" ]] || LAPTOP_BAD+=("$lt")
    done
    LID_OK=0
    lid_ignored <<<"$LOGIND_CFG" && LID_OK=1
    if [[ $LID_OK -eq 1 ]]; then
        laptop_msg="Lid close ignored in the logind config"
    else
        laptop_msg="Lid close not ignored in the logind config (HandleLidSwitch / HandleLidSwitchExternalPower)"
    fi
    if [[ ${#LAPTOP_BAD[@]} -eq 0 ]]; then
        laptop_msg+="; sleep, suspend, hibernate and hybrid-sleep masked"
    else
        laptop_msg+="; not masked: ${LAPTOP_BAD[*]}"
    fi
    if [[ $LID_OK -eq 1 && ${#LAPTOP_BAD[@]} -eq 0 ]]; then
        result sys.laptop INFO "Laptop server mode" "$laptop_msg"
    else
        # The step runs with a battery unless LAPTOP_MODE=no, and without one only with LAPTOP_MODE=yes. The
        # saved answers keep LAPTOP_MODE and are read after the environment, so "env LAPTOP_MODE=yes" would
        # not override them: the hint says to set it in that file. The file is root only: without root the
        # grep finds nothing.
        laptop_fix="sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only laptop --yes"
        if [[ $HAS_BAT -eq 0 ]] || grep -qsE "^LAPTOP_MODE=(no|\"no\"|'no')[[:space:]]*(#.*)?\$" /etc/server-prep/server-prep.conf; then
            laptop_fix="set LAPTOP_MODE=yes in /etc/server-prep/server-prep.conf (add the line if it is missing), then run: ${laptop_fix}"
        fi
        result sys.laptop INFO "Laptop server mode" "$laptop_msg" "$laptop_fix"
    fi
fi

# ----------------------------------------------------------------------------
# Updates
# ----------------------------------------------------------------------------
section updates "Updates"
if have apt-get; then
    SIM=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null | grep '^Inst ' || true)
    TOTAL_UPD=0; SEC_UPD=0
    if [[ -n "$SIM" ]]; then
        TOTAL_UPD=$(printf '%s\n' "$SIM" | wc -l)
        SEC_UPD=$(printf '%s\n' "$SIM" | grep -ci 'security' || true)
    fi
    LISTS_AGE=""
    if [[ -d /var/lib/apt/lists ]]; then
        newest=$(find /var/lib/apt/lists -maxdepth 1 -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
        [[ -n "$newest" ]] && LISTS_AGE=$(( ( $(date +%s) - ${newest%.*} ) / 3600 ))
    fi
    age_note=""; [[ -n "$LISTS_AGE" ]] && age_note=" (package lists ${LISTS_AGE}h old)"
    # step: update
    if [[ $SEC_UPD -gt 0 ]]; then
        result upd.security FAIL "Security updates" "${SEC_UPD} security update(s) pending, ${TOTAL_UPD} total${age_note}" "sudo apt update && sudo apt full-upgrade"
    elif [[ $TOTAL_UPD -gt 0 ]]; then
        result upd.security WARN "Security updates" "No security update pending, but ${TOTAL_UPD} regular update(s)${age_note}" "sudo apt update && sudo apt full-upgrade"
    else
        result upd.security PASS "Security updates" "System is up to date${age_note}"
    fi

    # step: unattended
    if dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q "ok installed"; then
        if apt-config dump 2>/dev/null | grep -q 'APT::Periodic::Unattended-Upgrade "1"'; then
            result upd.unattended PASS "Automatic security updates" "unattended-upgrades is installed and enabled"
        else
            result upd.unattended WARN "Automatic security updates" "unattended-upgrades is installed but not enabled" "sudo dpkg-reconfigure -plow unattended-upgrades"
        fi
    else
        result upd.unattended FAIL "Automatic security updates" "unattended-upgrades is not installed" "sudo apt install unattended-upgrades"
    fi

    # Tools from third-party repositories: their fixes come only if their origin is listed.
    TP_INSTALLED=()
    for p in crowdsec cloudflared telegraf tailscale; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "ok installed" && TP_INSTALLED+=("$p")
    done
    if [[ ${#TP_INSTALLED[@]} -eq 0 ]]; then
        result upd.third_party INFO "Third-party tool updates" "None of CrowdSec, cloudflared, Telegraf, Tailscale is installed"
    else
        TP_MISSING=$(apt-config dump 2>/dev/null | third_party_uncovered "${TP_INSTALLED[@]}")
        if [[ -z "$TP_MISSING" ]]; then
            result upd.third_party PASS "Third-party tool updates" "${TP_INSTALLED[*]}: security fixes installed automatically"
        # the saved answers are root only (600): without root a turned-off setting looks like a WARN
        elif grep -qsE "^THIRD_PARTY_AUTO_UPDATE=(no|\"no\"|'no')\$" /etc/server-prep/server-prep.conf; then
            result upd.third_party INFO "Third-party tool updates" "Turned off (THIRD_PARTY_AUTO_UPDATE=no): update ${TP_MISSING} yourself" \
                "sudo apt update && sudo apt install --only-upgrade ${TP_MISSING}"
        else
            result upd.third_party WARN "Third-party tool updates" "${TP_MISSING}: security fixes are not installed automatically (repository not in unattended-upgrades)$(need_root_note)" \
                "sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only unattended --yes"
        fi
    fi

    # The same tools (and Docker CE) come from their vendor's repository, pinned at 900 so an Ubuntu Pro (ESM) or
    # distro build cannot replace them, and that repository is signed by a key with the fingerprint the vendor
    # publishes (server-prep checks it; a guide's curl | gpg --dearmor does not). One line per tool:
    # package, text of its apt source, key fingerprint, server-prep step.
    REPO_SPECS=(
        "docker-ce download.docker.com/linux/ 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 docker"
        "crowdsec packagecloud.io/crowdsec/crowdsec/ 6A89E3C2303A901A889971D3376ED5326E93CD0C ips"
        "cloudflared pkg.cloudflare.com/cloudflared CC94B39C77AE7342A68B89628A682D308D4E5E73 cloudflared"
        "telegraf repos.influxdata.com/ 24C975CBA61A024EE1B631787C3D57159FC2F927 telegraf"
    )
    REPO_FROM=(); REPO_BAD=(); REPO_STEPS=()
    REPO_HOME=""; have gpg && REPO_HOME=$(mktemp -d 2>/dev/null)
    repo_gpg=""; [[ -n "$REPO_HOME" ]] || repo_gpg=" (keys not checked: gpg is missing or no temp folder)"
    for spec in "${REPO_SPECS[@]}"; do
        read -r rp rtext rfpr rstep <<<"$spec"
        dpkg-query -W -f='${Status}' "$rp" 2>/dev/null | grep -q "ok installed" || continue
        REPO_FROM+=("$rp")
        rprob=()
        case "$(apt-cache policy "$rp" 2>/dev/null | repo_status "$rtext")" in
            pinned) ;;
            unpinned) rprob+=("not pinned at 900") ;;
            *) rprob+=("not from ${rtext%%/*}") ;;
        esac
        while read -r rkey; do
            case "$rkey" in
                '') ;;
                -) rprob+=("a source without signed-by") ;;
                inline) rprob+=("a key written in its .sources file, not checked") ;;
                trusted) rprob+=("a source with trusted=yes, signatures not checked") ;;
                *) if [[ ! -s "$rkey" ]]; then
                       rprob+=("key ${rkey} missing")
                   elif [[ -n "$REPO_HOME" && "$(key_fpr "$REPO_HOME" "$rkey")" != "$rfpr" ]]; then
                       rprob+=("key ${rkey} is not the published one")
                   fi ;;
            esac
        done < <(repo_keys "$rtext" | sort -u)
        if [[ ${#rprob[@]} -gt 0 ]]; then
            rmsg=""; for rx in "${rprob[@]}"; do rmsg+="${rmsg:+, }${rx}"; done
            REPO_BAD+=("${rp}: ${rmsg}")
            [[ " ${REPO_STEPS[*]} " == *" ${rstep} "* ]] || REPO_STEPS+=("$rstep")
        fi
    done
    [[ -n "$REPO_HOME" ]] && rm -rf "$REPO_HOME"
    if [[ ${#REPO_FROM[@]} -eq 0 ]]; then
        result upd.repo_keys INFO "Third-party repositories" "None of Docker CE, CrowdSec, cloudflared, Telegraf is installed"
    elif [[ ${#REPO_BAD[@]} -eq 0 && -z "$repo_gpg" ]]; then
        result upd.repo_keys PASS "Third-party repositories" "${REPO_FROM[*]}: from the vendor's repository, pinned at 900, key with the published fingerprint"
    elif [[ ${#REPO_BAD[@]} -eq 0 ]]; then
        # Without gpg the keys were not checked: a PASS would claim more than the audit saw.
        result upd.repo_keys WARN "Third-party repositories" "${REPO_FROM[*]}: from the vendor's repository, pinned at 900${repo_gpg}" \
            "sudo apt-get install gnupg, then run the audit again"
    else
        rmsg=""; for rx in "${REPO_BAD[@]}"; do rmsg+="${rmsg:+; }${rx}"; done
        rsteps=""; for rx in "${REPO_STEPS[@]}"; do rsteps+="${rsteps:+,}${rx}"; done
        result upd.repo_keys WARN "Third-party repositories" "${rmsg}${repo_gpg}" \
            "sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ${rsteps} --yes (checks the key, pins the repository and replaces a distro CrowdSec; a Docker CE or cloudflared installed from elsewhere is left as it is)"
    fi
fi

# server-prep itself: a newer release, and whether it fixes a security problem. INFO unless it does.
# The newest 100 releases, the most one call gives: with a release a week, about two years.
PREP_INSTALLED=$(prep_installed_version)
if [[ $NETWORK -eq 0 ]]; then
    result upd.server_prep INFO "server-prep release" "Release check skipped (--no-network)${PREP_INSTALLED:+. This server uses v$PREP_INSTALLED}"
elif ! have curl || ! have jq; then
    result upd.server_prep INFO "server-prep release" "Release check needs curl and jq"
elif RELEASES=$(curl -fsS -m 8 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/${PROJECT_URL#https://github.com/}/releases?per_page=100" 2>/dev/null); then
    IFS=$'\x1f' read -r rel_st rel_msg rel_fix < <(release_status "$PREP_INSTALLED" <<<"$RELEASES")
    case "${rel_st:-}" in
        WARN) result upd.server_prep WARN "server-prep release" "$rel_msg" "$rel_fix" ;;
        *)    result upd.server_prep INFO "server-prep release" "${rel_msg:-Could not read the list of releases}" "${rel_fix:-}" ;;
    esac
else
    result upd.server_prep INFO "server-prep release" "Could not reach GitHub to check for a newer release"
fi

# ----------------------------------------------------------------------------
# SSH
# ----------------------------------------------------------------------------
section ssh "SSH"

SSHD_T=""
if have sshd && [[ $IS_ROOT -eq 1 ]]; then
    SSHD_T=$(sshd -T 2>/dev/null || true)
fi
# sshd_get KEY [connection spec for -C]
sshd_get() {
    local key="$1" spec="${2:-}"
    if [[ -n "$spec" ]]; then
        sshd -T -C "$spec" 2>/dev/null | awk -v k="$key" '$1==k {print $2; exit}'
    else
        printf '%s\n' "$SSHD_T" | awk -v k="$key" '$1==k {print $2; exit}'
    fi
}
# Fallback for non-root: first matching line in drop-ins then main config
sshd_grep() {
    local key="$1"
    grep -hiE "^[[:space:]]*${key}[[:space:]]" /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config 2>/dev/null \
        | head -1 | awk '{print $2}'
}
# sshd_dropin_overrides DIR [OWN]: the lines sshd reads before server-prep's DIR/00-server-prep.conf
# and keeps instead of its values, one "FILE<TAB>Keyword<TAB>value" line each, in sshd's read order.
# sshd keeps the first value it reads for a keyword. It reads the main sshd_config next to DIR line by
# line, and the files of an Include line where that line stands, in the main file or in a file that an
# Include reads (issue #250): each pattern in turn (one without a leading / is in the main file's
# folder, whichever file holds it), its files in byte (C) order. So a line wins when sshd reads it
# before the Include that reaches 00-server-prep.conf (DIR/*.conf, or that file by name): in the main
# file, in a drop-in whose name sorts first (Dokploy's 00-dokploy.conf), or in a file that an earlier
# Include names, even one whose name sorts after it (issue #238). Port and AllowUsers add up instead,
# so each of their values that OWN lacks counts. Only the keywords server-prep sets that decide who
# logs in and where (ChallengeResponseAuthentication is KbdInteractiveAuthentication's old name), and
# only global lines: what follows a Match other than "Match all" is conditional, up to the next Match
# or the end of its file. The lines after "Match all" count as global lines, as sshd reads them at
# start. That is close, not exact: at each connection sshd applies them again over the global values,
# so the first one for a keyword beats a global line read before it, and one read after
# 00-server-prep.conf beats that file too, which this walk does not see. An included file starts as
# its Include line stands, so the files of an Include in a conditional block are not read; one that
# reaches 00-server-prep.conf there still ends the walk, as before (sshd refuses the Port line of
# 00-server-prep.conf in a Match block). A file read twice counts once, whatever path names it, so an
# Include loop stops there, and no file is read more than 16 Include levels below the main file. sshd
# refuses both a loop and a 17th level ("Too many recursive configuration includes"), so these only
# keep the walk short. A main file with no Include that reaches 00-server-prep.conf makes sshd read
# none of the settings in that file: the only line is then "MAIN<TAB>Include<TAB>". Without a readable
# main file, the stock "Include DIR/*.conf" is assumed.
# OWN is the text server-prep writes (DIR/00-server-prep.conf by default). That file may not exist
# yet, or DIR may be a folder that only root can list: a pattern that would match it reaches it all
# the same (issue #250). Any other file in a folder that cannot be listed is missed, since glob gives
# none of them (the audit says so for DIR only). Without OWN nothing is printed. Reads files only.
# The same code is in server-prep.sh and server-audit.sh: tests/sshd-dropin-override.sh checks both.
sshd_dropin_overrides() {
    local dir="$1" own="${2:-$1/00-server-prep.conf}" base="${1%/*}" main="" item d c p f g rec todo=() new=() rd=() IFS=
    [[ -r $own ]] || return 0
    [[ -f $base/sshd_config && -r $base/sshd_config ]] && main="$base/sshd_config"
    # The walk: a stack of what sshd reads next, the last item first. IFS is empty, so a pattern only
    # goes through glob, as in sshd. An item is one of:
    #   F<TAB>DEPTH<TAB>FILE              a file to read, DEPTH Include levels below the main file
    #   I<TAB>DEPTH<TAB>COND<TAB>PATTERN  a pattern of an Include line in a file at DEPTH; COND is 1
    #                                     when that line is in a conditional Match block
    #   L<TAB>FILE<TAB>LINE               a global line, passed on to the awk below as FILE<TAB>LINE
    #   R                                 00-server-prep.conf: passed on as an empty FILE, the walk ends
    if [[ -n $main ]]; then todo=("F"$'\t'0$'\t'"$main"); else todo=("I"$'\t'0$'\t'0$'\t'"$dir/*.conf"); fi
    while ((${#todo[@]})); do
        item="${todo[-1]}"
        unset 'todo[-1]'
        case $item in
            L$'\t'*) printf '%s\n' "${item#L$'\t'}" ;;
            R) printf '\t\n'; break ;;
            F$'\t'*)
                item="${item#F$'\t'}"; d="${item%%$'\t'*}"; f="${item#*$'\t'}"
                [[ -f $f && -r $f ]] || continue
                # a file read already, under this path or another one (// or /./ in it, a link), counts once
                for g in "${rd[@]}"; do [[ $f -ef $g ]] && continue 2; done
                rd+=("$f")
                while IFS= read -r rec; do
                    if [[ $rec == I$'\t'* ]]; then todo+=("I"$'\t'"$d"$'\t'"${rec#I$'\t'}"); else todo+=("L"$'\t'"$f"$'\t'"${rec#L$'\t'}"); fi
                done < <(awk '
                    # The lines of one file, the last one first, as the stack takes them: each pattern
                    # of an Include line as "I<TAB>COND<TAB>PATTERN", split as sshd does (argv_split):
                    # on blanks outside quotes, a \ keeps a quote, a \ or a blank, and a word that
                    # starts with # starts a comment. Any other global line as "L<TAB>LINE". A Match
                    # line sets COND to 1 up to the next Match, unless it is "Match all", whose lines
                    # count as global ones (close, not exact: see above). Match lines, blank lines,
                    # comments and conditional lines other than Include are left out.
                    BEGIN { cond = 0 }
                    {
                        line = $0; sub(/\r$/, "", line); sub(/^[[:space:]]+/, "", line)
                        if (line == "" || line ~ /^#/) next
                        kw = line; sub(/[[:space:]=].*$/, "", kw); k = tolower(kw)
                        s = substr(line, length(kw) + 1); sub(/^[[:space:]]*=?[[:space:]]*/, "", s)
                        if (k == "match") { sub(/[[:space:]]+#.*$/, "", s); sub(/[[:space:]]+$/, "", s); cond = (tolower(s) != "all"); next }
                        if (k != "include") { if (!cond) out[++n] = "L\t" line; next }
                        a = ""; q = ""; w = 0
                        for (i = 1; i <= length(s); i++) {
                            c = substr(s, i, 1); e = substr(s, i + 1, 1)
                            if (c == "\\" && e != "" && index(q == "" ? "\"\047\\ " : "\"\047\\", e)) { a = a e; i++; w = 1 }
                            else if (q == "" && (c == " " || c == "\t")) { if (w) out[++n] = "I\t" cond "\t" a; a = ""; w = 0 }
                            else if (q == "" && !w && c == "#") break
                            else if (q == "" && (c == "\"" || c == "\047")) { q = c; w = 1 }
                            else if (c == q) q = ""
                            else { a = a c; w = 1 }
                        }
                        if (w) out[++n] = "I\t" cond "\t" a
                    }
                    END { while (n) print out[n--] }' < "$f") ;;
            I$'\t'*)
                item="${item#I$'\t'}"; d="${item%%$'\t'*}"; item="${item#*$'\t'}"; c="${item%%$'\t'*}"; p="${item#*$'\t'}"
                [[ -n $p && $p != '~'* ]] || continue   # sshd does not expand ~: such a pattern matches nothing
                [[ $p == /* ]] || p="$base/$p"
                # Its files, the last one first. A pattern whose folder is DIR and whose name part
                # matches 00-server-prep.conf reaches it, even when glob does not list it: the file
                # is not written yet, or only root can list DIR. Up to that file, which ends the walk,
                # each file is read, unless the line is conditional or its file is 16 levels down
                # already: sshd reads no 17th level.
                new=()
                while IFS= read -r f; do
                    if [[ ${f##*/} == 00-server-prep.conf && (${f%/*} -ef $dir || ${f%/*} == "$dir") ]]; then
                        new=(R)
                    elif ((!c && d < 16)); then
                        new+=("F"$'\t'$((d + 1))$'\t'"$f")
                    fi
                done < <({ for f in $p; do printf '%s\n' "$f"; done
                    for g in ${p%/*}; do
                        # shellcheck disable=SC2053   # the name part of the pattern is a pattern on purpose
                        [[ ($g -ef $dir || $g == "$dir") && 00-server-prep.conf == ${p##*/} ]] && printf '%s\n' "$g/00-server-prep.conf"
                    done; } | LC_ALL=C sort -ru)
                todo+=("${new[@]}") ;;
        esac
    done | awk '
        # scan(FILE, LINE): a line sshd reads before 00-server-prep.conf, or one of OWN for FILE "".
        # Match lines reach it from OWN only (the walk passes global lines only), so inmatch is reset
        # after OWN.
        function scan(file, line,    kw, k, val, v, c, t, i) {
            sub(/\r$/, "", line); sub(/^[[:space:]]+/, "", line)
            if (line == "" || line ~ /^#/) return
            kw = line; sub(/[[:space:]=].*$/, "", kw); k = tolower(kw)
            val = substr(line, length(kw) + 1); sub(/^[[:space:]]*=?[[:space:]]*/, "", val)
            sub(/[[:space:]]+#.*$/, "", val); sub(/[[:space:]]+$/, "", val)
            if (k == "challengeresponseauthentication") k = "kbdinteractiveauthentication"
            if (k == "match") inmatch = (tolower(val) != "all")   # sshd reads "Match all" as global at start
            if (inmatch || !(k in managed)) return
            v = val; gsub(/[[:space:]]+/, " ", v)
            if (k != "allowusers") v = tolower(v)
            if (k == "permitrootlogin" && v == "without-password") v = "prohibit-password"
            if (file == "") {
                if (k == "port") ownport[v] = 1
                else if (k == "allowusers") { c = split(v, t, " "); for (i = 1; i <= c; i++) ownuser[t[i]] = 1 }
                else if (!(k in own)) own[k] = v
            } else if (k == "port") { if (!(v in ownport)) out[++nout] = file "\t" kw "\t" val }
            else if (k == "allowusers") {
                c = split(v, t, " ")
                for (i = 1; i <= c; i++) if (!(t[i] in ownuser)) { out[++nout] = file "\t" kw "\t" val; break }
            } else if (!(k in seen)) { seen[k] = 1; if ((k in own) && own[k] != v) out[++nout] = file "\t" kw "\t" val }
        }
        # OWN first, then the global lines of the walk on stdin, up to the empty FILE of 00-server-prep.conf
        BEGIN {
            n = split("permitrootlogin passwordauthentication kbdinteractiveauthentication authenticationmethods allowusers maxauthtries port", m, " ")
            for (i = 1; i <= n; i++) managed[m[i]] = 1
            while ((getline line < ARGV[1]) > 0) scan("", line)
            main = ARGV[2]; inmatch = 0; ARGV[1] = ARGV[2] = ""
        }
        { t = index($0, "\t"); if (t == 1) { reached = 1; exit }; scan(substr($0, 1, t - 1), substr($0, t + 1)) }
        # Without 00-server-prep.conf in the order, sshd reads none of its settings: only that is said
        END {
            if (reached) for (i = 1; i <= nout; i++) print out[i]
            else if (main != "") print main "\tInclude\t"
        }' "$own" "$main"
}
# sshd_override_text: the lines of sshd_dropin_overrides on stdin as one sentence, nothing for no input.
# A phrase per file, joined with "; ", then what sshd does with the values. A file is named by its name
# when it is the main sshd_config or in a sshd_config.d folder, by its full path otherwise (a file
# that an Include names elsewhere). sshd keeps the first value of most keywords ("sets"), but adds up
# those of Port and AllowUsers ("adds"):
#   00-dokploy.conf is read first and sets PermitRootLogin prohibit-password, MaxAuthTries 6: sshd keeps these values, not those of 00-server-prep.conf
#   00-ops.conf is read first and adds AllowUsers deploy: sshd uses these values as well as those of 00-server-prep.conf
#   sshd_config sets PermitRootLogin yes before its Include line: sshd keeps these values, ...
#   sshd_config has no Include line for 00-server-prep.conf: sshd reads none of the settings in 00-server-prep.conf
sshd_override_text() {
    awk -F'\t' '
        NF >= 3 {
            name = $1; if (name ~ /(^|\/)sshd_config(\.d(\/\.?)*\/[^\/]+)?$/) sub(/.*\//, "", name)
            if (!(name in seen)) { seen[name] = 1; order[++n] = name }
            k = tolower($2)
            if (k == "include") noinc[name] = 1
            else if (k == "port" || k == "allowusers") { add[name] = add[name] (add[name] == "" ? "" : ", ") $2 " " $3; nadd++ }
            else { set[name] = set[name] (set[name] == "" ? "" : ", ") $2 " " $3; nset++ }
        }
        END {
            for (i = 1; i <= n; i++) {
                s = order[i]; p = ""
                if (set[s] != "") p = "sets " set[s]
                if (add[s] != "") p = p (p == "" ? "" : " and ") "adds " add[s]
                if (s in noinc) p = "has no Include line for 00-server-prep.conf: sshd reads none of the settings in 00-server-prep.conf"
                else if (s == "sshd_config") p = p " before its Include line"
                else p = "is read first and " p
                out = out (i > 1 ? "; " : "") s " " p
            }
            if (nset && nadd) out = out ": sshd keeps the values set instead of those of 00-server-prep.conf, and uses the values added along with them"
            else if (nset) out = out ": sshd keeps these values, not those of 00-server-prep.conf"
            else if (nadd) out = out ": sshd uses these values as well as those of 00-server-prep.conf"
            if (n) print out
        }'
}

if ! have sshd && [[ ! -f /etc/ssh/sshd_config ]]; then
    result ssh.installed INFO "SSH server" "OpenSSH server is not installed"
else
    # step: ssh
    EXT_SPEC="user=root,host=audit.example,addr=198.51.100.7"
    LO_SPEC="user=root,host=localhost,addr=127.0.0.1"
    if [[ -n "$SSHD_T" ]]; then
        ROOT_GLOBAL=$(sshd_get permitrootlogin)
        ROOT_EXT=$(sshd_get permitrootlogin "$EXT_SPEC")
        ROOT_LO=$(sshd_get permitrootlogin "$LO_SPEC")
        PASS_EXT=$(sshd_get passwordauthentication "user=audituser,host=audit.example,addr=198.51.100.7")
        KBD=$(sshd_get kbdinteractiveauthentication)
        USEPAM=$(sshd_get usepam)
        SSH_PORTS=$(printf '%s\n' "$SSHD_T" | awk '$1=="port"{print $2}' | sort -un | tr '\n' ' ' | sed 's/ $//')
        MAXAUTH=$(sshd_get maxauthtries)
        X11=$(sshd_get x11forwarding)
        ALLOWU=$(printf '%s\n' "$SSHD_T" | awk '$1=="allowusers" || $1=="allowgroups"' | head -1)
    else
        ROOT_GLOBAL=$(sshd_grep PermitRootLogin); ROOT_GLOBAL=${ROOT_GLOBAL:-prohibit-password}
        ROOT_EXT=$ROOT_GLOBAL; ROOT_LO=$ROOT_GLOBAL
        PASS_EXT=$(sshd_grep PasswordAuthentication); PASS_EXT=${PASS_EXT:-yes}
        KBD=$(sshd_grep KbdInteractiveAuthentication); KBD=${KBD:-no}
        USEPAM=yes
        SSH_PORTS=$(sshd_grep Port); SSH_PORTS=${SSH_PORTS:-22}
        MAXAUTH=$(sshd_grep MaxAuthTries); MAXAUTH=${MAXAUTH:-6}
        X11=$(sshd_grep X11Forwarding); X11=${X11:-no}
        ALLOWU=$(sshd_grep AllowUsers)
    fi
    ROOT_GLOBAL=${ROOT_GLOBAL,,}; ROOT_EXT=${ROOT_EXT,,}; ROOT_LO=${ROOT_LO,,}
    # The settings of server-prep's 00-server-prep.conf that a file sshd reads first replaces, such as
    # Dokploy's 00-dokploy.conf (issue #204), and the file that sets PermitRootLogin, if one does. Not
    # when the audit cannot list sshd_config.d (mode 0711 or 0700, without root): its drop-ins cannot be
    # seen, so ssh.dropin_override says so instead (issue #250). That covers sshd_config.d only: the
    # files of another folder that an Include names and only root can list are missed without a word,
    # which the "run as root" note of the PASS stands for.
    SSH_OVR=""
    [[ -r /etc/ssh/sshd_config.d/00-server-prep.conf && -r /etc/ssh/sshd_config.d ]] &&
        SSH_OVR="$(sshd_dropin_overrides /etc/ssh/sshd_config.d)"
    ROOT_BY="$(awk -F'\t' 'tolower($2) == "permitrootlogin" { n = $1; if (n ~ /(^|\/)sshd_config(\.d(\/\.?)*\/[^\/]+)?$/) sub(/.*\//, "", n); print n; exit }' <<<"$SSH_OVR")"
    ROOT_BY_MSG="${ROOT_BY:+, set by ${ROOT_BY}, which sshd reads before 00-server-prep.conf}"

    if [[ "$ROOT_EXT" == "no" ]]; then
        if [[ -n "$ROOT_LO" && "$ROOT_LO" != "no" ]]; then
            result ssh.root_login PASS "SSH root login" "Disabled from the internet; key-only root allowed from trusted addresses (panel/tunnel)"
        else
            result ssh.root_login PASS "SSH root login" "Root login is disabled"
        fi
    elif [[ "$ROOT_EXT" == "prohibit-password" || "$ROOT_EXT" == "without-password" || "$ROOT_EXT" == "forced-commands-only" ]]; then
        if [[ -n "$ROOT_BY" ]]; then
            root_fix="Remove PermitRootLogin from ${ROOT_BY}: server-prep's PermitRootLogin no + Match Address block then decides (see ssh.dropin_override)"
        else
            root_fix="PermitRootLogin no + a 'Match Address <trusted>' block allowing prohibit-password"
        fi
        result ssh.root_login WARN "SSH root login" "Root can log in with a key from any address (PermitRootLogin ${ROOT_EXT}${ROOT_BY_MSG})$(need_root_note)" \
            "$root_fix"
    else
        # A file read first decides: a line in 00-hardening.conf would change nothing
        if [[ -n "$ROOT_BY" ]]; then
            root_fix="Remove PermitRootLogin from ${ROOT_BY}: server-prep's PermitRootLogin no + Match Address block then decides (see ssh.dropin_override)"
        else
            root_fix="Set PermitRootLogin no in /etc/ssh/sshd_config.d/00-hardening.conf"
        fi
        result ssh.root_login FAIL "SSH root login" "Root login with password is allowed (PermitRootLogin ${ROOT_EXT:-yes}${ROOT_BY_MSG})" \
            "$root_fix"
    fi

    if [[ "${PASS_EXT,,}" == "no" ]]; then
        result ssh.password_auth PASS "SSH password authentication" "Disabled - key-based authentication only"
    else
        result ssh.password_auth FAIL "SSH password authentication" "Password authentication is enabled - brute-force target" \
            "PasswordAuthentication no (after installing your SSH key)"
    fi

    if [[ "${KBD,,}" == "yes" && "${USEPAM,,}" == "yes" ]]; then
        result ssh.kbd_interactive WARN "SSH keyboard-interactive" "Enabled with PAM - may still allow password prompts" "KbdInteractiveAuthentication no"
    else
        result ssh.kbd_interactive PASS "SSH keyboard-interactive" "Disabled"
    fi

    if [[ " $SSH_PORTS " == *" 22 "* ]]; then
        result ssh.port WARN "SSH port" "SSH listens on 22 (${SSH_PORTS}) - receives all automated scans" "Port <other> in sshd config + firewall rule"
    else
        result ssh.port PASS "SSH port" "SSH listens on non-default port(s): ${SSH_PORTS}"
    fi

    if [[ "${MAXAUTH:-6}" =~ ^[0-9]+$ && ${MAXAUTH:-6} -le 4 ]]; then
        result ssh.max_auth PASS "SSH MaxAuthTries" "MaxAuthTries=${MAXAUTH}"
    else
        result ssh.max_auth WARN "SSH MaxAuthTries" "MaxAuthTries=${MAXAUTH:-6} (recommended <= 4)" "MaxAuthTries 3"
    fi

    if [[ "${X11,,}" == "yes" ]]; then
        result ssh.x11 WARN "SSH X11 forwarding" "X11Forwarding is enabled" "X11Forwarding no"
    else
        result ssh.x11 PASS "SSH X11 forwarding" "Disabled"
    fi

    if [[ -n "$ALLOWU" ]]; then
        result ssh.allow_users PASS "SSH user allow-list" "Only listed users can log in ($(echo "$ALLOWU" | cut -c1-120))"
    else
        result ssh.allow_users WARN "SSH user allow-list" "No AllowUsers/AllowGroups - every account with a key can log in" "AllowUsers <admin> root@<trusted-ip>"
    fi

    # step: users
    if [[ $IS_ROOT -eq 1 && -s /root/.ssh/authorized_keys ]]; then
        nkeys=$(grep -cE '^[^#[:space:]]' /root/.ssh/authorized_keys || true)
        nfrom=$(grep -cE '^[^#]*from="' /root/.ssh/authorized_keys || true)
        if [[ "$ROOT_EXT" != "no" && $nfrom -lt $nkeys ]]; then
            result ssh.root_keys WARN "Root authorized_keys" "${nkeys} key(s), $((nkeys-nfrom)) without from= restriction" 'Prefix keys with from="<panel-ip>"'
        else
            result ssh.root_keys PASS "Root authorized_keys" "${nkeys} key(s) (${nfrom} restricted with from=)"
        fi
    fi

    # step: ssh
    # sshd keeps the first value it reads: a file read before 00-server-prep.conf decides (issue #204).
    # Without root, a sshd_config.d of mode 0711 hides its drop-ins, and one of mode 0700 hides
    # 00-server-prep.conf too: whether the SSH step ran cannot be told then either.
    if [[ -d /etc/ssh/sshd_config.d && ! -x /etc/ssh/sshd_config.d ]] ||
        [[ -r /etc/ssh/sshd_config.d/00-server-prep.conf && ! -r /etc/ssh/sshd_config.d ]]; then
        result ssh.dropin_override INFO "SSH settings override" "Cannot list the files in /etc/ssh/sshd_config.d, so a drop-in read before 00-server-prep.conf cannot be seen$(need_root_note)"
    elif [[ ! -e /etc/ssh/sshd_config.d/00-server-prep.conf ]]; then
        result ssh.dropin_override INFO "SSH settings override" "No /etc/ssh/sshd_config.d/00-server-prep.conf: server-prep's SSH step has not run here"
    elif [[ ! -r /etc/ssh/sshd_config.d/00-server-prep.conf ]]; then
        result ssh.dropin_override INFO "SSH settings override" "Cannot read /etc/ssh/sshd_config.d/00-server-prep.conf$(need_root_note)"
    elif [[ $SSH_OVR == *$'\t'Include$'\t'* ]]; then
        result ssh.dropin_override WARN "SSH settings override" "$(sshd_override_text <<<"$SSH_OVR")" \
            "Add the line 'Include /etc/ssh/sshd_config.d/*.conf' at the top of /etc/ssh/sshd_config, then: sudo sshd -t && sudo systemctl reload ssh"
    elif [[ -n "$SSH_OVR" ]]; then
        ovr_files="$(awk -F'\t' '!seen[$1]++ { printf "%s%s", (n++ ? ", " : ""), $1 }' <<<"$SSH_OVR")"
        result ssh.dropin_override WARN "SSH settings override" "$(sshd_override_text <<<"$SSH_OVR")" \
            "Remove these settings from ${ovr_files} (or the whole file if a panel wrote it, such as 00-dokploy.conf), then: sudo sshd -t && sudo systemctl reload ssh"
    else
        result ssh.dropin_override PASS "SSH settings override" "No file read before 00-server-prep.conf changes its login settings$(need_root_note)"
    fi
fi

# ----------------------------------------------------------------------------
# Firewall & network exposure
# ----------------------------------------------------------------------------
section firewall "Firewall & network exposure"

# step: firewall
UFW_ACTIVE=0
UFW_STATUS=""
if have ufw && [[ $IS_ROOT -eq 1 ]]; then
    UFW_STATUS=$(ufw status verbose 2>/dev/null || true)
    if grep -q "^Status: active" <<<"$UFW_STATUS"; then
        UFW_ACTIVE=1
        if grep -qE "^Default:.*deny \(incoming\)|^Default:.*reject \(incoming\)" <<<"$UFW_STATUS"; then
            result fw.status PASS "Firewall (UFW)" "Active, incoming traffic denied by default"
        else
            result fw.status WARN "Firewall (UFW)" "Active but the default incoming policy is not deny" "sudo ufw default deny incoming"
        fi
    else
        # not a bare "sudo ufw enable": a deny of the operator's that comes before the SSH rules would then
        # refuse new SSH logins. The firewall step names such a rule and leaves UFW off, and its to-do says
        # when the operator can turn UFW on themselves: that rule refuses them on purpose (issue #247).
        result fw.status FAIL "Firewall (UFW)" "UFW is installed but inactive - every listening port is reachable" \
            "sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --dry-run, then without --dry-run: it turns UFW on, or names the UFW rule that would refuse new SSH logins and leaves UFW off. Not a bare sudo ufw enable before: such a rule would then lock SSH out, unless it is there on purpose and another SSH rule lets you in (the firewall step's to-do names it)"
    fi
elif have ufw; then
    result fw.status WARN "Firewall (UFW)" "Cannot read UFW status without root"
elif have nft && [[ $IS_ROOT -eq 1 ]] && nft list ruleset 2>/dev/null | grep -qE 'hook input .*policy drop'; then
    UFW_ACTIVE=1
    result fw.status PASS "Firewall (nftables)" "nftables input chain with drop policy found"
else
    result fw.status FAIL "Firewall" "No active firewall detected" "sudo apt install ufw && sudo ufw enable"
fi

# docker_user_filtered [6]: reads `iptables -S DOCKER-USER` on stdin, or `ip6tables -S DOCKER-USER`
# with 6. Succeeds only when the chain jumps to -j ufw-user-forward (the rule ufw_docker_rules in
# server-prep.sh checks) AND to -j ufw-docker-logging-deny. ufw-docker loads both in one block: with
# only one of them, the ports that UFW does not allow still reach the containers. Its IPv6 block (in
# after6.rules) names them ufw6-user-forward and ufw6-docker-logging-deny. CrowdSec bouncer rules or
# manual DROP bans alone do not count. Quoted strings (rule comments) are removed first so they
# cannot fake a jump; the sed is the same as strip_rule_comments in server-prep.sh.
docker_user_filtered() {
    local rules p=ufw
    [[ ${1:-4} == 6 ]] && p=ufw6
    rules=$(sed -E 's/"([^"\\]|\\.)*"//g')
    grep -qE -- '^-A DOCKER-USER( .*)? -j '"$p"'-user-forward( |$)' <<<"$rules" &&
        grep -qE -- '^-A DOCKER-USER( .*)? -j '"$p"'-docker-logging-deny( |$)' <<<"$rules"
}

# docker_ipv6_networks: the names of the Docker networks with IPv6 on, one per line. Docker forwards
# a port published on such a network to the container over IPv6 through its ip6tables rules.
docker_ipv6_networks() {
    local nets
    mapfile -t nets < <(docker network ls -q 2>/dev/null)
    [[ ${#nets[@]} -gt 0 ]] || return 0
    docker network inspect -f '{{if .EnableIPv6}}{{.Name}}{{end}}' "${nets[@]}" 2>/dev/null | grep -v '^$'
}

# step: firewall
# Is Docker prevented from bypassing the firewall?
DOCKER_ACTIVE=0
DOCKER_PROTECTED=1
if have docker && systemctl is-active --quiet docker 2>/dev/null; then
    DOCKER_ACTIVE=1
    if [[ $IS_ROOT -eq 1 ]]; then
        if [[ -f /etc/docker/daemon.json ]] && grep -qE '"iptables"[[:space:]]*:[[:space:]]*false' /etc/docker/daemon.json; then
            result fw.docker_bypass PASS "Docker vs firewall" "Docker iptables management disabled (iptables=false)"
        else
            # IPv4, and IPv6 when ip6tables has a DOCKER-USER chain: Docker creates it when it manages
            # ip6tables (the default since Docker 27, unless daemon.json sets "ip6tables": false), and
            # UFW fills it from after6.rules only with IPV6=yes in /etc/default/ufw.
            DB_MISSING=""; DB_V6=0; DB_V6NETS=""
            iptables -S DOCKER-USER 2>/dev/null | docker_user_filtered || DB_MISSING="IPv4"
            if ! grep -qsE '"ip6tables"[[:space:]]*:[[:space:]]*false' /etc/docker/daemon.json \
                && DB_RULES6=$(ip6tables -S DOCKER-USER 2>/dev/null); then
                DB_V6=1
                docker_user_filtered 6 <<<"$DB_RULES6" || DB_MISSING+="${DB_MISSING:+ and }IPv6"
            fi
            [[ $DB_MISSING == *IPv6* ]] && DB_V6NETS=$(docker_ipv6_networks | paste -sd ' ' -)
            DB_FIX="sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --yes (installs the ufw-docker rules)"
            if [[ $DB_MISSING == *IPv6* ]] && grep -qsE '^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*"?no' /etc/default/ufw; then
                DB_FIX="UFW has IPV6=no, so it never loads ufw-docker's IPv6 rules: set IPV6=yes in /etc/default/ufw, run sudo ufw disable && sudo ufw --force enable, then sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --yes (checks the IPv6 rules and puts back the CrowdSec bouncer's DOCKER-USER rule, which the disable removes)"
            fi
            if [[ -z $DB_MISSING ]]; then
                if [[ $DB_V6 -eq 1 ]]; then
                    result fw.docker_bypass PASS "Docker vs firewall" "DOCKER-USER sends published container ports through UFW over IPv4 and IPv6 (ufw-docker rules)"
                else
                    result fw.docker_bypass PASS "Docker vs firewall" "DOCKER-USER sends published container ports through UFW (ufw-docker rules; IPv4 only, Docker manages no IPv6 rules here)"
                fi
            elif [[ $DB_MISSING == IPv6 && -z $DB_V6NETS ]]; then
                # no network has IPv6 yet, so no port is forwarded over IPv6, but a panel can create one
                result fw.docker_bypass WARN "Docker vs firewall" "ufw-docker rules missing or incomplete in the IPv6 DOCKER-USER chain (ip6tables): no Docker network has IPv6 yet, but ports published on one (Coolify 4.7.7+ creates them) would bypass UFW over IPv6" "$DB_FIX"
            else
                DOCKER_PROTECTED=0
                if [[ $UFW_ACTIVE -eq 1 ]]; then
                    result fw.docker_bypass FAIL "Docker vs firewall" "Published container ports bypass UFW over $DB_MISSING (ufw-docker rules missing or incomplete in DOCKER-USER; CrowdSec or DROP rules alone do not count)${DB_V6NETS:+. Docker networks with IPv6: $DB_V6NETS}" \
                        "$DB_FIX"
                else
                    result fw.docker_bypass WARN "Docker vs firewall" "ufw-docker rules missing or incomplete in DOCKER-USER for $DB_MISSING (and no active firewall)"
                fi
            fi
        fi
    else
        result fw.docker_bypass WARN "Docker vs firewall" "Cannot inspect iptables without root"
    fi
fi

# ufw_rule_fields LINE: splits one rule line of `ufw status [verbose]` into the globals UFW_R_TO,
# UFW_R_FROM, UFW_R_IFACE and UFW_R_DST. Fails for lines that are not ALLOW/LIMIT rules (DENY, REJECT)
# and for route (FWD) and outgoing (OUT) rules, found by the word after the action, so a profile label
# such as (FWD Proxy) still counts. It sets globals instead of printing, so callers need no subshell.
# ufw prints To with "%-26s ", so a To value of 26 characters or more (80,443/tcp (Nginx Full (v6)))
# has only one space before the action. To never holds "#", which starts a rule comment, so a comment
# cannot move the split. Profile rules lose their label: 22/tcp (OpenSSH) and 22/tcp (OpenSSH (v6))
# give 22/tcp, the ports ufw loaded for that profile. A bare profile name (plain `ufw status`) is
# kept as it is. A rule to one address (`ufw allow to 203.0.113.10 port 80 proto tcp`) prints that
# address first in To: 203.0.113.10 80/tcp, 2001:db8::1 2222/tcp, 192.168.1.50/tcp for a whole
# protocol, a bare 192.168.1.50 for everything, or 203.0.113.0/24 80/tcp for a network. The address
# (with its /prefix) goes to UFW_R_DST and UFW_R_TO keeps the port spec or profile, or Anywhere/PROTO
# or Anywhere when there is none, so the port is matched as for a rule to any address. UFW_R_DST is
# empty for a rule to any address. An IPv6 address needs two colons and no comma, so a port range
# (60000:61000/tcp, 1000:2000,3000:4000/tcp) is never taken for one. ufw keeps a dotted netmask only
# when it is not a prefix (203.0.113.0/255.255.0.255): such a To value is left whole and matches nothing.
ufw_rule_fields() {
    local line="$1" rule_re='^([^#]*[^#[:space:]])[[:space:]]+(ALLOW|LIMIT)[[:space:]]+(IN[[:space:]]+)?(.+)$'
    local iface_re='^(.+) on ([^[:space:]()]+)$' label_re='^(.+[^[:space:]]) \([A-Za-z0-9][A-Za-z0-9 _.+-]*( \(v6\))?\)$'
    # Groups: 1 the address (IPv4, or IPv6 with two colons or more), 2 an optional /prefix (digits),
    # 3 a /proto (starts with a letter, so it is never a prefix) or " SPEC", 4 that SPEC.
    local dst_re='^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|[0-9A-Fa-f]*:[0-9A-Fa-f:]*:[0-9A-Fa-f.:]*)(/[0-9]+)?(/[a-z][a-z0-9]*| (.+))?$'
    [[ "$line" =~ $rule_re ]] || return 1
    # A glob, not =~, so BASH_REMATCH keeps the groups read below.
    [[ -z "${BASH_REMATCH[3]}" && ( "${BASH_REMATCH[4]}" == FWD[[:space:]]* || "${BASH_REMATCH[4]}" == OUT[[:space:]]* ) ]] && return 1
    UFW_R_TO="${BASH_REMATCH[1]}"; UFW_R_FROM="${BASH_REMATCH[4]}"; UFW_R_IFACE=""; UFW_R_DST=""
    UFW_R_FROM="${UFW_R_FROM%"${UFW_R_FROM##*[![:space:]]}"}"
    # " on <iface>" comes last, after the label and after " (v6)". Anchored at the end with no spaces
    # or parentheses, so a profile name such as "Web on Demand" stays inside its label.
    if [[ "$UFW_R_TO" =~ $iface_re ]]; then
        UFW_R_TO="${BASH_REMATCH[1]}"; UFW_R_IFACE="${BASH_REMATCH[2]}"
    fi
    UFW_R_TO="${UFW_R_TO% (v6)}"; UFW_R_FROM="${UFW_R_FROM% (v6)}"
    if [[ "$UFW_R_TO" =~ $label_re ]]; then
        UFW_R_TO="${BASH_REMATCH[1]}"
    fi
    # After the label, so 203.0.113.10 22/tcp (OpenSSH) gives 203.0.113.10 and 22/tcp.
    if [[ "$UFW_R_TO" =~ $dst_re ]]; then
        UFW_R_DST="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
        case "${BASH_REMATCH[3]}" in
            /*) UFW_R_TO="Anywhere${BASH_REMATCH[3]}" ;;
            ' '*) UFW_R_TO="${BASH_REMATCH[4]}" ;;
            *) UFW_R_TO=Anywhere ;;
        esac
    fi
    return 0
}

# ufw_spec_match SPEC PORT PROTO: does a UFW port spec such as 22, 22/tcp, 80,443/tcp or
# 60000:61000/udp cover PORT/PROTO? No protocol means tcp and udp. Anything else (an address,
# a profile name) fails before any arithmetic, so a value read from ufw never reaches (( )).
ufw_spec_match() {
    local spec_re='^([0-9]+(:[0-9]+)?(,[0-9]+(:[0-9]+)?)*)(/([a-z0-9]+))?$' p s
    [[ "$1" =~ $spec_re ]] || return 1
    p="${BASH_REMATCH[6]:-any}"
    [[ "$p" == any || "$p" == "$3" ]] || return 1
    local IFS=','
    for s in ${BASH_REMATCH[1]}; do
        (( 10#$2 >= 10#${s%%:*} && 10#$2 <= 10#${s##*:} )) && return 0
    done
    return 1
}

# Profile name -> space-separated port entries from `ufw app info`, filled once per run.
declare -A UFW_APP_PORTS=()

# ufw_app_lookup NAME: for a bare profile name as plain `ufw status` prints it ("OpenSSH",
# "Nginx Full"), stores the profile's port entries from `ufw app info` in UFW_APP_PORTS[NAME], once
# per name. Fails when NAME is not a profile name (a port spec, Anywhere, an address). A missing or
# deleted profile stores no ports, so its rule matches no port. This path is defensive: the audit
# reads `ufw status verbose`, which always prints the loaded ports (22/tcp (OpenSSH)) and never a
# bare name, so the verbose form does not depend on it and ufw_cache_apps finds nothing to look up.
# Only the indented port lines are read, so the translated "Port:"/"Ports:" label does not matter.
# The name is always quoted, never evaluated.
ufw_app_lookup() {
    local name="$1" line ports="" name_re='^[A-Za-z0-9][A-Za-z0-9 _.+-]*$'
    local port_re='^[[:space:]]+([0-9][0-9,:]*(/[a-z0-9]+)?)[[:space:]]*$'
    # A letter keeps addresses (192.168.1.50) out, and "all" would list every profile.
    [[ "$name" =~ $name_re && "$name" == *[A-Za-z]* && "$name" != Anywhere && "$name" != all ]] || return 1
    [[ -n "${UFW_APP_PORTS[$name]+x}" ]] && return 0
    while IFS= read -r line; do
        [[ "$line" =~ $port_re ]] && ports+="${BASH_REMATCH[1]} "
    done < <(LC_ALL=C ufw app info "$name" 2>/dev/null)
    UFW_APP_PORTS[$name]="$ports"
    return 0
}

# ufw_cache_apps: looks up each bare profile name of UFW_STATUS once, in the main shell, so the
# $(ufw_port_access ...) subshells of the exposure loop find it in UFW_APP_PORTS.
ufw_cache_apps() {
    local line
    [[ $UFW_ACTIVE -eq 1 && -n "$UFW_STATUS" ]] || return 0
    while IFS= read -r line; do
        ufw_rule_fields "$line" && ufw_app_lookup "$UFW_R_TO"
    done < <(sed -n '/^--/,$p' <<<"$UFW_STATUS" | tail -n +2)
    return 0
}

# addr_hex ADDR: sets the global ADDR_HEX to ADDR as lower-case hex digits: 8 for IPv4 (203.0.113.10
# gives cb00710a) and 32 for IPv6, with each group padded to 4 digits, "::" filled with zero groups
# and an IPv4 tail (::ffff:203.0.113.10) turned into two groups. Two spellings of one IPv6 address
# then compare equal, the length gives the family, and hex_prefix_eq compares the first bits of a
# network. Fails, with ADDR_HEX empty, for anything else. A global, not an echo, so callers need no
# subshell.
addr_hex() {
    local a="${1,,}" digits="" head tail g i fill v4_re='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$'
    local -a groups=() tgroups=()
    ADDR_HEX=""
    if [[ "$a" =~ $v4_re ]]; then
        for i in 1 2 3 4; do
            (( 10#${BASH_REMATCH[i]} <= 255 )) || return 1
        done
        printf -v ADDR_HEX '%02x%02x%02x%02x' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" \
            "$((10#${BASH_REMATCH[3]}))" "$((10#${BASH_REMATCH[4]}))"
        return 0
    fi
    [[ "$a" == *:* && "$a" =~ ^[0-9a-f:.]+$ ]] || return 1
    if [[ "${a##*:}" == *.* ]]; then
        addr_hex "${a##*:}" || return 1
        a="${a%:*}:${ADDR_HEX:0:4}:${ADDR_HEX:4:4}"; ADDR_HEX=""
    fi
    [[ "$a" != *.* ]] || return 1
    # One colon at either end is only valid as part of "::".
    [[ ( "$a" != :* || "$a" == ::* ) && ( "$a" != *: || "$a" == *:: ) ]] || return 1
    if [[ "$a" == *::* ]]; then
        head="${a%%::*}"; tail="${a#*::}"
        [[ "$tail" != *::* ]] || return 1
        IFS=: read -ra groups <<<"$head"
        IFS=: read -ra tgroups <<<"$tail"
        fill=$(( 8 - ${#groups[@]} - ${#tgroups[@]} ))
        (( fill >= 1 )) || return 1
        for (( i = 0; i < fill; i++ )); do groups+=(0); done
        groups+=("${tgroups[@]}")
    else
        IFS=: read -ra groups <<<"$a"
    fi
    [[ ${#groups[@]} -eq 8 ]] || return 1
    for g in "${groups[@]}"; do
        [[ "$g" =~ ^[0-9a-f]{1,4}$ ]] || return 1
        printf -v g '%04x' "$((16#$g))"
        digits+="$g"
    done
    ADDR_HEX="$digits"
    return 0
}

# hex_prefix_eq A B BITS: are A and B, two addr_hex values, of the same family (length), and do they
# start with the same BITS bits? BITS must not be more than the address has.
hex_prefix_eq() {
    local a="$1" b="$2" n=$(( $3 / 4 )) r=$(( $3 % 4 ))
    [[ ${#a} -eq ${#b} && "${a:0:n}" == "${b:0:n}" ]] || return 1
    (( r == 0 )) && return 0
    (( (16#${a:n:1} >> (4 - r)) == (16#${b:n:1} >> (4 - r)) ))
}

# The server's own addresses, as addr_hex values between spaces. Filled once per run by ufw_cache_addrs.
UFW_OWN_ADDRS=" "

# ufw_cache_addrs: reads the server's own addresses once, in the main shell, with `ip -o addr show`,
# so the $(ufw_port_access ...) subshells of the exposure loop find them in UFW_OWN_ADDRS. Private and
# tailnet addresses count too: behind 1:1 NAT or a port forward, the internet reaches the server on a
# private address. Loopback and link-local (fe80::/10) addresses are left out, as no packet from
# outside the server (loopback) or from beyond its link (link-local) reaches them: a rule to one then
# opens nothing, like a rule to an address the server does not have, and a socket bound to a
# link-local address is already listed as LAN only by classify_addr. Without `ip` the list stays
# empty, and a rule to an address then only counts for a socket bound to that address. The list is
# reset first, so a second call adds nothing twice. Field 3 is inet or inet6, field 4 the address
# with its prefix (or alone, before "peer" on a point-to-point link).
ufw_cache_addrs() {
    local fam addr
    UFW_OWN_ADDRS=" "
    [[ $UFW_ACTIVE -eq 1 && -n "$UFW_STATUS" ]] || return 0
    have ip || return 0
    while read -r _ _ fam addr _; do
        [[ "$fam" == inet || "$fam" == inet6 ]] || continue
        addr="${addr%%/*}"
        [[ "$addr" != 127.* && "$addr" != ::1 ]] || continue
        addr_hex "$addr" || continue
        # Link-local: fe80::/10, the first 10 bits, so fe80 to febf in any spelling.
        [[ ${#ADDR_HEX} -ne 32 || "${ADDR_HEX:0:3}" != fe[89ab] ]] || continue
        UFW_OWN_ADDRS+="$ADDR_HEX "
    done < <(ip -o addr show 2>/dev/null)
    return 0
}

# ufw_dst_open DST SCOPE: does a rule to DST (UFW_R_DST: one address, or a network such as
# 203.0.113.0/24 or 2001:db8::/64) reach a socket that listens on SCOPE? SCOPE is "all" for a socket
# on every IPv4 and IPv6 address (::, * or an address that cannot be read), "v4" for one on every
# IPv4 address (0.0.0.0), or else the addr_hex of the one address the socket listens on. For all and
# v4, DST must cover one of the server's own addresses (UFW_OWN_ADDRS) that the socket receives, so
# an IPv4 rule never reaches a socket on [2001:db8::1] and an IPv6 rule never reaches one on 0.0.0.0.
# Fails for an address or a network the server does not have, and for a DST it cannot read.
ufw_dst_open() {
    local bits own
    addr_hex "${1%/*}" || return 1
    bits=$(( ${#ADDR_HEX} * 4 ))
    if [[ "$1" == */* ]]; then
        [[ "${1##*/}" =~ ^[0-9]{1,3}$ ]] || return 1
        (( 10#${1##*/} <= bits )) || return 1
        bits=$(( 10#${1##*/} ))
    fi
    case "$2" in
        all|v4) ;;
        # A socket can only bind to an address the server has.
        *) hex_prefix_eq "$2" "$ADDR_HEX" "$bits"; return ;;
    esac
    for own in $UFW_OWN_ADDRS; do
        [[ "$2" == all || ${#own} -eq 8 ]] || continue
        hex_prefix_eq "$own" "$ADDR_HEX" "$bits" && return 0
    done
    return 1
}

# ufw_port_access PORT PROTO [LISTEN]: is PORT/PROTO allowed from "Anywhere"? echo
# any|restricted|none, or nofw when UFW is inactive or its rules cannot be read (no root, nftables
# only). LISTEN is the address the socket listens on, as ss prints it (0.0.0.0, [::], *,
# 203.0.113.10, [2001:db8::1], with or without a %interface); left out, it means every address.
# Rules added through an application profile count by their ports (22/tcp (OpenSSH), or the bare
# name OpenSSH looked up in UFW_APP_PORTS). A rule for a whole protocol (`ufw allow proto tcp from
# any to any`) prints Anywhere/tcp in To and From, and covers every port of that protocol. A rule to
# an address or a network (UFW_R_DST) counts like a rule to Anywhere when it reaches the socket
# (ufw_dst_open): when it covers one of the server's own addresses that the socket listens on, or
# any of them for a socket on every address. Otherwise it matches nothing. An interface or a source
# other than Anywhere gives restricted.
ufw_port_access() {
    local port="$1" proto="$2" listen="${3:-*}" scope=all line e matched best="none"
    [[ $UFW_ACTIVE -eq 1 && -n "$UFW_STATUS" ]] || { echo "nofw"; return; }
    # As ss prints it: the interface first (0.0.0.0%eth0, [fe80::1]%eth0), then the brackets.
    listen="${listen%%\%*}"; listen="${listen#[}"; listen="${listen%]}"
    # :: and * can receive IPv4 too (a dual-stack socket), so they keep scope=all.
    if [[ "$listen" == 0.0.0.0 ]]; then
        scope=v4
    elif [[ "$listen" != :: && "$listen" != '*' ]] && addr_hex "$listen"; then
        scope="$ADDR_HEX"
        # An IPv4-mapped socket (::ffff:203.0.113.10) receives IPv4 for that address.
        [[ "$scope" == 00000000000000000000ffff* ]] && scope="${scope:24}"
    fi
    while IFS= read -r line; do
        ufw_rule_fields "$line" || continue
        [[ -z "$UFW_R_DST" ]] || ufw_dst_open "$UFW_R_DST" "$scope" || continue
        matched=0
        if [[ "$UFW_R_TO" == Anywhere || "$UFW_R_TO" == "Anywhere/$proto" ]] ||
            ufw_spec_match "$UFW_R_TO" "$port" "$proto"; then
            matched=1
        elif ufw_app_lookup "$UFW_R_TO"; then
            for e in ${UFW_APP_PORTS[$UFW_R_TO]:-}; do
                ufw_spec_match "$e" "$port" "$proto" && matched=1
            done
        fi
        [[ $matched -eq 1 ]] || continue
        if [[ -z "$UFW_R_IFACE" && "$UFW_R_FROM" == Anywhere* ]]; then echo "any"; return; fi
        best="restricted"
    done < <(sed -n '/^--/,$p' <<<"$UFW_STATUS" | tail -n +2)
    echo "$best"
}

# The usual ports of panel dashboards and databases (issue #262). Whoever reaches a fresh panel's
# sign-up page first becomes its admin, with root on the server, and bots scan these ports all day.
# The same list and function in server-prep.sh (EXTRA_PORTS warnings): tests/sensitive-ports.sh checks it.
SENSITIVE_PORTS="3000 3306 5432 6001 6002 6379 8000 8086 9200 27017"
sensitive_port_name() {   # sensitive_port_name PORT: what usually listens on a port of SENSITIVE_PORTS
    case "$1" in
        3000) echo "Dokploy's dashboard, or Grafana" ;;
        3306) echo "MySQL or MariaDB" ;;
        5432) echo "PostgreSQL" ;;
        6001) echo "Coolify's realtime server" ;;
        6002) echo "Coolify's terminal server" ;;
        6379) echo "Redis" ;;
        8000) echo "Coolify's dashboard" ;;
        8086) echo "InfluxDB" ;;
        9200) echo "Elasticsearch or OpenSearch" ;;
        27017) echo "MongoDB" ;;
        *) return 1 ;;
    esac
}

classify_addr() {
    local a="$1"
    a="${a#[}"; a="${a%]}"; a="${a%%%*}"
    case "$a" in
        0.0.0.0|::|'*') echo all ;;
        127.*|::1) echo local ;;
        100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*|fd7a:115c:a1e0:*) echo tailnet ;;
        10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|fe80:*|fd*|fc*) echo private ;;
        *) echo specific ;;
    esac
}

if have ss; then
    EXPOSED=(); FILTERED=(); LOCALONLY=(); PRIVATE=(); XPORTS=()
    declare -A SEEN=() XRANK=() XLABEL=()
    DOCKER_PORTS=" "
    if [[ $DOCKER_ACTIVE -eq 1 && $IS_ROOT -eq 1 ]]; then
        DOCKER_PORTS+=$(docker ps --format '{{.Ports}}' 2>/dev/null | grep -oE '(0\.0\.0\.0|\[::\]|::):[0-9]+->' | grep -oE ':[0-9]+->' | tr -d ':>-' | sort -un | tr '\n' ' ')
    fi
    # Profile names and the server's own addresses are read here, in the main shell, because
    # ufw_port_access runs in $(...).
    ufw_cache_apps
    ufw_cache_addrs
    while read -r local proc; do
        port="${local##*:}"; addr="${local%:*}"
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        cls=$(classify_addr "$addr")
        name=$(grep -oE '\("[^"]+"' <<<"$proc" | head -1 | tr -d '("')
        key="${port}"
        case "$cls" in
            local) [[ -n "${SEEN[l$key]:-}" ]] || LOCALONLY+=("$port"); SEEN[l$key]=1; continue ;;
            tailnet|private) [[ -n "${SEEN[p$key]:-}" ]] || PRIVATE+=("$port${name:+($name)}"); SEEN[p$key]=1; continue ;;
        esac
        # A rule to one address opens the port only on the sockets that receive that address, so
        # each socket of a port is checked and the port keeps its most open result (3 exposed,
        # 2 restricted, 1 firewalled), with the label of the first socket that gave it. A port already
        # exposed needs no other check.
        [[ ${XRANK[$port]:-0} -lt 3 ]] || continue
        label="$name"
        if [[ "$DOCKER_PORTS" == *" $port "* ]]; then
            # Chosen by port, so every socket of a published port comes here, in any order of ss. Its
            # rank depends on the port and the FWD rules, never on the socket: it is ranked once.
            [[ -n "${XRANK[$port]:-}" ]] && continue
            label=docker
            if [[ $DOCKER_PROTECTED -eq 0 ]]; then rank=3; label="docker,bypasses fw"
            elif grep -qE "^${port}(/tcp)?[[:space:]].*ALLOW FWD[[:space:]]+Anywhere" <<<"$UFW_STATUS"; then rank=3
            else rank=1
            fi
        else
            case "$(ufw_port_access "$port" tcp "$addr")" in
                any|nofw) rank=3 ;;
                restricted) rank=2 ;;
                *) rank=1 ;;
            esac
        fi
        [[ -n "${XRANK[$port]:-}" ]] || XPORTS+=("$port")
        if (( rank > ${XRANK[$port]:-0} )); then
            XRANK[$port]=$rank; XLABEL[$port]="$label"
        fi
    done < <(ss -H -ltnp 2>/dev/null | awk '{print $4, $6}')
    for port in "${XPORTS[@]}"; do
        label="${XLABEL[$port]}"
        case "${XRANK[$port]}" in
            3) EXPOSED+=("$port${label:+($label)}") ;;
            2) FILTERED+=("$port${label:+($label)},restricted") ;;
            *) FILTERED+=("$port${label:+($label)}") ;;
        esac
    done

    n=${#EXPOSED[@]}
    detail="internet-exposed: ${EXPOSED[*]:-none}; firewalled: ${FILTERED[*]:-none}; tailnet/LAN only: ${PRIVATE[*]:-none}; localhost only: ${LOCALONLY[*]:-none}"
    if [[ $n -lt $EXPOSED_WARN ]]; then
        result net.exposure PASS "Exposed TCP ports" "$n exposed - $detail"
    elif [[ $n -lt $EXPOSED_FAIL ]]; then
        result net.exposure WARN "Exposed TCP ports" "$n exposed - $detail" "Close unneeded ports or restrict them in UFW"
    else
        result net.exposure FAIL "Exposed TCP ports" "$n exposed - $detail" "Close unneeded ports or restrict them in UFW"
    fi

    # A panel dashboard or a database that the internet reaches, with the ranks of net.exposure (issue #262):
    # an EXTRA_PORTS entry opens it past ufw-docker too. A WARN, so the minutes before the dashboard gets
    # its domain still give 0 FAIL.
    SENSITIVE=()
    for port in "${XPORTS[@]}"; do
        [[ ${XRANK[$port]} -eq 3 ]] && name="$(sensitive_port_name "$port")" || continue
        label="${XLABEL[$port]}"
        SENSITIVE+=("$port (usually $name${label:+, $label})")
    done
    # step: firewall
    if [[ ${#SENSITIVE[@]} -eq 0 ]]; then
        result net.sensitive_ports PASS "Panel and database ports" "None of ${SENSITIVE_PORTS// /, } is internet-exposed$(need_root_note)"
    else
        detail="$(printf '%s; ' "${SENSITIVE[@]}")"
        result net.sensitive_ports WARN "Panel and database ports" "Internet-exposed: ${detail%; }$(need_root_note)" \
            "Reach a dashboard through a domain on 443, Tailscale or an SSH tunnel, and a database from the containers or Tailscale. Remove these ports from EXTRA_PORTS and re-run the firewall step, or delete their UFW rules (sudo ufw status numbered)"
    fi
fi

# ----------------------------------------------------------------------------
# Intrusion prevention
# ----------------------------------------------------------------------------
section ips "Intrusion prevention"

# step: ips
F2B=0; CS=0
if have fail2ban-client || dpkg-query -W fail2ban >/dev/null 2>&1; then
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        F2B=2
        banned=""
        [[ $IS_ROOT -eq 1 ]] && banned=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{gsub(/ /,"",$2); print $2}')
        result ips.fail2ban PASS "fail2ban" "Running${banned:+ - ${banned} IP(s) currently banned in sshd jail}"
    else
        F2B=1
        result ips.fail2ban WARN "fail2ban" "Installed but not running" "sudo systemctl enable --now fail2ban"
    fi
fi
if have cscli || systemctl cat crowdsec >/dev/null 2>&1; then
    if systemctl is-active --quiet crowdsec 2>/dev/null; then
        CS=2
        dec=""
        [[ $IS_ROOT -eq 1 ]] && dec=$(cscli decisions list -o raw 2>/dev/null | tail -n +2 | wc -l)
        result ips.crowdsec PASS "CrowdSec" "Running${dec:+ - ${dec} active local decision(s)}"
        if systemctl list-units --type=service --state=running 2>/dev/null | grep -q 'crowdsec-firewall-bouncer'; then
            # A UFW reload empties DOCKER-USER and drops the bouncer's jump until the bouncer restarts.
            if [[ $DOCKER_ACTIVE -eq 1 && $IS_ROOT -eq 1 ]] \
                && grep -Eqs '^mode:[[:space:]]*iptables' /etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml \
                && grep -Eqs '^[[:space:]]*-[[:space:]]*DOCKER-USER' /etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml \
                && ! iptables -S DOCKER-USER 2>/dev/null | grep -qi crowdsec; then
                result ips.crowdsec_bouncer WARN "CrowdSec bouncer" "Running, but not in the DOCKER-USER chain: bans do not cover container ports" \
                    "sudo systemctl restart crowdsec-firewall-bouncer"
            else
                result ips.crowdsec_bouncer PASS "CrowdSec bouncer" "Firewall bouncer is running (bans are enforced)"
            fi
        else
            result ips.crowdsec_bouncer FAIL "CrowdSec bouncer" "No firewall bouncer running - CrowdSec detects but does not block" \
                "sudo apt install crowdsec-firewall-bouncer-iptables"
        fi
    else
        CS=1
        result ips.crowdsec WARN "CrowdSec" "Installed but not running" "sudo systemctl enable --now crowdsec"
    fi
fi
if [[ $F2B -eq 0 && $CS -eq 0 ]]; then
    result ips.any FAIL "Intrusion prevention" "Neither fail2ban nor CrowdSec is installed" "sudo apt install fail2ban (and/or CrowdSec)"
elif [[ $F2B -eq 2 || $CS -eq 2 ]]; then
    result ips.any PASS "Intrusion prevention" "At least one IPS is active"
else
    result ips.any WARN "Intrusion prevention" "IPS installed but not running"
fi

# fail2ban [sshd] jail must watch the port sshd really listens on
# jail_option_set SECTION OPTION: "FILE<TAB>VALUE" for the file that sets OPTION in [SECTION] last in
# fail2ban's read order (jail.conf, jail.d/*.conf, jail.local, jail.d/*.local), so the value fail2ban
# uses; nothing when no file sets it. The file is read as fail2ban's parser (Python's configparser)
# reads it: a line indented deeper than the option line before it goes on with that option's value,
# a line indented as much is the next option, a blank or comment line ("#" or ";" first) does not end
# a value, " ;" starts a comment, and "=" or ":" ends the option name. Values that go on over lines
# are joined with spaces. F2B_DIR is /etc/fail2ban, another folder only in tests. With BEFORE (a
# file path as this function prints it), only the files read before that one count: what fail2ban
# had for OPTION when it read BEFORE.
jail_option_set() {
    local section="$1" option="$2" before="${3:-}" d="${F2B_DIR:-/etc/fail2ban}" file value result=""
    for file in "$d"/jail.conf "$d"/jail.d/*.conf "$d"/jail.local "$d"/jail.d/*.local; do
        [[ -n "$before" && "$file" == "$before" ]] && break
        [[ -f "$file" ]] || continue
        value=$(awk -v sect="$section" -v opt="$option" '
            {   # the line without its indent, comment and trailing blanks
                sub(/\r$/, ""); c = $0; sub(/^[[:space:]]+/, "", c)
                if (c ~ /^[#;]/) c = ""
                sub(/[[:space:]];.*$/, "", c); sub(/[[:space:]]+$/, "", c)
            }
            c == "" { next }
            { ind = match($0, /[^[:space:]]/) - 1 }
            # deeper than the last option line: more of its value (a section header ends the option)
            inopt && ind > lvl { if (mine) val = (val == "" ? c : val " " c); next }
            { lvl = ind; inopt = 0; mine = 0 }
            c ~ /^\[/ { in_sect = (c == "[" sect "]"); next }
            { inopt = 1 }
            in_sect && tolower(c) ~ "^" opt "[[:space:]]*[=:]" {
                val = c; sub(/^[^=:]*[=:][[:space:]]*/, "", val); mine = 1
            }
            END { if (val != "") print val }' "$file" 2>/dev/null)
        [[ -n "$value" ]] && result="${file}"$'\t'"${value}"
    done
    [[ -n "$result" ]] && printf '%s\n' "$result"
    return 0
}
get_jail_option() {   # get_jail_option SECTION OPTION: the value of jail_option_set, "" when unset
    local r
    r="$(jail_option_set "$1" "$2")"
    printf '%s\n' "${r#*$'\t'}"
}
# f2b_files_ignoreip: the sshd jail's whitelist as the files set it, "FILE<TAB>LIST". [sshd] ignoreip
# wins over [DEFAULT]'s. In [sshd], %(known/ignoreip)s is the value a file read earlier gave [sshd]
# (fail2ban's KNOWN/sshd section), else the [DEFAULT] one, which is the usual case: no file but
# server-prep's zz-server-prep.local sets [sshd] ignoreip. FILE is the one that set the list that
# [sshd] only extends: that earlier file, else [DEFAULT]'s.
f2b_files_ignoreip() {
    local d s k kv="" sv known='%(known/ignoreip)s'
    d="$(jail_option_set DEFAULT ignoreip)"
    s="$(jail_option_set sshd ignoreip)"
    sv="${s#*$'\t'}"
    if [[ -z "$s" ]]; then
        [[ -n "$d" ]] && printf '%s\n' "$d"
    elif [[ "$sv" == *"$known"* ]]; then
        k="$(jail_option_set sshd ignoreip "${s%%$'\t'*}")"
        [[ -n "$k" ]] || k="$d"
        [[ -n "$k" ]] && kv="${k#*$'\t'}"
        printf '%s\t%s\n' "${k%%$'\t'*}" "${sv//"$known"/"$kv"}"
    else
        printf '%s\n' "$s"
    fi
    return 0
}
# f2b_unset_known: the file whose [sshd] ignoreip extends the list with %(known/ignoreip)s (server-prep's
# zz-server-prep.local) when no file sets a [DEFAULT] ignoreip and no file read before it sets an
# [sshd] one, as after jail.local was deleted without it. fail2ban then has no value for
# %(known/ignoreip)s and rejects its whole configuration ("Bad value substitution ... 'known/ignoreip'"):
# it does not start, or not after its next restart. Nothing when the list resolves, also from an
# [sshd] ignoreip that an operator wrote in jail.local in place of the [DEFAULT] one.
f2b_unset_known() {
    local s
    s="$(jail_option_set sshd ignoreip)"
    [[ ${s#*$'\t'} == *'%(known/ignoreip)s'* && -z "$(jail_option_set sshd ignoreip "${s%%$'\t'*}")" \
        && -z "$(jail_option_set DEFAULT ignoreip)" ]] && printf '%s\n' "${s%%$'\t'*}"
    return 0
}
# ip_bits ADDR: an IPv4 or IPv6 address, without a prefix, as its 32 or 128 bits (a string of 0 and 1);
# nothing when ADDR is not one (a host name, an IPv4-mapped IPv6 address).
ip_bits() {
    local a="${1,,}" bits="" n i b g h=() t=() parts=()
    if [[ $a =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        for i in 1 2 3 4; do
            n=$((10#${BASH_REMATCH[i]}))
            ((n <= 255)) || return 0
            for ((b = 7; b >= 0; b--)); do bits+=$(((n >> b) & 1)); done
        done
    elif [[ $a =~ ^[0-9a-f:]+$ && $a == *:* ]]; then
        if [[ $a == *::* ]]; then   # "::" stands for the zero groups that are left out
            [[ ${a#*::} == *::* ]] && return 0
            IFS=: read -r -a h <<<"${a%%::*}"
            IFS=: read -r -a t <<<"${a#*::}"
            n=$((8 - ${#h[@]} - ${#t[@]}))
            ((n >= 1)) || return 0
            parts=("${h[@]}")
            for ((i = 0; i < n; i++)); do parts+=(0); done
            parts+=("${t[@]}")
        else
            IFS=: read -r -a parts <<<"$a"
        fi
        [[ ${#parts[@]} -eq 8 ]] || return 0
        for g in "${parts[@]}"; do
            [[ $g =~ ^[0-9a-f]{1,4}$ ]] || return 0
            n=$((16#$g))
            for ((b = 15; b >= 0; b--)); do bits+=$(((n >> b) & 1)); done
        done
    fi
    printf '%s' "$bits"
}
# f2b_missing "WANTED" "LIST": the entries of WANTED that no entry of LIST holds, separated by spaces.
# Both are addresses or networks (ADDR/PREFIX) separated by spaces, commas or newlines. As fail2ban
# matches ignoreip, an address or network is held by the same one or a larger network of the same
# family (127.0.0.0/8 holds 127.0.0.1/8 and 127.0.0.1). An entry that is not an IP address (a host
# name) must be in LIST as written.
f2b_missing() {
    local w l b p i hit miss="" wl=() ll=() lb=() lp=()
    IFS=$' \t\n,' read -r -d '' -a wl <<<"$1"
    IFS=$' \t\n,' read -r -d '' -a ll <<<"$2"
    for l in "${ll[@]}"; do   # each LIST entry's bits and prefix length, worked out once
        b="$(ip_bits "${l%%/*}")"; p="${#b}"
        [[ $l == */* ]] && p="${l#*/}"
        if [[ -n $b && $p =~ ^[0-9]{1,3}$ ]] && ((10#$p <= ${#b})); then p=$((10#$p)); else b="" p=0; fi
        lb+=("$b"); lp+=("$p")
    done
    for w in "${wl[@]}"; do
        b="$(ip_bits "${w%%/*}")"; p="${#b}"
        [[ $w == */* ]] && p="${w#*/}"
        if [[ -n $b && $p =~ ^[0-9]{1,3}$ ]] && ((10#$p <= ${#b})); then p=$((10#$p)); else b="" p=0; fi
        hit=0
        for i in "${!ll[@]}"; do
            if [[ -n $b && -n ${lb[i]} ]]; then
                # same family, LIST's network no smaller, and the same first bits
                if [[ ${#b} -eq ${#lb[i]} ]] && ((lp[i] <= p)) && [[ ${b:0:lp[i]} == "${lb[i]:0:lp[i]}" ]]; then
                    hit=1; break
                fi
            elif [[ ${w,,} == "${ll[i],,}" ]]; then
                hit=1; break
            fi
        done
        [[ $hit -eq 1 ]] || miss+="$w "
    done
    printf '%s' "${miss% }"
}
# prep_conf_value KEY: KEY's value in server-prep's saved answers (PREP_CONF), read and never sourced:
# the last KEY= line, its quoting undone as bash would. save_answers writes printf %q: backslashes
# (a\ b\,c), or $'...' with \t, \n, \' and \\ for a value that holds such characters. A file edited
# by hand can also have '...', "..." and a comment after the value.
PREP_CONF=/etc/server-prep/server-prep.conf
prep_conf_value() {
    local v out="" dq=0 q="'" bs='\'
    local re_sq="^'([^']*)'" re_ansi="^[\$]'((\\\\.|[^\\\\'])*)'" re_dq='^"((\\.|[^\\"])*)"' re_esc='^([^\\]*)\\(.)(.*)$'
    v="$(sed -nE "s/^$1=(.*)\$/\\1/p" "$PREP_CONF" 2>/dev/null | tail -n 1)"
    if [[ $v =~ $re_sq ]]; then          # '...': as written
        printf '%s' "${BASH_REMATCH[1]}"; return 0
    elif [[ $v =~ $re_ansi ]]; then      # $'...': \' is ', the other escapes as printf %b reads them
        v="${BASH_REMATCH[1]}"
        printf '%b' "${v//"$bs$q"/$q}"; return 0
    elif [[ $v =~ $re_dq ]]; then        # "...": a backslash goes only before $ ` " and \ itself
        v="${BASH_REMATCH[1]}"; dq=1
    else                                 # printf %q without quotes: \X is X; " #" starts a comment
        v="${v%%[[:space:]]#*}"
    fi
    while [[ $v =~ $re_esc ]]; do
        out+="${BASH_REMATCH[1]}"
        [[ $dq -eq 1 && ${BASH_REMATCH[2]} != [\$\`\"\\] ]] && out+="$bs"
        out+="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[3]}"
    done
    printf '%s' "$out$v"
}
# f2b_wanted: the addresses the ips step whitelists in fail2ban (ips_whitelist in server-prep.sh), one per
# line, from the saved answers (PREP_CONF), without the loopback: Tailscale's IPv4 and IPv6 ranges when
# PANEL_ACCESS has tailscale (TAILNET_RANGES in server-prep.sh, tests/f2b-ignoreip.sh checks they are
# the same), PANEL_IP and each ADMIN_IPS entry. The old COOLIFY_* names count too, as in server-prep.sh.
f2b_wanted() {
    local access panel admin=() tailnet=(100.64.0.0/10 fd7a:115c:a1e0::/48)
    access="$(prep_conf_value PANEL_ACCESS)"; [[ -n "$access" ]] || access="$(prep_conf_value COOLIFY_ACCESS)"
    panel="$(prep_conf_value PANEL_IP)"; [[ -n "$panel" ]] || panel="$(prep_conf_value COOLIFY_IP)"
    [[ "$access" == *tailscale* ]] && printf '%s\n' "${tailnet[@]}"
    [[ -n "$panel" ]] && printf '%s\n' "$panel"
    IFS=$' \t\n,' read -r -d '' -a admin <<<"$(prep_conf_value ADMIN_IPS)"
    [[ ${#admin[@]} -gt 0 ]] && printf '%s\n' "${admin[@]}"
    return 0
}
# prep_conf_missing: true when PREP_CONF is not there. Without root, the folder that server-prep
# makes for it (/etc/server-prep, mode 0700) hides whether it is: then it is unreadable, not missing.
prep_conf_missing() {
    [[ ! -e $PREP_CONF ]] && { [[ -x ${PREP_CONF%/*} ]] || [[ ! -e ${PREP_CONF%/*} ]]; }
}
port_in_list() {
    local list="$1" target="$2" tok a b IFS=','
    for tok in $list; do
        tok="${tok//[[:space:]]/}"
        [[ -z "$tok" ]] && continue
        if [[ "$tok" == *:* ]]; then
            a=${tok%%:*}; b=${tok##*:}
            [[ "$a" =~ ^[0-9]+$ ]] || a=$(getent services "$a" | awk '{print $2}' | cut -d/ -f1)
            [[ "$b" =~ ^[0-9]+$ ]] || b=$(getent services "$b" | awk '{print $2}' | cut -d/ -f1)
            [[ -n "$a" && -n "$b" && $target -ge $a && $target -le $b ]] && return 0
        else
            [[ "$tok" =~ ^[0-9]+$ ]] || tok=$(getent services "$tok" | awk '{print $2}' | cut -d/ -f1)
            [[ "$tok" == "$target" ]] && return 0
        fi
    done
    return 1
}
if [[ $F2B -ge 1 && -d /etc/fail2ban ]]; then
    j_en=$(get_jail_option sshd enabled)
    j_port=$(get_jail_option sshd port); j_port=${j_port:-ssh}
    j_ban=$(get_jail_option sshd banaction); [[ -z "$j_ban" ]] && j_ban=$(get_jail_option DEFAULT banaction)
    if [[ "$j_en" != "true" ]]; then
        result ips.f2b_sshd_jail WARN "fail2ban sshd jail" "The [sshd] jail is not enabled" "[sshd] enabled = true in /etc/fail2ban/jail.local"
    elif [[ "$j_ban" == *allports* ]]; then
        result ips.f2b_sshd_jail PASS "fail2ban sshd jail" "Enabled, bans all ports"
    else
        missing=""
        for p in ${SSH_PORTS:-22}; do port_in_list "$j_port" "$p" || missing+="$p "; done
        if [[ -z "$missing" ]]; then
            result ips.f2b_sshd_jail PASS "fail2ban sshd jail" "Enabled and covers SSH port(s) ${SSH_PORTS:-22}"
        else
            result ips.f2b_sshd_jail FAIL "fail2ban sshd jail" "Jail blocks port '${j_port}' but SSH listens on ${missing}- bans are ineffective" \
                "port = ${SSH_PORTS// /,} in the [sshd] section of /etc/fail2ban/jail.local"
        fi
    fi

    # step: ips
    # The addresses the ips step whitelists (f2b_wanted: both tailnet ranges, PANEL_IP, ADMIN_IPS) must
    # still be in the sshd jail's ignoreip: a jail.d/*.local file read after jail.local, such as Dokploy's
    # dokploy.local, can replace the list (issue #204), and a server prepared before issue #227 has the
    # tailnet's IPv4 range only. fail2ban's own list when it answers, else the files. First,
    # zz-server-prep.local left without the jail.local it extends, which stops fail2ban (f2b_unset_known).
    f2b_unset="$(f2b_unset_known)"
    if [[ -n "$f2b_unset" ]]; then
        result ips.f2b_ignoreip WARN "fail2ban whitelist" "fail2ban rejects its configuration, so no jail runs (or none after its next restart): ${f2b_unset} adds to a [DEFAULT] ignoreip that no file sets, as when jail.local is deleted" \
            "Write jail.local back: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ips --yes. Or delete ${f2b_unset##*/} with it: sudo rm ${f2b_unset} && sudo systemctl restart fail2ban"
    elif prep_conf_missing; then
        result ips.f2b_ignoreip INFO "fail2ban whitelist" "No saved server-prep answers (${PREP_CONF}): no address to look for"
    elif [[ ! -r "$PREP_CONF" ]]; then
        result ips.f2b_ignoreip INFO "fail2ban whitelist" "Cannot read ${PREP_CONF}, which lists the addresses to look for$(need_root_note)"
    elif f2b_inst="$(prep_conf_value INSTALL_FAIL2BAN)" && [[ -n "$f2b_inst" && ! "${f2b_inst,,}" =~ ^(y|yes|true|1)$ ]]; then
        result ips.f2b_ignoreip INFO "fail2ban whitelist" "server-prep does not set up fail2ban here (INSTALL_FAIL2BAN=${f2b_inst})"
    else
        mapfile -t f2b_want < <(f2b_wanted)
        if [[ ${#f2b_want[@]} -eq 0 ]]; then
            result ips.f2b_ignoreip INFO "fail2ban whitelist" "No tailnet, PANEL_IP or ADMIN_IPS in the saved answers: no address to look for"
        else
            f2b_src="$(f2b_files_ignoreip)"
            f2b_by="${f2b_src%%$'\t'*}"; f2b_list="${f2b_src#*$'\t'}"
            if [[ $IS_ROOT -eq 1 && $F2B -eq 2 ]] && f2b_out="$(fail2ban-client get sshd ignoreip 2>/dev/null)" \
                && [[ "$f2b_out" == *"ignored"* ]]; then
                f2b_list="$(sed -nE 's/^[|`]- //p' <<<"$f2b_out")"
            fi
            f2b_miss="$(f2b_missing "${f2b_want[*]}" "$f2b_list")"
            if [[ -n "$f2b_miss" ]]; then
                result ips.f2b_ignoreip WARN "fail2ban whitelist" "The sshd jail can ban trusted addresses: its whitelist (ignoreip) misses ${f2b_miss}${f2b_by:+ (list set by ${f2b_by})}" \
                    "sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ips --yes (adds them back in /etc/fail2ban/jail.d/zz-server-prep.local${f2b_by:+, read after ${f2b_by##*/}})"
            else
                result ips.f2b_ignoreip PASS "fail2ban whitelist" "The sshd jail's whitelist (ignoreip) holds server-prep's addresses: ${f2b_want[*]}"
            fi
        fi
    fi
fi

# Failed SSH logins (last 24h)
FAILED=0
if have journalctl; then
    FAILED=$(journalctl --since "24 hours ago" SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sshd-session 2>/dev/null \
        | grep -cE 'Failed password|Invalid user|authentication failure|Connection closed by authenticating user' || true)
elif [[ -r /var/log/auth.log ]]; then
    FAILED=$(grep -cE 'Failed password|Invalid user' /var/log/auth.log || true)
fi
FAILED=${FAILED:-0}
if [[ $FAILED -lt $LOGINS_WARN ]]; then
    result ips.failed_logins PASS "Failed SSH logins (24h)" "${FAILED} failed attempt(s)$(need_root_note)"
elif [[ $FAILED -lt $LOGINS_FAIL ]]; then
    result ips.failed_logins WARN "Failed SSH logins (24h)" "${FAILED} failed attempts - you are being scanned"
else
    result ips.failed_logins FAIL "Failed SSH logins (24h)" "${FAILED} failed attempts - brute force in progress" "Enable fail2ban/CrowdSec, key-only auth"
fi

# ----------------------------------------------------------------------------
# Accounts & authentication
# ----------------------------------------------------------------------------
section accounts "Accounts & authentication"

# step: auth
if sudo --version 2>/dev/null | head -1 | grep -qi 'sudo-rs'; then
    result acc.sudo_log PASS "Sudo logging" "sudo-rs logs every command to the journal (journalctl _COMM=sudo)"
elif grep -qsE '^[[:space:]]*Defaults.*logfile' /etc/sudoers /etc/sudoers.d/* 2>/dev/null; then
    result acc.sudo_log PASS "Sudo logging" "Sudo commands are written to a dedicated log file"
elif [[ $IS_ROOT -eq 0 ]]; then
    result acc.sudo_log WARN "Sudo logging" "Cannot read /etc/sudoers without root"
else
    result acc.sudo_log WARN "Sudo logging" "Sudo only logs to syslog/journal (default) - no dedicated log file" \
        'Add Defaults logfile="/var/log/sudo.log" to /etc/sudoers (visudo)'
fi

MINLEN=$(cat /etc/security/pwquality.conf /etc/security/pwquality.conf.d/*.conf 2>/dev/null \
    | grep -E '^[[:space:]]*minlen[[:space:]]*=' | tail -1 | cut -d= -f2 | tr -d '[:space:]')
PAM_PWQ=0; grep -qs 'pam_pwquality' /etc/pam.d/common-password && PAM_PWQ=1
if [[ -z "$MINLEN" ]]; then
    result acc.password_policy FAIL "Password policy" "No minlen in pwquality.conf - weak passwords accepted" \
        "apt install libpam-pwquality; minlen = ${PASSWORD_MINLEN} in /etc/security/pwquality.conf"
elif [[ ! "$MINLEN" =~ ^[0-9]+$ ]]; then
    result acc.password_policy WARN "Password policy" "Cannot parse minlen='${MINLEN}'"
elif [[ $MINLEN -lt $PASSWORD_MINLEN ]]; then
    result acc.password_policy FAIL "Password policy" "minlen=${MINLEN} is below ${PASSWORD_MINLEN}" "minlen = ${PASSWORD_MINLEN}"
elif [[ $PAM_PWQ -eq 0 ]]; then
    result acc.password_policy WARN "Password policy" "minlen=${MINLEN} but pam_pwquality is not in /etc/pam.d/common-password" "apt install libpam-pwquality"
else
    result acc.password_policy PASS "Password policy" "minlen=${MINLEN}, enforced by pam_pwquality"
fi

if [[ $PAM_PWQ -eq 1 ]]; then
    if [[ -f /var/cache/cracklib/cracklib_dict.pwd ]]; then
        result acc.password_dict PASS "Password dictionary" "cracklib dictionary present: password changes work"
    elif cat /etc/security/pwquality.conf /etc/security/pwquality.conf.d/*.conf 2>/dev/null \
            | grep -qE '^[[:space:]]*dictcheck[[:space:]]*=[[:space:]]*0'; then
        result acc.password_dict INFO "Password dictionary" "cracklib dictionary missing, dictionary check off (dictcheck = 0)" \
            "apt install --reinstall cracklib-runtime && update-cracklib"
    else
        result acc.password_dict FAIL "Password dictionary" "cracklib dictionary missing: every password change fails (error loading dictionary)" \
            "apt install --reinstall cracklib-runtime && update-cracklib"
    fi
fi

UID0=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd | tr '\n' ' ')
if [[ -n "$UID0" ]]; then
    result acc.uid0 FAIL "UID 0 accounts" "Accounts other than root with UID 0: ${UID0}" "Remove or re-number them"
else
    result acc.uid0 PASS "UID 0 accounts" "Only root has UID 0"
fi

if [[ $IS_ROOT -eq 1 ]]; then
    EMPTY=$(awk -F: '$2==""{print $1}' /etc/shadow | tr '\n' ' ')
    if [[ -n "$EMPTY" ]]; then
        result acc.empty_passwords FAIL "Empty passwords" "Accounts with an empty password: ${EMPTY}" "passwd -l <user>"
    else
        result acc.empty_passwords PASS "Empty passwords" "No account has an empty password"
    fi
    NOPW=$(grep -hsE '^[^#].*NOPASSWD' /etc/sudoers /etc/sudoers.d/* | awk '{print $1}' | sort -u | tr '\n' ' ')
    [[ -n "$NOPW" ]] && result acc.nopasswd INFO "Passwordless sudo" "NOPASSWD rules for: ${NOPW}"
fi

# The checks of ANSSI BP-028 below (docs/anssi-bp028.md maps every recommendation) read the files they are given, so
# tests/audit-anssi.sh tries their matchers on sample files, with no root.

# session_timeout_seconds FILE...: the TMOUT that a bash login shell gets from FILEs, given in the order they are read
# (Debian's /etc/profile reads /etc/bash.bashrc, then /etc/profile.d/*.sh). Prints the number of the last line that sets
# it (TMOUT=N, also after readonly, export or declare, after "(" or inside an if), 0 when that line sets no number, and
# nothing when no FILE sets it. Text after a # is a comment. Used by acc.session_timeout (ANSSI BP-028 R32), the auth
# step writes /etc/profile.d/server-prep-timeout.sh (session_timeout in server-prep.sh).
session_timeout_seconds() {
    local v
    # "=" first, so a line that sets no number still counts as the last one
    v=$(sed -nE 's/^([^#]*[[:space:];(&|])?TMOUT=["'\'']?([0-9]*).*$/=\2/p' "$@" 2>/dev/null | tail -n 1)
    [[ -n $v ]] || return 0
    v=${v#=}
    printf '%s\n' "$((10#${v:-0}))"
}

# step: auth
TMOUT_FILES=(/etc/profile /etc/bash.bashrc)
for f in /etc/profile.d/*.sh; do
    [[ -f $f ]] && TMOUT_FILES+=("$f")
done
TMOUT_SET=$(session_timeout_seconds "${TMOUT_FILES[@]}")
if [[ ${TMOUT_SET:-0} != 0 ]]; then
    result acc.session_timeout PASS "Idle session timeout" "An idle bash prompt (console or SSH) closes after ${TMOUT_SET} s (TMOUT)"
elif grep -qsE "^SESSION_TIMEOUT=(0|\"0\"|'0')[[:space:]]*(#.*)?\$" /etc/server-prep/server-prep.conf; then
    result acc.session_timeout INFO "Idle session timeout" "Idle shells stay open: SESSION_TIMEOUT=0 in the saved answers" \
        "set SESSION_TIMEOUT=900 in /etc/server-prep/server-prep.conf, then run: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only auth --yes"
else
    result acc.session_timeout WARN "Idle session timeout" "An idle console or SSH shell never closes${TMOUT_SET:+ (TMOUT=0)}" \
        "sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only auth --yes (SESSION_TIMEOUT, 900 s by default)"
fi

# service_login_shells PASSWD [UID_MIN]: one line "USER SHELL" for each service account of PASSWD (an /etc/passwd file)
# that has a shell to log in with (ANSSI BP-028 R34): UID 1 to UID_MIN-1 (1000) and nobody (65534). nologin and false
# do not log in, nor the commands that Debian's sync account and other systems' halt and shutdown accounts run.
# An empty shell field means /bin/sh.
service_login_shells() {
    awk -F: -v min="${2:-1000}" '
        ($3 > 0 && $3 < min + 0) || $3 == 65534 {
            s = $7
            if (s == "") s = "/bin/sh"
            if (s ~ /\/(nologin|false|sync|halt|shutdown)$/) next
            print $1, s
        }' "$1"
}

UID_MIN=$(awk '$1 == "UID_MIN" && $2 ~ /^[0-9]+$/ { v = $2 } END { print v }' /etc/login.defs 2>/dev/null)
mapfile -t SVC_SHELLS < <(service_login_shells /etc/passwd "${UID_MIN:-1000}")
if [[ ${#SVC_SHELLS[@]} -eq 0 ]]; then
    result acc.service_accounts PASS "Service accounts" "No service account has a login shell"
else
    result acc.service_accounts WARN "Service accounts" "${#SVC_SHELLS[@]} service account(s) with a login shell: ${SVC_SHELLS[*]:0:8}" \
        "sudo usermod -s /usr/sbin/nologin <account> (and sudo usermod -L <account>), unless people log in as it"
fi

# sensitive_file_modes [ROOT] [UID] [READERS]: one line "PATH MODE OWNER:GROUP" for each sensitive file under ROOT whose
# owner or mode lets a user other than root read or change it (ANSSI BP-028 R50):
# - the password hashes (/etc/shadow, /etc/gshadow and their - backups): owned by root, nothing for others, and the
#   group may only read, when it is root or shadow (unix_chkpwd reads them as shadow);
# - the SSH host private keys (/etc/ssh/ssh_host_*_key): owned by root, nothing for the group or others;
# - /etc/sudoers and /etc/sudoers.d/*: owned by root, no write for the group or others.
# A missing file or a symlink is skipped. UID (0) and READERS ("root shadow") let tests/audit-anssi.sh try it on its files.
sensitive_file_modes() {
    local root="${1:-}" uid="${2:-0}" readers=" ${3:-root shadow} " f m u owner grp o g bad
    for f in "$root"/etc/shadow "$root"/etc/shadow- "$root"/etc/gshadow "$root"/etc/gshadow- \
        "$root"/etc/ssh/ssh_host_*_key "$root"/etc/sudoers "$root"/etc/sudoers.d/*; do
        [[ -f $f && ! -L $f ]] || continue
        read -r m u owner grp < <(stat -c '%a %u %U %G' -- "$f" 2>/dev/null) || continue
        [[ $m =~ ^[0-7]+$ ]] || continue
        o=$(( 8#$m & 7 )); g=$(( (8#$m >> 3) & 7 )); bad=0
        [[ $u == "$uid" ]] || bad=1
        case $f in
            */shadow | */shadow- | */gshadow | */gshadow-)
                (( o != 0 || (g & 2) )) && bad=1
                (( g & 4 )) && [[ $readers != *" $grp "* ]] && bad=1 ;;
            */ssh_host_*_key) (( o != 0 || g != 0 )) && bad=1 ;;
            *) (( (o & 2) || (g & 2) )) && bad=1 ;;
        esac
        [[ $bad -eq 1 ]] && printf '%s %s %s:%s\n' "${f#"$root"}" "$m" "$owner" "$grp"
    done
    return 0
}

mapfile -t SENSITIVE < <(sensitive_file_modes)
if [[ ${#SENSITIVE[@]} -eq 0 ]]; then
    result acc.sensitive_files PASS "Sensitive files" "Password hashes, SSH host keys and sudoers: owned by root, closed to other users"
else
    result acc.sensitive_files FAIL "Sensitive files" "${#SENSITIVE[@]} open to other users (path mode owner:group): ${SENSITIVE[*]:0:6}" \
        "sudo chown root <file>, then sudo chmod 640 for /etc/shadow and /etc/gshadow (group shadow), 600 for an SSH host key, 440 for sudoers"
fi

# weak_password_hashes SHADOW: one line "USER SCHEME" for each account of SHADOW (an /etc/shadow file) whose password hash is
# not one ANSSI BP-028 R68 asks for: yescrypt ($y$, $gy$), scrypt ($7$), bcrypt ($2a$, $2b$, $2y$), or SHA-512 ($6$) with
# at least 65536 rounds. SCHEME is sha512-ROUNDS (5000 when the hash names none), sha256, md5, des, the hash's $id$ when
# it is a short id (letters, digits, -), or unknown: a malformed field is never printed, it could hold the hash.
# A field without a hash is skipped: empty (acc.empty_passwords) or locked (! or *, no password login).
weak_password_hashes() {
    awk -F: '
        $2 == "" || $2 ~ /^[!*]/ { next }
        {
            h = $2
            if (h ~ /^\$(y|gy|7|2a|2b|2y)\$/) next
            if (h ~ /^\$6\$/) {
                r = 5000
                if (match(h, /^\$6\$rounds=[0-9]+\$/)) r = substr(h, 11, RLENGTH - 11) + 0
                if (r >= 65536) next
                print $1, "sha512-" r
                next
            }
            if (h ~ /^\$5\$/) s = "sha256"
            else if (h ~ /^\$1\$/) s = "md5"
            else if (h ~ /^\$/) {
                split(h, p, "$")
                # length() rather than {1,12}: older mawk builds read braces in a regex as text
                s = (h ~ /^\$[A-Za-z0-9-]+\$/ && length(p[2]) <= 12) ? "$" p[2] "$" : "unknown"
            }
            else if (length(h) == 13) s = "des"
            else s = "unknown"
            print $1, s
        }' "$1"
}

if [[ $IS_ROOT -eq 1 ]]; then
    mapfile -t WEAK_HASHES < <(weak_password_hashes /etc/shadow)
    WEAK_BROKEN=()
    for e in "${WEAK_HASHES[@]}"; do
        [[ ${e#* } == sha512-* || ${e#* } == sha256 ]] || WEAK_BROKEN+=("$e")
    done
    if [[ ${#WEAK_HASHES[@]} -eq 0 ]]; then
        result acc.password_hash PASS "Password hashes" "Every password is stored with yescrypt, scrypt, bcrypt or SHA-512 (65536 rounds)"
    elif [[ ${#WEAK_BROKEN[@]} -gt 0 ]]; then
        result acc.password_hash FAIL "Password hashes" "${#WEAK_BROKEN[@]} password(s) stored with a broken hash (user scheme): ${WEAK_BROKEN[*]:0:6}" \
            "sudo passwd <user> stores a new password with yescrypt; or lock it: sudo passwd -l <user>"
    else
        result acc.password_hash WARN "Password hashes" "${#WEAK_HASHES[@]} password(s) stored with an old hash (user scheme): ${WEAK_HASHES[*]:0:6}" \
            "sudo passwd <user> stores a new password with yescrypt"
    fi
fi

# ----------------------------------------------------------------------------
# Kernel & system settings
# ----------------------------------------------------------------------------
section kernel "Kernel & system settings"

# step: sysctl
# key expected (">=N" means numeric minimum, "a|b" means any of)
SYSCTL_EXPECT=(
    "net.ipv4.tcp_syncookies 1"
    "net.ipv4.conf.all.rp_filter 1|2"
    "net.ipv4.conf.all.accept_redirects 0"
    "net.ipv4.conf.default.accept_redirects 0"
    "net.ipv6.conf.all.accept_redirects 0"
    "net.ipv4.conf.all.send_redirects 0"
    "net.ipv4.conf.all.accept_source_route 0"
    "net.ipv4.conf.all.log_martians 1"
    "net.ipv4.icmp_echo_ignore_broadcasts 1"
    "kernel.randomize_va_space 2"
    "kernel.kptr_restrict >=1"
    "kernel.dmesg_restrict 1"
    "kernel.yama.ptrace_scope >=1"
    "kernel.unprivileged_bpf_disabled >=1"
    "fs.suid_dumpable 0"
    "fs.protected_symlinks 1"
    "fs.protected_hardlinks 1"
)
# sysctl_off EXPECT...: one line KEY=VALUE for each EXPECT ("KEY WANT") whose live value is not WANT. WANT is a value,
# "a|b" (any of them) or ">=N" (a number of at least N). A key this kernel does not have is skipped (IPv6 off, no BPF
# JIT). A value of several numbers (ip_local_port_range) is read with one space between them.
sysctl_off() {
    local e k want v ok
    for e in "$@"; do
        k=${e%% *}; want=${e#* }
        v=$(sysctl -n "$k" 2>/dev/null) || continue
        v=$(printf '%s' "$v" | tr -s '[:space:]' ' ')
        ok=0
        if [[ "$want" == ">="* ]]; then
            [[ "$v" =~ ^[0-9]+$ && $v -ge ${want#>=} ]] && ok=1
        else
            [[ "|$want|" == *"|$v|"* ]] && ok=1
        fi
        [[ $ok -eq 1 ]] || printf '%s=%s\n' "$k" "$v"
    done
    return 0
}

mapfile -t BAD < <(sysctl_off "${SYSCTL_EXPECT[@]}")
if [[ ${#BAD[@]} -eq 0 ]]; then
    result kern.sysctl PASS "Kernel parameters" "All ${#SYSCTL_EXPECT[@]} security parameters are set"
elif [[ ${#BAD[@]} -le 4 ]]; then
    result kern.sysctl WARN "Kernel parameters" "${#BAD[@]} not at the safe value: ${BAD[*]}" "/etc/sysctl.d/99-hardening.conf"
else
    result kern.sysctl FAIL "Kernel parameters" "${#BAD[@]} not at the safe value: ${BAD[*]}" "/etc/sysctl.d/99-hardening.conf"
fi

# The other values of ANSSI BP-028 R9, R12, R13 (IPv6 kept, so secured) and R14 that the sysctl step sets. A WARN, never a
# FAIL: defence in depth, and a server prepared by an older server-prep lacks them until its sysctl step runs again.
# The values ANSSI lists that a Docker or Tailscale host cannot take are left out: docs/anssi-bp028.md, step_sysctl.
# arp_filter is the reverse-path test of rp_filter for ARP answers: the step sets it to 1 only with strict rp_filter (1),
# and to 0 on a Docker or Tailscale host (rp_filter 2), where policy routing could make the server stop answering its
# gateway. So 1 is asked only where rp_filter is 1.
ARP_FILTER_WANT="0|1"
[[ "$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null)" == 1 ]] && ARP_FILTER_WANT=1
# step: sysctl
SYSCTL_ANSSI=(
    "kernel.perf_event_paranoid >=2"
    "kernel.perf_cpu_time_max_percent 1"
    "kernel.perf_event_max_sample_rate 1"
    "kernel.sysrq 0"
    "net.core.bpf_jit_harden 2"
    "net.ipv4.conf.all.accept_local 0"
    "net.ipv4.conf.all.secure_redirects 0"
    "net.ipv4.conf.default.secure_redirects 0"
    "net.ipv4.conf.all.shared_media 0"
    "net.ipv4.conf.default.shared_media 0"
    "net.ipv4.conf.default.accept_source_route 0"
    "net.ipv4.conf.all.arp_filter ${ARP_FILTER_WANT}"
    "net.ipv4.conf.all.route_localnet 0"
    "net.ipv4.conf.default.send_redirects 0"
    "net.ipv4.icmp_ignore_bogus_error_responses 1"
    "net.ipv4.ip_local_port_range 32768 65535"
    "net.ipv4.tcp_rfc1337 1"
    "net.ipv6.conf.default.accept_redirects 0"
    "net.ipv6.conf.all.accept_source_route 0"
    "net.ipv6.conf.default.accept_source_route 0"
    "fs.protected_fifos 2"
    "fs.protected_regular 2"
)
mapfile -t BAD < <(sysctl_off "${SYSCTL_ANSSI[@]}")
if [[ ${#BAD[@]} -eq 0 ]]; then
    result kern.sysctl_anssi PASS "Kernel parameters (ANSSI)" "The ${#SYSCTL_ANSSI[@]} other ANSSI BP-028 parameters are set"
else
    result kern.sysctl_anssi WARN "Kernel parameters (ANSSI)" "${#BAD[@]} not at the ANSSI BP-028 value: ${BAD[*]}" \
        "sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only sysctl --yes (writes /etc/sysctl.d/99-server-prep.conf)"
fi

if have aa-enabled && [[ "$(aa-enabled 2>/dev/null)" == "Yes" ]]; then
    result kern.apparmor PASS "AppArmor" "Enabled"
elif [[ -r /sys/module/apparmor/parameters/enabled && "$(cat /sys/module/apparmor/parameters/enabled)" == "Y" ]]; then
    result kern.apparmor PASS "AppArmor" "Enabled"
else
    result kern.apparmor WARN "AppArmor" "Not enabled" "apt install apparmor"
fi

if [[ $IS_ROOT -eq 1 ]]; then
    WW=$(find /etc -xdev -type f -perm -0002 2>/dev/null | head -10 | tr '\n' ' ')
    if [[ -n "$WW" ]]; then
        result kern.world_writable FAIL "World-writable files in /etc" "$WW" "chmod o-w <file>"
    else
        result kern.world_writable PASS "World-writable files in /etc" "None"
    fi

    # step: suid
    COMMON_SUID='^/usr/bin/|^/bin/|^/sbin/|^/usr/sbin/|^/usr/lib|^/usr/libexec'
    mapfile -t SUIDS < <(find / -xdev \( -path /var/lib/docker -o -path /var/lib/containerd \) -prune -o -type f -perm -4000 -print 2>/dev/null | grep -vE "$COMMON_SUID")
    UNOWNED=()
    for f in "${SUIDS[@]}"; do
        dpkg -S "$f" >/dev/null 2>&1 || UNOWNED+=("$f")
    done
    if [[ ${#UNOWNED[@]} -gt 0 ]]; then
        result kern.suid WARN "SUID files" "${#SUIDS[@]} outside standard paths, ${#UNOWNED[@]} not owned by any package: ${UNOWNED[*]:0:8}" \
            "Verify each file; chmod u-s if not needed"
    else
        result kern.suid PASS "SUID files" "${#SUIDS[@]} outside standard paths, all owned by packages"
    fi
fi

# fs_walk_issues PREFIX UID ROOT...: walks the file system of each ROOT (find -xdev), without PREFIX/var/lib/docker and
# PREFIX/var/lib/containerd (a container's files belong to the container's users), and prints, each followed by a NUL:
# - "S PATH" for a folder that everyone can write that has no sticky bit, or whose owner is not UID (ANSSI BP-028 R54:
#   anyone could delete or replace the files of others there);
# - "O PATH" for a file or folder whose owner or group has no name on this server (R53: an account created later with
#   that ID would own it). Such a folder is listed once and not entered: a container's bind mount (database data,
#   uploads) can hold millions of files of the container's users, and the folders below it are not checked for R54.
# PREFIX ("") and UID (0) let tests/audit-anssi.sh walk a folder it owns. Used by kern.sticky_dirs and kern.unowned_files.
# -nouser and -nogroup look up the IDs of each file (getpwuid, getgrgid, which read /etc/passwd and /etc/group each
# time): find runs them only for the IDs that getent does not list, so the walk takes about a fifth of the time.
fs_walk_issues() {
    local prefix="$1" uid="$2" id
    local -a known_u=() known_g=() nouser=(-nouser) nogroup=(-nogroup)
    shift 2
    while IFS=: read -r _ _ id _; do
        [[ $id =~ ^[0-9]+$ ]] && known_u+=(-o -uid "$id")
    done < <(getent passwd 2>/dev/null)
    while IFS=: read -r _ _ id _; do
        [[ $id =~ ^[0-9]+$ ]] && known_g+=(-o -gid "$id")
    done < <(getent group 2>/dev/null)
    if [[ ${#known_u[@]} -gt 0 ]]; then nouser=(! \( "${known_u[@]:1}" \) -nouser); fi
    if [[ ${#known_g[@]} -gt 0 ]]; then nogroup=(! \( "${known_g[@]:1}" \) -nogroup); fi
    find "$@" -xdev \( -path "$prefix/var/lib/docker" -o -path "$prefix/var/lib/containerd" \) -prune -o \
        \( \( -type d -perm -0002 \( ! -perm -1000 -o ! -uid "$uid" \) -printf 'S %p\0' \) , \
        \( \( \( "${nouser[@]}" \) -o \( "${nogroup[@]}" \) \) -printf 'O %p\0' -prune \) \) 2>/dev/null
    return 0
}

if [[ $IS_ROOT -eq 1 ]]; then
    # / and the file systems mounted where ANSSI R28 puts a partition (-xdev stays on each one)
    WALK_ROOTS=(/)
    for d in /home /tmp /var /var/tmp /var/log /srv /opt /dev/shm; do
        mountpoint -q -- "$d" 2>/dev/null && WALK_ROOTS+=("$d")
    done
    # Every path is counted, but only the first WALK_KEEP of each kind are kept (8 are shown): a bind mount that a
    # container's users fill with files must not make the audit hold millions of paths in memory.
    WALK_KEEP=1000
    STICKY=(); UNKNOWN_OWNER=(); STICKY_N=0; UNKNOWN_N=0
    while IFS= read -r -d '' f; do
        case $f in
            "S "*) ((STICKY_N++ < WALK_KEEP)) && STICKY+=("${f#S }") ;;
            "O "*) ((UNKNOWN_N++ < WALK_KEEP)) && UNKNOWN_OWNER+=("${f#O }") ;;
        esac
    done < <(fs_walk_issues "" 0 "${WALK_ROOTS[@]}")
    if [[ $STICKY_N -eq 0 ]]; then
        result kern.sticky_dirs PASS "Shared folders" "Every folder all users can write has the sticky bit and belongs to root"
    else
        result kern.sticky_dirs WARN "Shared folders" "${STICKY_N} folder(s) all users can write, without the sticky bit or not owned by root: ${STICKY[*]:0:8}" \
            "sudo chmod o-w <folder> when other users need not write there, else sudo chown root <folder> && sudo chmod +t <folder>"
    fi
    if [[ $UNKNOWN_N -eq 0 ]]; then
        result kern.unowned_files PASS "Files without an owner" "Every file has an owner and a group known here"
    else
        result kern.unowned_files INFO "Files without an owner" "${UNKNOWN_N} file(s) or folder(s) whose owner or group has no name here (a folder counts once, not the files in it): ${UNKNOWN_OWNER[*]:0:8}" \
            "Give each one a known owner (sudo chown <user>:<group> <path>) or delete it; a container's bind mount can hold its own users' files"
    fi
fi

# ----------------------------------------------------------------------------
# Logging & monitoring
# ----------------------------------------------------------------------------
section monitoring "Logging & monitoring"

# step: auditd
if systemctl is-active --quiet auditd 2>/dev/null; then
    rules=""
    [[ $IS_ROOT -eq 1 ]] && rules=$(auditctl -l 2>/dev/null | grep -vc '^No rules' || true)
    result mon.auditd PASS "auditd" "Running${rules:+ with ${rules} rule(s)}"
else
    result mon.auditd WARN "auditd" "Not running - no audit trail of sensitive changes" "apt install auditd"
fi

# rkhunter_daily DEFAULTS DAEMON...: prints how rkhunter's daily scan starts, "cron" or
# "server-prep-rkhunter.timer". It prints "off" and fails when the package's daily script would not scan
# (CRON_DAILY_RUN in the DEFAULTS file is not true, Debian's default), and prints nothing and fails when
# nothing runs that script. The package has no systemd timer and Debian's cloud images have no cron:
# without cron or anacron (the DAEMONs, CRON_DAEMONS in server-prep.sh), the rkhunter step adds the
# timer (issue #256). Test: tests/rkhunter-daily.sh.
# Limit: a DAEMON counts when its binary is there (apt remove deletes it), not when its unit is enabled, so a
# disabled or masked cron still reads as "cron"; systemd-cron (no /usr/sbin/cron) is not seen. Neither case
# is on the supported cloud images.
rkhunter_daily() {
    local defaults="$1" daemon on
    shift
    # /etc/cron.daily/rkhunter sources the file and scans when the value starts with y or t
    on=$(sed -nE 's/^[[:space:]]*CRON_DAILY_RUN=["'\'']?([^"'\'']*).*$/\1/p' "$defaults" 2>/dev/null | tail -n 1)
    if [[ $on != [YyTt]* ]]; then
        printf 'off\n'
        return 1
    fi
    for daemon in "$@"; do
        if [[ -x $daemon ]]; then
            printf 'cron\n'
            return 0
        fi
    done
    if systemctl is-enabled --quiet server-prep-rkhunter.timer 2>/dev/null; then
        printf 'server-prep-rkhunter.timer\n'
        return 0
    fi
    return 1
}

# rkhunter_noise ROOT: prints, one per line, what makes rkhunter 1.4.6 warn on every scan of a clean server
# (issue #257), from the files under ROOT ("" for this server). Prints nothing when its settings are right:
# - PermitRootLogin: rkhunter compares the last PermitRootLogin line of the main sshd_config (never
#   sshd_config.d/) with ALLOW_SSH_ROOT_USER (the last value in rkhunter.conf, rkhunter.conf.local and
#   rkhunter.d/*.conf, "no" when empty). Without a line, it warns unless the value is "unset". The rkhunter
#   step writes the value of that last line (prohibit-password with server-prep's root access block), "unset"
#   when there is none or when it is "yes" (rkhunter_ssh_root_user). Nothing strips a trailing comment from
#   ALLOW_SSH_ROOT_USER: rkhunter's get_option does not either, so "no # x" is "no#x" for both. A quoted
#   PermitRootLogin value keeps its quotes, while get_option removes them from ALLOW_SSH_ROOT_USER: they
#   never match, and the fix hint says to remove the quotes in sshd_config.
# - systemd's hidden files in /etc that no ALLOWHIDDENFILE names (rkhunter takes wildcards there).
# Test: tests/rkhunter-noise.sh.
rkhunter_noise() {
    local root="$1" f allow sshd hidden pat found
    local confs=("$root/etc/rkhunter.conf" "$root/etc/rkhunter.conf.local") pats=()
    for f in "$root"/etc/rkhunter.d/*.conf; do
        [[ -e $f ]] && confs+=("$f")
    done
    allow=$(grep -hs '^ALLOW_SSH_ROOT_USER=' "${confs[@]}" | tail -n 1 | sed 's/^ALLOW_SSH_ROOT_USER=//' |
        tr -d "\"' \t" | tr '[:upper:]' '[:lower:]')
    allow=${allow:-no}
    if [[ -r $root/etc/ssh/sshd_config ]]; then
        sshd=$(grep -i '^[[:space:]]*PermitRootLogin[[:space:]=]' "$root/etc/ssh/sshd_config" | tail -n 1 |
            sed -E 's/^[[:space:]]*[^[:space:]=]*[[:space:]]*=*[[:space:]]*([^[:space:]#]*).*$/\1/' | tr '[:upper:]' '[:lower:]')
        if [[ -n $sshd && $sshd != "$allow" ]]; then
            printf 'PermitRootLogin is %s in /etc/ssh/sshd_config, ALLOW_SSH_ROOT_USER is %s\n' "$sshd" "$allow"
        elif [[ -z $sshd && $allow != unset ]]; then
            printf 'no PermitRootLogin line in /etc/ssh/sshd_config (rkhunter reads only that file), ALLOW_SSH_ROOT_USER is %s\n' "$allow"
        fi
    fi
    for hidden in /etc/.updated /etc/.resolv.conf.systemd-resolved.bak; do
        [[ -e $root$hidden ]] || continue
        found=0
        while read -ra pats; do
            for pat in "${pats[@]}"; do
                # shellcheck disable=SC2053   # a wildcard in ALLOWHIDDENFILE matches like in rkhunter
                [[ $hidden == $pat ]] && found=1
            done
        done < <(grep -hs '^ALLOWHIDDENFILE=' "${confs[@]}" | sed 's/^ALLOWHIDDENFILE=//' | tr -d "\"'")
        [[ $found -eq 1 ]] || printf 'hidden file %s is not in ALLOWHIDDENFILE\n' "$hidden"
    done
}

# rkhunter_download ROOT: prints, one per line, what lets rkhunter download files as root (CVE-2026-141142),
# from the files under ROOT ("" for this server). rkhunter --update fetches its language files over plain HTTP
# from a fallback mirror and checks only a version number, then loads them as shell code on every scan. With
# no WEB_CMD it uses wget or curl, so only /bin/false stops it:
# - WEB_CMD: the effective value, the last line of rkhunter.conf, rkhunter.conf.local and rkhunter.d/*.conf, with
#   its quotes stripped. Whether rkhunter's get_option strips them too for a *_CMD value does not matter here:
#   with or without its quotes, "/bin/false" cannot download, so both forms pass. The packaged rkhunter.conf
#   sets /bin/false, and a file read later that sets "" removes that lock (the rkhunter step wrote "" before
#   this fix).
# - CRON_DB_UPDATE: starts with y or t in /etc/default/rkhunter, so the weekly cron job runs rkhunter --update.
#   The cron job sources that file as shell: a line may start with "export", and the value ends at a space or
#   a "#" when it has no quotes.
# Test: tests/rkhunter-noise.sh.
rkhunter_download() {
    local root="$1" f cmd cron
    local confs=("$root/etc/rkhunter.conf" "$root/etc/rkhunter.conf.local")
    for f in "$root"/etc/rkhunter.d/*.conf; do
        [[ -e $f ]] && confs+=("$f")
    done
    cmd=$(grep -hs '^WEB_CMD=' "${confs[@]}" | tail -n 1 | sed 's/^WEB_CMD=//' | tr -d "\"'")
    cmd=${cmd%%[[:space:]]*}   # rkhunter runs the first word, so a comment after it changes nothing
    if [[ $cmd != /bin/false ]]; then
        printf 'WEB_CMD is %s, not /bin/false: rkhunter --update would use wget or curl\n' "${cmd:-empty}"
    fi
    cron=$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?CRON_DB_UPDATE=["'\'']?([^"'\''[:space:]#]*).*$/\2/p' \
        "$root/etc/default/rkhunter" 2>/dev/null | tail -n 1)
    if [[ $cron == [YyTt]* ]]; then
        printf 'CRON_DB_UPDATE is %s in /etc/default/rkhunter: the weekly job runs rkhunter --update\n' "$cron"
    fi
    return 0
}

# rkhunter_download_fix ROOT FIX: the fix hint of mon.rkhunter_download, from the files under ROOT ("" for this
# server). The step writes WEB_CMD=/bin/false in rkhunter.conf.local, but rkhunter reads rkhunter.d/*.conf after
# it: when the effective WEB_CMD is not /bin/false and a file there sets WEB_CMD, re-running the step alone
# cannot clear the WARN, so the hint names those files first. Otherwise it is FIX. Test: tests/rkhunter-noise.sh.
rkhunter_download_fix() {
    local root="$1" fix="$2" f files=()
    for f in "$root"/etc/rkhunter.d/*.conf; do
        grep -qs '^WEB_CMD=' "$f" && files+=("${f#"$root"}")
    done
    if [[ ${#files[@]} -gt 0 ]] && rkhunter_download "$root" | grep -q '^WEB_CMD is '; then
        printf 'Remove the WEB_CMD line from %s (rkhunter reads /etc/rkhunter.d/ after rkhunter.conf.local, where the step writes WEB_CMD=/bin/false), then: %s\n' \
            "${files[*]}" "$fix"
    else
        printf '%s\n' "$fix"
    fi
}

# step: rkhunter
if have rkhunter; then
    rk_fix="sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only rkhunter --yes"
    if rk_daily=$(rkhunter_daily /etc/default/rkhunter /usr/sbin/cron /usr/sbin/anacron); then
        result mon.rkhunter PASS "rkhunter" "Installed, daily scan by ${rk_daily}"
    elif [[ $rk_daily == off ]]; then
        result mon.rkhunter WARN "rkhunter" "Installed, but its daily scan is off (CRON_DAILY_RUN in /etc/default/rkhunter)" "$rk_fix"
    else
        result mon.rkhunter WARN "rkhunter" "Installed, but no daily scan runs: no cron, and server-prep-rkhunter.timer is not on" "$rk_fix"
    fi
    # step: rkhunter
    rk_noise=$(rkhunter_noise "" | paste -sd ';' - | sed 's/;/; /g')
    if [[ -z $rk_noise ]]; then
        result mon.rkhunter_config PASS "rkhunter settings" "No warning on every scan from PermitRootLogin or systemd's hidden files"
    elif [[ $rk_noise == *'PermitRootLogin is "'* || $rk_noise == *"PermitRootLogin is '"* ]]; then
        # sshd takes a quoted value, but rkhunter compares it with its quotes, and it strips them from
        # ALLOW_SSH_ROOT_USER: no value there can match, so re-running the step alone cannot clear this.
        result mon.rkhunter_config WARN "rkhunter settings" "Every scan warns: ${rk_noise}" \
            "Remove the quotes around the value of the last PermitRootLogin line in /etc/ssh/sshd_config (rkhunter reads them as part of the value; if it is yes and you did not set it yourself, comment the line out instead), then: sudo sshd -t && sudo systemctl reload ssh && ${rk_fix}"
    elif [[ $rk_noise == *'PermitRootLogin is yes in '* ]]; then
        # The step never writes "yes" there (rkhunter_ssh_root_user): re-running it alone cannot clear this.
        result mon.rkhunter_config WARN "rkhunter settings" "Every scan warns: ${rk_noise}" \
            "If you did not set it yourself, comment out the 'PermitRootLogin yes' line in /etc/ssh/sshd_config (when the ssh step ran, 00-server-prep.conf and server-prep's root access block already set root login), then: sudo sshd -t && sudo systemctl reload ssh && ${rk_fix}"
    else
        result mon.rkhunter_config WARN "rkhunter settings" "Every scan warns: ${rk_noise}" "$rk_fix"
    fi
    # step: rkhunter
    rk_dl=$(rkhunter_download "" | paste -sd ';' - | sed 's/;/; /g')
    if [[ -z $rk_dl ]]; then
        result mon.rkhunter_download PASS "rkhunter downloads" "Locked: WEB_CMD=/bin/false and CRON_DB_UPDATE is off"
    else
        result mon.rkhunter_download WARN "rkhunter downloads" "Can download as root (CVE-2026-141142): ${rk_dl}" \
            "$(rkhunter_download_fix "" "$rk_fix")"
    fi
else
    result mon.rkhunter WARN "rkhunter" "Not installed (rootkit scanner)" "apt install rkhunter"
fi

# step: aide
if ls /var/lib/aide/aide.db* >/dev/null 2>&1; then
    result mon.aide PASS "AIDE" "File-integrity database present"
elif have aide; then
    result mon.aide WARN "AIDE" "Installed but no database" "sudo aideinit"
else
    result mon.aide WARN "AIDE" "Not installed (file-integrity monitoring)" "apt install aide"
fi

# Openship (#54): with PANEL=openship, the auditd step watches the folders where the Openship API keeps
# SSH private keys (OPENSHIP_KEY_DIRS in server-prep.sh), and the aide step leaves out its deploy files.
# Optional, so INFO only. The key folders exist only on the server that runs the Openship API.
# step: auditd
OS_KEY_DIRS=()
for os_dir in /etc/openship/ssh-keys /var/lib/openship/ssh-keys /var/lib/openship/host-ssh; do
    [[ -e $os_dir ]] && OS_KEY_DIRS+=("$os_dir")
done
if [[ ${#OS_KEY_DIRS[@]} -gt 0 ]] && systemctl is-active --quiet auditd 2>/dev/null; then
    if [[ $IS_ROOT -eq 1 ]]; then
        AUDIT_RULES=$(auditctl -l 2>/dev/null)
        OS_UNWATCHED=()
        for os_dir in "${OS_KEY_DIRS[@]}"; do
            # auditctl -l prints a watch as "-w PATH -p wa -k KEY"
            awk -v d="$os_dir" '$1 == "-w" && ($2 == d || $2 == d "/") && / -k panel( |$)/ {f = 1} END {exit !f}' \
                <<<"$AUDIT_RULES" || OS_UNWATCHED+=("$os_dir")
        done
        if [[ ${#OS_UNWATCHED[@]} -eq 0 ]]; then
            result mon.auditd_panel INFO "Openship SSH keys" "Watched by auditd (ausearch -k panel): ${OS_KEY_DIRS[*]}"
        else
            result mon.auditd_panel INFO "Openship SSH keys" "Not watched by auditd: ${OS_UNWATCHED[*]}" \
                "set PANEL=openship in /etc/server-prep/server-prep.conf, then: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only auditd --yes"
        fi
    else
        result mon.auditd_panel INFO "Openship SSH keys" "Found ${OS_KEY_DIRS[*]}; whether auditd watches them is not checked$(need_root_note)"
    fi
fi
# Openship's deploy files are on every server it manages; the aide step writes this drop-in.
# step: aide
if [[ -d /var/lib/openship || -d /etc/openship ]] && have aide; then
    if grep -qs '^!/var/lib/openship/' /etc/aide/aide.conf.d/99_server-prep; then
        result mon.aide_panel INFO "AIDE and Openship" "Openship's deploy files are left out of AIDE; its SSH key folders stay checked"
    else
        result mon.aide_panel INFO "AIDE and Openship" "AIDE also checks Openship's deploy files, so its daily report lists the changes of every deploy" \
            "set PANEL=openship in /etc/server-prep/server-prep.conf, then: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only aide --yes"
    fi
fi

# step: logging
if [[ -d /var/log/journal ]] || grep -qsE '^[[:space:]]*Storage=persistent' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/*.conf; then
    result mon.journal PASS "Persistent logs" "journald keeps logs across reboots"
else
    result mon.journal WARN "Persistent logs" "journald logs are volatile (lost at reboot)" "mkdir /var/log/journal"
fi

# server-prep 1.1.1 and older: run logs readable by every local user (they can hold the Cloudflare
# tunnel token), and a server-prep-notify that puts the Telegram bot token on curl's command line
PREP_LOGS=/var/log/server-prep PREP_NOTIFY=/usr/local/sbin/server-prep-notify
if [[ -d "$PREP_LOGS" || -f "$PREP_NOTIFY" ]]; then
    prep_msg=""; prep_fix=""
    if [[ -d "$PREP_LOGS" ]]; then
        prep_mode=$(stat -c %a "$PREP_LOGS" 2>/dev/null)
        prep_open=0
        [[ $IS_ROOT -eq 1 ]] && prep_open=$(find "$PREP_LOGS" -maxdepth 1 -type f -perm /077 2>/dev/null | wc -l)
        if (( 8#${prep_mode:-700} & 8#077 )); then
            prep_msg="${PREP_LOGS} is ${prep_mode}: local users can read the run logs, and logs from 1.1.1 and older can hold the tunnel token (rotate it if a log left the server); "
        elif [[ $prep_open -gt 0 ]]; then
            prep_msg="${prep_open} file(s) in ${PREP_LOGS} are readable by others, and a copy keeps that mode; "
        fi
        [[ -n "$prep_msg" ]] && prep_fix="sudo chmod 700 ${PREP_LOGS} && sudo find ${PREP_LOGS} -type f -exec chmod 600 {} +; "
    fi
    # the literal text of the old script, not an expansion
    # shellcheck disable=SC2016
    if grep -qsF 'bot${TELEGRAM_BOT_TOKEN}' "$PREP_NOTIFY"; then
        prep_msg+="server-prep-notify puts the Telegram bot token on curl's command line, where ps shows it; "
        prep_fix+="sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only telegram --yes; "
    fi
    if [[ -n "$prep_msg" ]]; then
        result mon.prep_secrets WARN "server-prep secrets" "${prep_msg%; }" "${prep_fix%; }"
    else
        result mon.prep_secrets PASS "server-prep secrets" "Run logs are root only and no bot token is on a command line$(need_root_note)"
    fi
fi

# metrics agent: informational only (optional component)
# step: telegraf
if have telegraf; then
    TG_VER=$(telegraf --version 2>/dev/null | awk '{print $2}')
    if systemctl is-active --quiet telegraf 2>/dev/null; then
        result mon.telegraf INFO "Telegraf" "${TG_VER} running - metrics are being shipped"
    else
        result mon.telegraf INFO "Telegraf" "${TG_VER} installed, service stopped (not configured yet)" \
            "Configure it from telegraf.conf.example (guide: ${PROJECT_URL}/blob/main/docs/monitoring.md), then: systemctl enable --now telegraf"
    fi
fi

# Telegram alerts (the telegram step): informational only. /etc/server-prep is root only (mode 700),
# so the step is found by its world-readable traces. telegram.env holds the bot token: stat it, never
# read or source it.
# step: telegram
TG_ENV=/etc/server-prep/telegram.env TG_HOOK=0
grep -qsE '^[[:space:]]*-?session[[:space:]].*pam_exec\.so.*server-prep-ssh-alert' /etc/pam.d/sshd && TG_HOOK=1
if [[ $TG_HOOK -eq 1 || -f /usr/local/sbin/server-prep-ssh-alert || -f /etc/systemd/system/server-prep-daily-report.timer || -f $TG_ENV ]]; then
    tg_fix=""; tg_step=0
    if [[ $IS_ROOT -eq 1 ]]; then
        if [[ -f $TG_ENV ]]; then
            # root sources telegram.env at every SSH login and for the daily report: only root may write it
            tg_mode="" tg_owner=""
            read -r tg_mode tg_owner <<<"$(stat -c '%a %U' "$TG_ENV" 2>/dev/null)"
            if [[ "$tg_mode" == "600" && "$tg_owner" == root ]]; then
                tg_msg="${TG_ENV} is 600, owned by root"
            else
                tg_msg="${TG_ENV} is ${tg_mode:-unknown}, owned by ${tg_owner:-unknown} (want 600, root)"
                tg_fix="sudo chown root:root ${TG_ENV} && sudo chmod 600 ${TG_ENV}"
            fi
        else
            tg_msg="${TG_ENV} missing"; tg_step=1
        fi
    else
        tg_msg="${TG_ENV} not checked"
    fi
    if [[ $TG_HOOK -eq 1 ]]; then
        tg_msg+=", SSH login hook in /etc/pam.d/sshd"
    elif grep -qsE '^[[:space:]]*#.*server-prep-ssh-alert' /etc/pam.d/sshd; then
        # the telegram step sees the commented line and does not add the hook again
        tg_msg+=", SSH login hook commented out in /etc/pam.d/sshd"
        tg_fix+="${tg_fix:+; }uncomment the server-prep-ssh-alert line in /etc/pam.d/sshd"
    else
        tg_msg+=", no SSH login hook in /etc/pam.d/sshd"; tg_step=1
    fi
    if [[ $tg_step -eq 1 ]]; then
        # the answers file never holds the token: an empty answer keeps only the one in telegram.env
        if [[ $IS_ROOT -ne 1 ]]; then
            tg_tok="type the bot token at the hidden prompt, or leave it empty to keep the installed one"
        elif [[ -f $TG_ENV ]]; then
            tg_tok="leave the token empty to keep the installed one"
        else
            tg_tok="type the bot token at the hidden prompt: no token is installed"
        fi
        tg_fix+="${tg_fix:+; }sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only telegram (${tg_tok})"
    fi
    result mon.telegram INFO "Telegram alerts" "${tg_msg}$(need_root_note)" "$tg_fix"
fi

# ----------------------------------------------------------------------------
# Services
# ----------------------------------------------------------------------------
section services "Services"

SERVICES=$(systemctl list-units --type=service --state=running --no-legend 2>/dev/null | wc -l)
if [[ $SERVICES -lt $SERVICES_WARN ]]; then
    result svc.count PASS "Running services" "${SERVICES} running"
elif [[ $SERVICES -lt $SERVICES_FAIL ]]; then
    result svc.count WARN "Running services" "${SERVICES} running - review the list (systemctl list-units --type=service --state=running)"
else
    result svc.count FAIL "Running services" "${SERVICES} running - large attack surface"
fi

# step: services
UNNEEDED=()
for s in $UNNEEDED_SERVICES; do
    systemctl is-active --quiet "$s" 2>/dev/null && UNNEEDED+=("$s")
done
if [[ ${#UNNEEDED[@]} -gt 0 ]]; then
    result svc.unneeded WARN "Unneeded services" "Running: ${UNNEEDED[*]}" "sudo systemctl disable --now ${UNNEEDED[*]}"
else
    result svc.unneeded PASS "Unneeded services" "None of the usual desktop/legacy services are running"
fi

# step: endlessh
if systemctl is-active --quiet endlessh 2>/dev/null || systemctl is-active --quiet endlessh-go 2>/dev/null; then
    result svc.endlessh INFO "Endlessh" "SSH tarpit is running"
fi

# ----------------------------------------------------------------------------
# Resources
# ----------------------------------------------------------------------------
section resources "Resources"

DISK_PCT=$(df -P / | awk 'NR==2 {print int($5)}')
DISK_TXT=$(df -h / | awk 'NR==2 {print $3" used of "$2", "$4" free"}')
if [[ $DISK_PCT -lt $RESOURCE_WARN ]]; then result res.disk PASS "Disk usage" "${DISK_PCT}% (${DISK_TXT})"
elif [[ $DISK_PCT -lt $RESOURCE_FAIL ]]; then result res.disk WARN "Disk usage" "${DISK_PCT}% (${DISK_TXT})" "docker system prune / clean logs"
else result res.disk FAIL "Disk usage" "${DISK_PCT}% (${DISK_TXT})" "docker system prune / clean logs"
fi

MEM_PCT=$(free | awk '/^Mem:/ {printf "%.0f", ($2-$7)/$2*100}')
MEM_TXT=$(free -h | awk '/^Mem:/ {print $7" available of "$2}')
if [[ $MEM_PCT -lt $RESOURCE_WARN ]]; then result res.memory PASS "Memory usage" "${MEM_PCT}% (${MEM_TXT})"
elif [[ $MEM_PCT -lt $RESOURCE_FAIL ]]; then result res.memory WARN "Memory usage" "${MEM_PCT}% (${MEM_TXT})"
else result res.memory FAIL "Memory usage" "${MEM_PCT}% (${MEM_TXT})"
fi

# step: logging
SWAP_TOTAL=$(free | awk '/^Swap:/ {print $2}')
if [[ ${SWAP_TOTAL:-0} -gt 0 ]]; then
    result res.swap PASS "Swap" "$(free -h | awk '/^Swap:/ {print $2}') configured"
else
    result res.swap WARN "Swap" "No swap - builds can be OOM-killed" "fallocate -l 2G /swapfile && mkswap/swapon + fstab"
fi

CORES=$(nproc)
LOAD1=$(awk '{print $1}' /proc/loadavg)
if awk -v l="$LOAD1" -v c="$CORES" 'BEGIN{exit !(l < c*0.7)}'; then
    result res.load PASS "CPU load" "load ${LOAD1} on ${CORES} cores"
elif awk -v l="$LOAD1" -v c="$CORES" 'BEGIN{exit !(l < c)}'; then
    result res.load WARN "CPU load" "load ${LOAD1} on ${CORES} cores"
else
    result res.load FAIL "CPU load" "load ${LOAD1} on ${CORES} cores"
fi

# The built-in Docker log drivers that refuse max-size and max-file: dockerd does not start when its
# default driver is one of them and log-opts sets either (issue #239). json-file and local take them,
# none takes any option, and a plugin driver gets them as they are. The same list is in server-prep.sh
# (tests/audit-docker-logs.sh checks that they match).
DOCKER_NO_ROTATION_DRIVERS="journald syslog gelf fluentd awslogs splunk gcplogs logentries"
# The command that removes max-size and max-file from log-opts, then restarts Docker: jq runs as root
# and the file is written only when jq read it (a pipe from jq to "sudo tee" would empty daemon.json when
# jq fails, and still restart Docker). The same line is in server-prep.sh (tests/audit-docker-logs.sh).
DOCKER_LOG_OPTS_FIX="daemon_json=\"\$(sudo jq 'del(.[\"log-opts\"][\"max-size\", \"max-file\"])' /etc/docker/daemon.json)\" && sudo cp /etc/docker/daemon.json /etc/docker/daemon.json.bak && printf '%s\n' \"\$daemon_json\" | sudo tee /etc/docker/daemon.json > /dev/null && sudo systemctl restart docker"

# docker_log_rotation FILE: the dock.log_rotation result for the Docker daemon config FILE
# (/etc/docker/daemon.json; missing, empty or unreadable means Docker's defaults). Sets DLR_STATUS
# (PASS, WARN, FAIL or INFO), DLR_MSG and DLR_FIX (empty when there is nothing to fix). It reads the
# default log driver ("log-driver", json-file when unset) and the max-size and max-file of "log-opts"
# with jq, or with sed and grep on the text when jq is missing or cannot read the file. Only json-file
# and local take max-size and max-file, local rotates by default (20m x 5) and journald limits its own
# size, so the driver decides and max-size alone never passes. Test: tests/audit-docker-logs.sh.
docker_log_rotation() {
    local f="$1" text="" flat driver="" size="" opts=no fields byjq=0
    DLR_STATUS=""; DLR_MSG=""; DLR_FIX=""
    [[ -r $f ]] && text="$(cat -- "$f" 2>/dev/null)"
    if [[ -n ${text//[[:space:]]/} ]] && have jq &&
        fields="$(jq -r '(.["log-driver"] // "json-file" | tostring),
                         (.["log-opts"] | if type == "object" then .["max-size"] // "" | tostring else "" end),
                         (.["log-opts"] | if type == "object" and (has("max-size") or has("max-file")) then "yes" else "no" end)' \
                  <<<"$text" 2>/dev/null)"; then
        { read -r driver; read -r size; read -r opts; } <<<"$fields"
        byjq=1
    else
        flat="$(tr '\r\n\t' '   ' <<<"$text")"
        driver="$(sed -nE 's/.*"log-driver"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' <<<"$flat")"
        size="$(sed -nE 's/.*"max-size"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' <<<"$flat")"
        grep -qE '"max-(size|file)"[[:space:]]*:' <<<"$flat" && opts=yes
    fi
    [[ -n $driver ]] || driver="json-file"
    case $driver in
        json-file)
            if [[ -n $size ]]; then
                DLR_STATUS=PASS; DLR_MSG="json-file driver, max-size ${size} in ${f}"
            else
                DLR_STATUS=WARN; DLR_MSG="Container logs grow without limit (json-file driver, no max-size in ${f})"
                DLR_FIX='"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"} in /etc/docker/daemon.json'
            fi ;;
        local)
            DLR_STATUS=PASS
            if [[ -n $size ]]; then DLR_MSG="local driver, max-size ${size} in ${f}"; else DLR_MSG="local driver: rotates by default (20m x 5)"; fi ;;
        none)
            DLR_STATUS=INFO; DLR_MSG="log driver none: containers keep no logs" ;;
        *)
            if [[ " $DOCKER_NO_ROTATION_DRIVERS " == *" $driver "* && $opts == yes ]]; then
                DLR_STATUS=FAIL
                DLR_MSG="max-size or max-file set in ${f} for the ${driver} log driver, which refuses them: Docker will not start (the fix restarts Docker and its running containers)"
                # jq could not read the file (missing, or not valid JSON): the command would stop at jq
                if [[ $byjq -eq 1 ]]; then DLR_FIX="$DOCKER_LOG_OPTS_FIX"
                else DLR_FIX="remove max-size and max-file from log-opts in ${f} by hand, then restart Docker and its running containers: sudo systemctl restart docker"; fi
            elif [[ $driver == journald ]]; then
                DLR_STATUS=PASS; DLR_MSG="journald driver: the journal limits its own size (SystemMaxUse)"
            else
                DLR_STATUS=INFO; DLR_MSG="logs go to ${driver}: rotation is up to that system"
            fi ;;
    esac
}

# ----------------------------------------------------------------------------
# Docker
# ----------------------------------------------------------------------------
if have docker; then
    section docker "Docker"
    # step: docker
    if [[ $DOCKER_ACTIVE -eq 1 ]]; then
        dver=$(docker version --format '{{.Server.Version}}' 2>/dev/null | head -1)
        result dock.running PASS "Docker engine" "Running${dver:+ (v${dver})}"
    else
        result dock.running WARN "Docker engine" "Installed but not running"
    fi
    docker_log_rotation /etc/docker/daemon.json
    # a daemon.json only root can read (600) looks like no file: say so
    [[ -e /etc/docker/daemon.json && ! -r /etc/docker/daemon.json ]] && DLR_MSG+="$(need_root_note)"
    case $DLR_STATUS in
        PASS) result dock.log_rotation PASS "Container log rotation" "$DLR_MSG" ;;
        WARN) result dock.log_rotation WARN "Container log rotation" "$DLR_MSG" "$DLR_FIX" ;;
        FAIL) result dock.log_rotation FAIL "Container log rotation" "$DLR_MSG" "$DLR_FIX" ;;
        *)    result dock.log_rotation INFO "Container log rotation" "$DLR_MSG" ;;
    esac
    if [[ $DOCKER_ACTIVE -eq 1 && $IS_ROOT -eq 1 ]]; then
        PRIV=()
        while read -r cid; do
            [[ -z "$cid" ]] && continue
            if [[ "$(docker inspect -f '{{.HostConfig.Privileged}}' "$cid" 2>/dev/null)" == "true" ]]; then
                PRIV+=("$(docker inspect -f '{{.Name}}' "$cid" | tr -d /)")
            fi
        done < <(docker ps -q)
        if [[ ${#PRIV[@]} -gt 0 ]]; then
            result dock.privileged WARN "Privileged containers" "${PRIV[*]}" "Avoid --privileged unless required"
        else
            result dock.privileged PASS "Privileged containers" "None"
        fi
    fi
    DG=$(getent group docker | cut -d: -f4)
    [[ -n "$DG" ]] && result dock.group INFO "docker group" "Members (= root-equivalent): ${DG}"
fi

# ----------------------------------------------------------------------------
# Deployment panel readiness (Coolify, Dokploy, Openship...)
# ----------------------------------------------------------------------------
section panel "Panel readiness (Coolify, Dokploy...)"

MISSING=()
for c in curl wget git jq openssl; do have "$c" || MISSING+=("$c"); done
if [[ ${#MISSING[@]} -eq 0 ]]; then
    result panel.tools PASS "Required tools" "curl wget git jq openssl present"
else
    result panel.tools WARN "Required tools" "Missing: ${MISSING[*]}" "apt install ${MISSING[*]}"
fi

if [[ $DOCKER_ACTIVE -eq 1 ]]; then
    if docker compose version >/dev/null 2>&1; then
        result panel.docker PASS "Docker + Compose" "Docker and the compose plugin are available"
    else
        result panel.docker WARN "Docker + Compose" "Compose plugin missing" "apt install docker-compose-plugin"
    fi
else
    result panel.docker INFO "Docker + Compose" "Docker not running - most panels install it when the server is added"
fi

# step: users
if [[ $IS_ROOT -eq 1 ]]; then
    if [[ -s /root/.ssh/authorized_keys ]]; then
        result panel.root_key PASS "Panel SSH access" "root has authorized key(s) - use the matching private key in the panel"
    elif grep -hsE '^[^#].*NOPASSWD:[[:space:]]*ALL' /etc/sudoers.d/* >/dev/null; then
        result panel.root_key INFO "Panel SSH access" "No root key; a NOPASSWD sudo user exists (panel non-root mode)"
    else
        result panel.root_key WARN "Panel SSH access" "No key for root and no passwordless-sudo user - a panel cannot connect" \
            "Add the panel's public key to /root/.ssh/authorized_keys"
    fi
fi

[[ -d /data/coolify ]] && result panel.data_dir INFO "Panel data" "/data/coolify exists (Coolify manages or prepared this server)"
[[ -d /etc/dokploy ]] && result panel.data_dir INFO "Panel data" "/etc/dokploy exists (Dokploy manages this server)"
if [[ $DOCKER_ACTIVE -eq 1 && $IS_ROOT -eq 1 ]]; then
    PROXY=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -m1 -E '^(coolify-proxy|dokploy-traefik)$')
    [[ -n "$PROXY" ]] && result panel.proxy INFO "Panel proxy" "${PROXY} container is running"
fi

# Cloudflare Tunnel (the cloudflared step): informational only. For apps, cloudflared usually runs as
# a panel Service, a container that Coolify gives a generated name, so match the image
# (cloudflare/cloudflared, any tag or digest) or a name that contains cloudflared.
# step: cloudflared
CF_SVC=0 CF_CTR=""
systemctl is-active --quiet cloudflared 2>/dev/null && CF_SVC=1
if [[ $DOCKER_ACTIVE -eq 1 && $IS_ROOT -eq 1 ]]; then
    CF_CTR=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | awk 'index(tolower($0), "cloudflared") {print $1; exit}')
fi
if [[ $CF_SVC -eq 1 || -n "$CF_CTR" ]] || have cloudflared || [[ -f /etc/systemd/system/cloudflared.service ]]; then
    if [[ $CF_SVC -eq 1 && -n "$CF_CTR" ]]; then
        result panel.cloudflared INFO "Cloudflare Tunnel" "cloudflared service active; the ${CF_CTR} container also runs as a panel service"
    elif [[ $CF_SVC -eq 1 ]]; then
        result panel.cloudflared INFO "Cloudflare Tunnel" "cloudflared service active"
    elif [[ -n "$CF_CTR" ]]; then
        result panel.cloudflared INFO "Cloudflare Tunnel" "cloudflared runs as a panel service (${CF_CTR} container)"
    else
        # without root the container probe does not run
        cf_note=""; [[ $DOCKER_ACTIVE -eq 1 ]] && cf_note=$(need_root_note)
        # never hint at 'cloudflared service install <TOKEN>': sudo, the journal and the shell history keep
        # the whole command line, token included. The cloudflared step takes it at a hidden prompt instead.
        if [[ -f /etc/systemd/system/cloudflared.service || "$(systemctl show -p LoadState --value cloudflared 2>/dev/null)" == loaded ]]; then
            cf_fix="sudo systemctl enable --now cloudflared"
        else
            cf_fix="sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only cloudflared (keep cloudflared in the access methods and type the tunnel token at the hidden prompt)"
        fi
        result panel.cloudflared INFO "Cloudflare Tunnel" "cloudflared installed but not running${cf_note}" \
            "${cf_fix}; for apps, run cloudflared as a panel Service: ${PROJECT_URL}/blob/main/docs/cloudflare-tunnel.md"
    fi
fi

# ----------------------------------------------------------------------------
# Summary & reports
# ----------------------------------------------------------------------------
N_PASS=0; N_WARN=0; N_FAIL=0; N_INFO=0
for s in "${R_STATUS[@]}"; do
    case "$s" in PASS) ((N_PASS++)) ;; WARN) ((N_WARN++)) ;; FAIL) ((N_FAIL++)) ;; *) ((N_INFO++)) ;; esac
done
SCORED=$((N_PASS + N_WARN + N_FAIL))
SCORE=0
[[ $SCORED -gt 0 ]] && SCORE=$(( (N_PASS * 100 + N_WARN * 50) / SCORED ))

out ""
out "${C_BOLD}Score: ${SCORE}/100${C_0} - ${C_GREEN}${N_PASS} PASS${C_0}, ${C_YELLOW}${N_WARN} WARN${C_0}, ${C_RED}${N_FAIL} FAIL${C_0}, ${N_INFO} INFO"

json_esc() {
    local s="$1" i hex c rep
    s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/}
    # JSON forbids raw 0x01-0x1F and a file name can hold ESC, so each one left becomes \u00XX.
    if [[ $s == *[[:cntrl:]]* ]]; then
        for ((i = 1; i < 32; i++)); do
            printf -v hex '%02x' "$i"
            printf -v c '%b' "\\x$hex"
            [[ $s == *"$c"* ]] || continue
            printf -v rep '\\u%04x' "$i"
            s=${s//"$c"/"$rep"}
        done
    fi
    printf '%s' "$s"
}

if [[ $NO_TXT -eq 0 ]]; then
    mkdir -p "$(dirname "$TXT_OUT")"
    {
        echo "server-audit v${AUDIT_VERSION}"
        echo "Host: ${HOST} | OS: ${OS_PRETTY} | Kernel: ${KERNEL} | Public IP: ${PUBLIC_IP}"
        echo "Date: ${STARTED_AT} | Run as root: $([[ $IS_ROOT -eq 1 ]] && echo yes || echo no)"
        echo "================================"
        last=""
        for i in "${!R_ID[@]}"; do
            if [[ "${R_CAT[$i]}" != "$last" ]]; then echo; echo "## ${R_CAT[$i]}"; last="${R_CAT[$i]}"; fi
            echo "[${R_STATUS[$i]}] ${R_TITLE[$i]} - ${R_MSG[$i]}"
            [[ -n "${R_FIX[$i]}" && "${R_STATUS[$i]}" =~ ^(WARN|FAIL)$ ]] && echo "       fix: ${R_FIX[$i]}"
        done
        echo
        echo "================================"
        echo "Score: ${SCORE}/100 - ${N_PASS} PASS, ${N_WARN} WARN, ${N_FAIL} FAIL, ${N_INFO} INFO"
    } > "$TXT_OUT"
    out "Text report: ${TXT_OUT}"
fi

if [[ -n "$TSV_OUT" ]]; then
    : > "$TSV_OUT"
    for i in "${!R_ID[@]}"; do
        printf '%s\t%s\t%s\t%s\n' "${R_ID[$i]}" "${R_STATUS[$i]}" "${R_TITLE[$i]}" "${R_MSG[$i]//$'\t'/ }" >> "$TSV_OUT"
    done
fi

if [[ -n "$MD_OUT" ]]; then
    {
        echo "# Server audit - ${HOST}"
        echo
        echo "| | |"; echo "|---|---|"
        echo "| Date | ${STARTED_AT} |"
        echo "| OS | ${OS_PRETTY} (kernel ${KERNEL}) |"
        echo "| Public IP | ${PUBLIC_IP} |"
        echo "| Score | **${SCORE}/100** - ${N_PASS} PASS, ${N_WARN} WARN, ${N_FAIL} FAIL |"
        last=""
        for i in "${!R_ID[@]}"; do
            if [[ "${R_CAT[$i]}" != "$last" ]]; then
                echo; echo "## ${R_CAT[$i]}"; echo
                echo "| Status | Check | Result | Fix |"; echo "|---|---|---|---|"
                last="${R_CAT[$i]}"
            fi
            fix=""; [[ "${R_STATUS[$i]}" =~ ^(WARN|FAIL)$ ]] && fix="${R_FIX[$i]}"
            printf '| %s | %s | %s | %s |\n' "${R_STATUS[$i]}" "${R_TITLE[$i]}" "${R_MSG[$i]//|/\\|}" "${fix//|/\\|}"
        done
    } > "$MD_OUT"
    out "Markdown report: ${MD_OUT}"
fi

if [[ -n "$JSON_OUT" ]]; then
    {
        printf '{"tool":"server-audit","version":"%s","schema_version":1,"host":"%s","os":"%s","kernel":"%s","public_ip":"%s","date":"%s","root":%s,' \
            "$AUDIT_VERSION" "$(json_esc "$HOST")" "$(json_esc "$OS_PRETTY")" "$KERNEL" "$(json_esc "$PUBLIC_IP")" "$STARTED_AT" \
            "$([[ $IS_ROOT -eq 1 ]] && echo true || echo false)"
        printf '"score":%d,"summary":{"pass":%d,"warn":%d,"fail":%d,"info":%d},"checks":[' \
            "$SCORE" "$N_PASS" "$N_WARN" "$N_FAIL" "$N_INFO"
        for i in "${!R_ID[@]}"; do
            [[ $i -gt 0 ]] && printf ','
            printf '{"id":"%s","category":"%s","status":"%s","title":"%s","message":"%s","fix":"%s"}' \
                "${R_ID[$i]}" "${R_CAT[$i]}" "${R_STATUS[$i]}" "$(json_esc "${R_TITLE[$i]}")" \
                "$(json_esc "${R_MSG[$i]}")" "$(json_esc "${R_FIX[$i]}")"
        done
        printf ']}\n'
    } > "$JSON_OUT"
    out "JSON report: ${JSON_OUT}"
fi

if [[ -n "${SUDO_USER:-}" && $IS_ROOT -eq 1 ]]; then
    for f in "$TXT_OUT" "$MD_OUT" "$JSON_OUT" "$TSV_OUT"; do
        [[ -n "$f" && -f "$f" ]] && chown "$SUDO_USER": "$f" 2>/dev/null
    done
fi

[[ $N_FAIL -eq 0 ]]
