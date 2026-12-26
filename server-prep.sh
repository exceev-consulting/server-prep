#!/usr/bin/env bash
# =============================================================================
# server-prep.sh - Secure a Debian/Ubuntu server (VPS or dedicated) and prepare it
#                 for a self-hosted PaaS panel (Coolify, Dokploy, Openship...)
#
#   Interactive:      sudo ./server-prep.sh
#   From a config:    sudo ./server-prep.sh --config server-prep.conf --yes
#   Check a config:   ./server-prep.sh --config server-prep.conf --validate   (no root needed)
#   Preview only:     sudo ./server-prep.sh --dry-run
#   Some steps only:  sudo ./server-prep.sh --only ssh,firewall
#
# Every step is idempotent (safe to re-run), backs up files before changing
# them and is recorded in a Markdown report together with a before/after run
# of server-audit.sh.
# =============================================================================

set -u   # no pipefail: "cmd | grep -q" would turn SIGPIPE into false negatives
shopt -s lastpipe   # "... | write_file" must run in this shell to record changes

PREP_VERSION="1.2.0"
# Only look for a sibling audit when running from a file, not stdin or bash -c.
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
TS="$(date +%Y%m%d_%H%M%S)"
HOST_SHORT="$(hostname -s)"

STATE_DIR=/var/lib/server-prep
BACKUP_DIR="$STATE_DIR/backups/$TS"
LOG_DIR=/var/log/server-prep
LOG_FILE="$LOG_DIR/run-$TS.log"
REPORT_DIR=/root/server-prep-reports
REPORT_FILE="$REPORT_DIR/server-prep-report-${HOST_SHORT}-${TS}.md"
CONF_DIR=/etc/server-prep

ALL_STEPS="update users docker firewall ssh ips unattended sysctl auth services laptop logging auditd rkhunter aide endlessh telegraf telegram cloudflared suid"

# ----------------------------------------------------------------------------
# Settings (all can come from --config FILE or environment variables)
# ----------------------------------------------------------------------------
ADMIN_USER="${ADMIN_USER:-}"
ADMIN_PUBKEY="${ADMIN_PUBKEY:-}"
PANEL="${PANEL:-}"                            # coolify, dokploy, openship... (messages; coolify and openship also set panel paths; empty = none)
PANEL_PUBKEY="${PANEL_PUBKEY:-}"
PANEL_ACCESS="${PANEL_ACCESS:-}"              # cloudflared,tailscale,public (comma list)
PANEL_IP="${PANEL_IP:-}"                      # public IP of the panel server (public mode)
CLOUDFLARED_TOKEN="${CLOUDFLARED_TOKEN:-}"
SSH_PORT="${SSH_PORT:-822}"
ADMIN_IPS="${ADMIN_IPS:-}"                    # IPs/CIDRs allowed to SSH (space/comma list)
EXPOSE_WEB="${EXPOSE_WEB:-}"                  # yes/no: open 80/443 to the internet
EXTRA_PORTS="${EXTRA_PORTS:-}"                # open to everyone, e.g. "51820/udp" (WireGuard): never a panel dashboard or a database
TIMEZONE="${TIMEZONE:-}"
INSTALL_FAIL2BAN="${INSTALL_FAIL2BAN:-yes}"
INSTALL_CROWDSEC="${INSTALL_CROWDSEC:-yes}"
CROWDSEC_ENROLL_KEY="${CROWDSEC_ENROLL_KEY:-}"
CROWDSEC_LAPI_PORT="${CROWDSEC_LAPI_PORT:-8091}"   # 8080 is used by Traefik dashboards (Coolify, Dokploy)
INSTALL_DOCKER="${INSTALL_DOCKER:-yes}"
DOCKER_AUTO_UPDATE="${DOCKER_AUTO_UPDATE:-yes}"
THIRD_PARTY_AUTO_UPDATE="${THIRD_PARTY_AUTO_UPDATE:-yes}"   # CrowdSec, cloudflared, Telegraf, Tailscale in unattended-upgrades
AUTO_REBOOT="${AUTO_REBOOT:-no}"
AUTO_REBOOT_TIME="${AUTO_REBOOT_TIME:-04:00}"
DISABLE_SERVICES="${DISABLE_SERVICES:-}"      # filled interactively; empty = all candidates, none = nothing
HEADLESS="${HEADLESS:-no}"
LAPTOP_MODE="${LAPTOP_MODE:-auto}"
INSTALL_AUDITD="${INSTALL_AUDITD:-yes}"
INSTALL_RKHUNTER="${INSTALL_RKHUNTER:-yes}"
INSTALL_AIDE="${INSTALL_AIDE:-yes}"
INSTALL_ENDLESSH="${INSTALL_ENDLESSH:-yes}"
INSTALL_TELEGRAF="${INSTALL_TELEGRAF:-yes}"   # metrics agent (InfluxData repo), installed but left unconfigured
TELEGRAM_ENABLE="${TELEGRAM_ENABLE:-no}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
TELEGRAM_IGNORE_USERS="${TELEGRAM_IGNORE_USERS:-root}"   # the panel logs in as root constantly
SWAP_SIZE="${SWAP_SIZE:-2G}"
PTRACE_SCOPE="${PTRACE_SCOPE:-2}"
SESSION_TIMEOUT="${SESSION_TIMEOUT:-900}"     # seconds before an idle bash shell closes (TMOUT); 0 = off
AUDIT_SCRIPT="${AUDIT_SCRIPT:-}"
AUDIT_URL="${AUDIT_URL:-}"                    # raw URL of server-audit.sh (single-file installs)
PROJECT_URL="https://github.com/exceev-consulting/server-prep"   # guides linked from messages (release downloads have no docs/)

# Every key a config file may set, for --validate: the settings above (keep both in sync,
# tests/validate-config.sh checks it), ONLY and SKIP (a config can set them too) and the old COOLIFY_* names.
# --validate checks every INSTALL_* setting as yes/no; another yes/no setting, or one with a format, also goes
# into validate_values (tests/validate-config.sh fails on a yes/no setting it does not check).
KNOWN_SETTINGS="ADMIN_USER ADMIN_PUBKEY PANEL PANEL_PUBKEY PANEL_ACCESS PANEL_IP CLOUDFLARED_TOKEN SSH_PORT ADMIN_IPS \
EXPOSE_WEB EXTRA_PORTS TIMEZONE INSTALL_FAIL2BAN INSTALL_CROWDSEC CROWDSEC_ENROLL_KEY CROWDSEC_LAPI_PORT INSTALL_DOCKER \
DOCKER_AUTO_UPDATE THIRD_PARTY_AUTO_UPDATE AUTO_REBOOT AUTO_REBOOT_TIME DISABLE_SERVICES HEADLESS LAPTOP_MODE INSTALL_AUDITD INSTALL_RKHUNTER \
INSTALL_AIDE INSTALL_ENDLESSH INSTALL_TELEGRAF TELEGRAM_ENABLE TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID TELEGRAM_IGNORE_USERS \
SWAP_SIZE PTRACE_SCOPE SESSION_TIMEOUT AUDIT_SCRIPT AUDIT_URL ONLY SKIP COOLIFY_PUBKEY COOLIFY_ACCESS COOLIFY_IP"

SERVICE_CANDIDATES="avahi-daemon cups cups-browsed bluetooth ModemManager apport"

DRY_RUN=0
INTERACTIVE=1
ASSUME_YES=0
FORCE=0   # --force: with --yes, yes to the questions whose default is no (confirm)
ONLY=""
SKIP=""
CLI_ONLY=""       # the --only value: it replaces ONLY once the config file is sourced (issue #276)
CLI_SKIP=""       # the --skip value: it is added to the config's SKIP
CONFIG_FILE=""
SAVED_ANSWERS=0   # 1 when --config is an answers file that save_answers wrote
OLD_EMPTY_SERVICES=0   # 1 when those answers hold an empty DISABLE_SERVICES, as 1.1.1 or older saved "keep every service"
VALIDATE=0
UPGRADE=0

usage() {
    cat <<EOF
server-prep.sh v${PREP_VERSION} - secure a Debian/Ubuntu server (VPS or dedicated) for a self-hosted PaaS panel

Usage: sudo $0 [options]

  --config FILE        read settings from FILE (see server-prep.conf.example)
  --validate           check the --config FILE and exit (no root, runs nothing, writes nothing)
  --upgrade            replace these scripts with the latest release, after checking every file against
                       the release's SHA256SUMS (asks first; --yes to skip the question, --dry-run to only show)
  --yes                non-interactive: use config/env values and each question's default (a default-no
                       question stays no); the SSH step checks the login itself before it closes the old port
  --force              with --yes: also yes to the default-no questions (Docker restart, no SSH key for the
                       admin: the login check skips its key check, console login only). Without --yes: nothing
  --dry-run            show what would change, change nothing
  --only a,b,c         run only these steps (replaces ONLY from --config)
  --skip a,b,c         skip these steps (adds to SKIP from --config)
  --list-steps         print the step names
  -h, --help           this help

Exit codes:
  0  every selected step completed (or was skipped); with --validate: the config has no error (warnings allowed);
     with --upgrade: upgraded, already up to date, or nothing to do
  1  a step failed, or the run stopped early (not root, unsupported OS, aborted, invalid settings);
     with --validate: the config has at least one error; with --upgrade: download, check or replace failed
  2  command-line usage error, including an unknown --only or --skip name, or --validate without --config

Steps: ${ALL_STEPS}
EOF
}

invalid_steps() {   # invalid_steps NAMES...: print names not in ALL_STEPS
    local name
    for name in "$@"; do
        [[ " $ALL_STEPS " == *" $name "* ]] || printf '%s\n' "$name"
    done
}

# split_steps VALUE: the names of VALUE split at blanks and line breaks, as --validate reads ONLY and SKIP,
# each name once, one space apart. A comma stays in the name, so the step check rejects it.
split_steps() {
    local words word out=""
    read -rd '' -a words <<< "$1" || :   # -d '': every line; read returns 1 at the end of the input
    for word in "${words[@]}"; do
        [[ " $out " == *" $word "* ]] || out="${out:+$out }$word"
    done
    printf '%s\n' "$out"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) [[ $# -ge 2 ]] || { echo "--config needs a value" >&2; exit 2; }; CONFIG_FILE="$2"; shift 2 ;;
        --yes|-y) ASSUME_YES=1; INTERACTIVE=0; shift ;;
        --force) FORCE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --validate) VALIDATE=1; shift ;;
        --upgrade) UPGRADE=1; shift ;;
        --only) [[ $# -ge 2 && -n "${2//[,[:space:]]/}" ]] || { echo "--only needs a value" >&2; exit 2; }; CLI_ONLY="$(split_steps "${2//,/ }")"; shift 2 ;;
        --skip) [[ $# -ge 2 ]] || { echo "--skip needs a value" >&2; exit 2; }; CLI_SKIP="$(split_steps "${2//,/ }")"; shift 2 ;;
        --list-steps) echo "$ALL_STEPS"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

check_step_names() {   # check_step_names NAMES...
    local bad_steps
    bad_steps="$(invalid_steps "$@" | paste -sd ' ' -)"
    if [[ -n "$bad_steps" ]]; then
        echo "Unknown step: ${bad_steps}" >&2
        echo "Valid steps: ${ALL_STEPS}" >&2
        exit 2
    fi
}

read -ra parsed_only <<< "$CLI_ONLY"
read -ra parsed_skip <<< "$CLI_SKIP"
check_step_names "${parsed_only[@]}" "${parsed_skip[@]}"
if [[ $FORCE -eq 1 && $ASSUME_YES -eq 0 && $VALIDATE -eq 0 && $UPGRADE -eq 0 ]]; then
    echo "--force does nothing without --yes: each question still asks." >&2
fi

# ----------------------------------------------------------------------------
# Config check (--validate): runs before the file is sourced, never runs it, writes nothing
# ----------------------------------------------------------------------------
valid_pubkey() { [[ -n "$1" ]] && ssh-keygen -l -f /dev/stdin <<<"$1" >/dev/null 2>&1; }

# The helpers below print with printf only: the output helpers and the log do not exist yet.
vsay() {   # vsay ERROR|WARN|NOTE LINE MESSAGE: print one finding and count it for the total
    case "$1" in
        ERROR) v_errors=$((v_errors + 1)) ;;
        WARN) v_warns=$((v_warns + 1)) ;;
        *) v_notes=$((v_notes + 1)) ;;
    esac
    [[ $2 == - ]] && v_dash=1
    printf '%s %s:%s %s\n' "$1" "$v_file" "$2" "$3"
}
vline() {   # vline KEY: the file line that sets KEY (or its old COOLIFY_* name), - when the value is a default or from the environment
    local old=""
    [[ $1 == PANEL_PUBKEY || $1 == PANEL_ACCESS || $1 == PANEL_IP ]] && old="COOLIFY_${1#PANEL_}"
    if [[ -n "${v_line[$1]:-}" ]]; then
        printf '%s' "${v_line[$1]}"
    elif [[ -n "$old" && -n "${v_line[$old]:-}" ]]; then
        printf '%s' "${v_line[$old]}"
    else
        printf '%s' -
    fi
}
looks_like_token() {   # looks_like_token VALUE: true for a Telegram bot token, or a run of 20+ letters, digits, _ or -
    # that mixes two of lowercase, uppercase and digits (an enroll key, an auth key...). Settings like IPs,
    # timezones and service names never have one.
    local w kinds
    local -a words=()
    [[ "$1" =~ [0-9]+:[A-Za-z0-9_-]{20,} ]] && return 0
    read -ra words <<< "${1//[^A-Za-z0-9_-]/ }"
    for w in "${words[@]}"; do
        [[ ${#w} -ge 20 ]] || continue
        kinds=0
        [[ $w == *[[:lower:]]* ]] && kinds=$((kinds + 1))
        [[ $w == *[[:upper:]]* ]] && kinds=$((kinds + 1))
        [[ $w == *[[:digit:]]* ]] && kinds=$((kinds + 1))
        [[ $kinds -ge 2 ]] && return 0
    done
    return 1
}
vq() {   # vq VALUE: the value in quotes when it is short and plain, so a message never prints control characters,
    # and never when it looks like a token pasted into the wrong setting (the output gets pasted for help)
    local plain='^[A-Za-z0-9 ._:/,+@=-]{0,60}$'
    if ! [[ "$1" =~ $plain ]]; then
        printf 'a value with special characters'
    elif looks_like_token "$1"; then
        printf 'a value that looks like a token (not shown)'
    else
        printf '"%s"' "$1"
    fi
}
vtotal() {   # vtotal: print the total, return 1 when there is an error
    [[ $v_dash -eq 1 ]] &&
        printf '(- instead of a line number: the finding is about the whole file, or about a value the file does not set, so the default or a variable exported in your shell is used)\n'
    if [[ $v_errors -gt 0 ]]; then
        printf '%s error(s), %s warning(s), %s note(s): fix the errors, then run --validate again\n' \
            "$v_errors" "$v_warns" "$v_notes"
        return 1
    fi
    printf 'config OK (%s warning(s), %s note(s))\n' "$v_warns" "$v_notes"
}

edit_distance() {   # edit_distance A B: Levenshtein distance between two setting names
    local a="$1" b="$2" i j cost best
    local -a d_prev=() d_cur=()
    for (( j = 0; j <= ${#b}; j++ )); do d_prev[j]=$j; done
    for (( i = 1; i <= ${#a}; i++ )); do
        d_cur=("$i")
        for (( j = 1; j <= ${#b}; j++ )); do
            cost=1; [[ "${a:i-1:1}" == "${b:j-1:1}" ]] && cost=0
            best=$(( d_prev[j] + 1 ))
            (( d_cur[j-1] + 1 < best )) && best=$(( d_cur[j-1] + 1 ))
            (( d_prev[j-1] + cost < best )) && best=$(( d_prev[j-1] + cost ))
            d_cur[j]=$best
        done
        d_prev=("${d_cur[@]}")
    done
    printf '%s\n' "${d_prev[${#b}]}"
}

valid_ip() {   # valid_ip ADDR[/PREFIX]: an IPv4 or IPv6 address or network
    # no leading zero in an IPv4 number or a prefix length: ufw refuses 192.168.001.050 (inet_pton)
    local addr="${1%%/*}" max=32 hex='[0-9A-Fa-f]{1,4}' num='(0|[1-9][0-9]{0,2})' o side colons n=0
    if [[ "$addr" =~ ^${num}\.${num}\.${num}\.${num}$ ]]; then
        for o in "${BASH_REMATCH[@]:1}"; do
            (( 10#$o <= 255 )) || return 1
        done
    elif [[ "$addr" == *::* ]]; then
        max=128
        # one :: at most, and 7 groups at most around it
        for side in "${addr%%::*}" "${addr#*::}"; do
            [[ -z "$side" ]] && continue
            [[ "$side" =~ ^${hex}(:${hex})*$ ]] || return 1
            colons="${side//[^:]/}"
            n=$(( n + ${#colons} + 1 ))
        done
        [[ $n -le 7 ]] || return 1
    else
        max=128
        [[ "$addr" =~ ^${hex}(:${hex}){7}$ ]] || return 1
    fi
    if [[ "$1" == */* ]]; then
        [[ "${1#*/}" =~ ^${num}$ ]] || return 1
        (( 10#${1#*/} <= max )) || return 1
    fi
    return 0
}

# The usual ports of panel dashboards and databases (issue #262). Whoever reaches a fresh panel's
# sign-up page first becomes its admin, with root on the server, and bots scan these ports all day.
# The same list and function in server-audit.sh (net.sensitive_ports): tests/sensitive-ports.sh checks it.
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

# extra_ports_sensitive LIST: one line "ENTRY PORT NAME" for each port of SENSITIVE_PORTS that an entry
# of LIST (EXTRA_PORTS) opens. A range counts when it holds one (7990:8010/tcp). A /udp entry never
# does: every port of the list is TCP, and an entry without a protocol is TCP (ufw_wanted_rules).
# An entry that is not a port or a range is left to --validate.
extra_ports_sensitive() {
    local item lo hi p
    local -a list=()
    read -rd '' -a list <<< "${1//,/ }"
    for item in "${list[@]}"; do
        [[ "$item" =~ ^([0-9]{1,5})(:([0-9]{1,5}))?(/(tcp|udp))?$ ]] || continue
        [[ "${BASH_REMATCH[5]}" == udp ]] && continue
        lo=$((10#${BASH_REMATCH[1]}))
        hi=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
        for p in $SENSITIVE_PORTS; do
            (( p >= lo && p <= hi )) && printf '%s %s %s\n' "$item" "$p" "$(sensitive_port_name "$p")"
        done
    done
    return 0
}

# extra_port_warning ENTRY PORT NAME: the warning for one line of extra_ports_sensitive, with the safe way
# to reach the port. Only a warning: the firewall step still opens what EXTRA_PORTS asks for. An SSH_PORT or
# ADMIN_USER that is not valid (--validate gives its own error) shows as a placeholder, never raw.
extra_port_warning() {
    local port="<ssh-port>" user="<admin>"
    [[ "${SSH_PORT:-822}" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#${SSH_PORT:-822} <= 65535 )) && port="${SSH_PORT:-822}"
    [[ "${ADMIN_USER:-admin}" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}$ ]] && user="${ADMIN_USER:-admin}"
    printf 'EXTRA_PORTS has %s, which opens port %s (usually %s) to everyone, Docker containers included. Never open a panel dashboard or a database to everyone: remove it, and reach the port through Tailscale, an SSH tunnel (ssh -p %s -L %s:127.0.0.1:%s %s@<server>, then localhost:%s) or a domain on 443' \
        "$1" "$2" "$3" "$port" "$2" "$2" "$user" "$2"
}
# warn_sensitive_extra: warn once for each port of SENSITIVE_PORTS that EXTRA_PORTS opens, and list them in
# SENSITIVE_EXTRA ("8000 (Coolify's dashboard), 5432 (PostgreSQL)"). Returns 1 when there is none.
SENSITIVE_EXTRA=""
warn_sensitive_extra() {
    local item port pname
    SENSITIVE_EXTRA=""
    while read -r item port pname; do
        warn "$(extra_port_warning "$item" "$port" "$pname")"
        SENSITIVE_EXTRA+="${SENSITIVE_EXTRA:+, }$port ($pname)"
    done < <(extra_ports_sensitive "$EXTRA_PORTS")
    [[ -n "$SENSITIVE_EXTRA" ]]
}

# validate_config FILE: check a config file in two phases and print one line per finding, then a total.
# Phase 1 reads the text and runs nothing. Phase 2 loads the known settings in a subshell and checks them.
validate_config() {
    local v_file="$1" v_errors=0 v_warns=0 v_notes=0 v_dash=0 v_saved=0 n=0 i line key value best best_d best_d_new d name chunk
    local LC_ALL=C   # byte-wise matching, the same result in every locale
    local -A v_line=()
    local -a v_assign=() v_assign_line=() v_lines=()
    # what a value may be: "..." (escapes \" \\ \$ \`), '...', $'...' or a word with \x escapes,
    # then blanks and a # comment. Nothing that expands or runs: no unescaped $ or `, no | & ; < > ( ).
    # Blanks are space and tab only, as for bash (a form feed or vertical tab is part of a word for bash).
    local dq='"([^"\\$`]|\\.)*"' sq="'[^']*'" ansi="[\$]'([^'\\\\]|\\\\.)*'"
    local uq='[^[:blank:]"'"'"'\\$`|&;<>()]|\\.'
    local re_val="^((${dq}|${sq}|${ansi}|${uq})*)([[:blank:]]+(#.*)?)?$"

    # A NUL byte: mapfile ends the line there, but bash drops it and reads on, so the scan would check
    # another line than the one bash runs. One error on the line of the first one, then stop.
    if IFS= read -r -d '' chunk < "$v_file"; then
        chunk="${chunk//[!$'\n']/}"
        vsay ERROR "$(( ${#chunk} + 1 ))" "the file holds a NUL byte, so it is not a text file: remove it with: tr -d '\\000' < $v_file > $v_file.new"
        vtotal; return 1
    fi
    mapfile -t v_lines < "$v_file"
    [[ "${v_lines[0]:-}" == '# server-prep answers - '* ]] && v_saved=1   # the first line save_answers writes
    # A pasted private key, a BOM or Windows line endings: one error for the whole file, then stop
    for line in "${v_lines[@]}"; do
        n=$((n + 1))
        [[ "$line" == *"PRIVATE KEY"* && ! "$line" =~ ^[[:blank:]]*# ]] || continue
        if [[ "$line" =~ ^[[:blank:]]*([A-Za-z_][A-Za-z0-9_]{0,39})= ]]; then
            vsay ERROR "$n" "${BASH_REMATCH[1]} holds a private key: remove it and paste the public key (the .pub file: cat ~/.ssh/id_ed25519.pub). Make a new key if this file was shared"
        else
            vsay ERROR "$n" "line $n is part of a private key: remove the whole key and paste the public key (the .pub file: cat ~/.ssh/id_ed25519.pub). Make a new key if this file was shared"
        fi
        vtotal; return 1
    done
    if [[ "${v_lines[0]:-}" == $'\xef\xbb\xbf'* ]]; then
        vsay ERROR 1 "the file starts with a UTF-8 BOM (a Windows editor): remove it with: sed -i '1s/^\xEF\xBB\xBF//' $v_file"
        vtotal; return 1
    fi
    n=0
    for line in "${v_lines[@]}"; do
        n=$((n + 1))
        if [[ "$line" == *$'\r' ]]; then
            vsay ERROR "$n" "the file has Windows line endings (CRLF): convert it with: sed -i 's/\r\$//' $v_file"
            vtotal; return 1
        fi
    done
    # Any other control character but tab (a form feed, a vertical tab, a carriage return inside a line...):
    # invisible in most editors, and bash reads it as part of a word, so a # after it is no comment
    n=0
    for line in "${v_lines[@]}"; do
        n=$((n + 1))
        [[ "${line//$'\t'/ }" == *[[:cntrl:]]* ]] &&
            vsay ERROR "$n" "line $n holds a control character (cat -A $v_file shows it, as ^L or ^K for example): remove it"
    done
    if [[ $v_errors -gt 0 ]]; then
        vtotal; return 1
    fi

    # Phase 1: the scan. A line that cannot be read stops it; unknown keys are all listed.
    # Messages never print the line or the value, which can be a token or a key.
    n=0
    for line in "${v_lines[@]}"; do
        n=$((n + 1))
        [[ "$line" =~ ^[[:blank:]]*$ || "$line" =~ ^[[:blank:]]*# ]] && continue
        if ! [[ "$line" =~ ^[[:blank:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            vsay ERROR "$n" "line $n is not a setting: write KEY=\"value\" or start a comment with #"
            break
        fi
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        name="$key"
        [[ ${#key} -gt 40 ]] && name="line $n"   # a pasted token, never printed
        if ! [[ "$value" =~ $re_val ]]; then
            vsay ERROR "$n" "${name}: this value cannot be read safely: put it in double quotes, without \$, \` or ;"
            break
        fi
        value="${BASH_REMATCH[1]}"
        if [[ "$value" == *'$('* || "$value" == *'`'* || "$value" == *';'* ]]; then
            vsay ERROR "$n" "${name}: a value cannot hold \$(, \` or ;: remove them"
            break
        fi
        if [[ " $KNOWN_SETTINGS " == *" $key "* ]]; then
            [[ $key == COOLIFY_* ]] &&
                vsay NOTE "$n" "$key is the old name of PANEL_${key#COOLIFY_}: it still works, rename it"
            v_line[$key]=$n            # the last one wins, as in bash
            v_assign+=("$key=$value")
            v_assign_line+=("$n")
        elif [[ ${#key} -gt 40 ]]; then
            vsay ERROR "$n" "line $n is not a setting (a pasted token or key?): remove it"
        else
            best=""; best_d=99
            for d in $KNOWN_SETTINGS; do
                best_d_new="$(edit_distance "${key^^}" "$d")"
                [[ $best_d_new -lt $best_d ]] && { best_d=$best_d_new; best=$d; }
            done
            if [[ $best_d -le 3 && $(( best_d * 3 )) -le ${#key} ]]; then
                vsay ERROR "$n" "$key is not a known setting: did you mean $best?"
            else
                vsay ERROR "$n" "$key is not a known setting: see server-prep.conf.example for the names"
            fi
        fi
    done
    if [[ $v_errors -gt 0 ]]; then
        vtotal; return 1
    fi

    # Phase 2, in a subshell: load the known settings over the defaults (the grammar above leaves
    # nothing to expand but a tilde), map the old names like a real run, then check the values.
    # Escapes like $'\x24(' or \$\( give back what the scan refused: check every value once read,
    # since some go into files that root sources (telegram.env).
    (
        for i in "${!v_assign[@]}"; do
            eval "${v_assign[i]}"
            key="${v_assign[i]%%=*}"
            value="${!key}"
            if [[ "$value" == *'$('* || "$value" == *'`'* || "$value" == *';'* || "${value//$'\t'/ }" == *[[:cntrl:]]* ]]; then
                vsay ERROR "${v_assign_line[i]}" "$key: once its escapes are read, this value holds \$(, \`, ; or a control character: remove them"
            fi
        done
        if [[ $v_errors -gt 0 ]]; then
            vtotal; exit
        fi
        [[ -n "$PANEL_PUBKEY" ]] || PANEL_PUBKEY="${COOLIFY_PUBKEY:-}"
        [[ -n "$PANEL_ACCESS" ]] || PANEL_ACCESS="${COOLIFY_ACCESS:-}"
        [[ -n "$PANEL_IP" ]] || PANEL_IP="${COOLIFY_IP:-}"
        validate_values
        vtotal
    )
}

# validate_values: phase 2 of validate_config. A value goes into arithmetic only after it matched digits,
# lists are split with read (no globbing) and ${!k} only reads fixed setting names.
validate_values() {
    local k v l item bad has_public=0 has_tunnel=0 unchecked=0 secret=0 mode port pname
    local yesno="DOCKER_AUTO_UPDATE THIRD_PARTY_AUTO_UPDATE AUTO_REBOOT HEADLESS TELEGRAM_ENABLE EXPOSE_WEB"
    local -a access=() list=() bad_list=()

    for k in $KNOWN_SETTINGS; do [[ $k == INSTALL_* ]] && yesno+=" $k"; done   # every INSTALL_* is yes/no
    for k in $yesno; do
        v="${!k}"
        [[ $k == EXPOSE_WEB && -z "$v" ]] && continue   # empty: yes with public access, no otherwise
        [[ "${v,,}" == yes || "${v,,}" == no ]] || vsay ERROR "$(vline "$k")" "$k is $(vq "$v"): write yes or no"
    done
    [[ "$LAPTOP_MODE" == auto || "$LAPTOP_MODE" == yes || "$LAPTOP_MODE" == no ]] ||
        vsay ERROR "$(vline LAPTOP_MODE)" "LAPTOP_MODE is $(vq "$LAPTOP_MODE"): write auto, yes or no (lowercase)"

    # How the panel reaches this server, and who else can reach SSH
    read -rd '' -a access <<< "${PANEL_ACCESS//,/ }"
    for item in "${access[@]}"; do
        case "$item" in
            public) has_public=1 ;;
            tailscale|cloudflared) has_tunnel=1 ;;
            *) vsay ERROR "$(vline PANEL_ACCESS)" "PANEL_ACCESS has $(vq "$item"): use cloudflared, tailscale or public (a comma list, e.g. tailscale,public)" ;;
        esac
    done
    if [[ -n "$PANEL_IP" ]]; then
        if ! valid_ip "$PANEL_IP" || [[ "$PANEL_IP" == */0 ]]; then
            vsay ERROR "$(vline PANEL_IP)" "PANEL_IP is $(vq "$PANEL_IP"), which is not an IP address: set it to the public IP of your panel server (on that server: curl -4 ifconfig.me)"
        fi
    elif [[ $has_public -eq 1 ]]; then
        l="$(vline PANEL_IP)"; [[ $l == - ]] && l="$(vline PANEL_ACCESS)"
        vsay ERROR "$l" "PANEL_ACCESS has public but PANEL_IP is empty: Set PANEL_IP to the public IP of your panel server (on that server: curl -4 ifconfig.me)"
    fi
    if [[ -z "${ADMIN_IPS//[[:space:],]/}" && $has_tunnel -eq 0 ]]; then
        l="$(vline ADMIN_IPS)"; [[ $l == - ]] && l="$(vline PANEL_ACCESS)"
        if [[ $has_public -eq 1 ]]; then
            vsay WARN "$l" "ADMIN_IPS is empty and PANEL_ACCESS has no tailscale or cloudflared: only the panel server (PANEL_IP) will reach SSH, so you will be locked out of new SSH logins. Add your IP or network to ADMIN_IPS"
        elif [[ ${#access[@]} -eq 0 ]]; then
            vsay WARN "$l" "ADMIN_IPS and PANEL_ACCESS are empty: SSH will be open to everyone (rate-limited, keys only). Add your IPs to ADMIN_IPS to limit it"
        fi
    fi
    if [[ -n "$PANEL_PUBKEY" && ${#access[@]} -eq 0 ]]; then
        l="$(vline PANEL_ACCESS)"; [[ $l == - ]] && l="$(vline PANEL_PUBKEY)"
        vsay WARN "$l" "PANEL_PUBKEY is set but PANEL_ACCESS is empty: root login will be refused everywhere, the panel will not connect. Set PANEL_ACCESS to cloudflared, tailscale or public"
    fi

    # SSH keys (never printed)
    for k in ADMIN_PUBKEY PANEL_PUBKEY; do
        v="${!k}"
        [[ -n "$v" ]] || continue
        l="$(vline "$k")"
        if [[ "$v" == *"PRIVATE KEY"* ]]; then
            vsay ERROR "$l" "$k holds a private key: remove it and paste the public key (the .pub file: cat ~/.ssh/id_ed25519.pub). Make a new key if it was shared"
        elif [[ "$v" == *"AAAA..."* && $k == ADMIN_PUBKEY ]]; then
            vsay ERROR "$l" "ADMIN_PUBKEY is still the example placeholder: paste your public key (on your computer: cat ~/.ssh/id_ed25519.pub)"
        elif [[ "$v" == *"AAAA..."* ]]; then
            vsay ERROR "$l" "PANEL_PUBKEY is still the example placeholder: paste the public part of the panel's SSH key (Coolify: Keys & Tokens -> Private Keys -> the key -> Public Key)"
        elif ! command -v ssh-keygen >/dev/null 2>&1; then
            unchecked=1
        elif ! valid_pubkey "$v"; then
            vsay ERROR "$l" "$k is not a valid public key (expected one line like: ssh-ed25519 AAAA... comment)"
        fi
    done
    [[ $unchecked -eq 1 ]] && vsay WARN - "cannot check ADMIN_PUBKEY and PANEL_PUBKEY: ssh-keygen is missing (install openssh-client)"
    [[ -n "$ADMIN_PUBKEY" ]] ||
        vsay WARN "$(vline ADMIN_PUBKEY)" "ADMIN_PUBKEY is empty: password login over SSH gets turned off, so the admin user needs a key already on the server. Paste your public key here to be sure (cat ~/.ssh/id_ed25519.pub)"
    # The admin user goes into useradd and AllowUsers: a blank or an @ there locks the admin out of SSH
    if [[ -n "$ADMIN_USER" && ! "$ADMIN_USER" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}$ ]]; then
        vsay ERROR "$(vline ADMIN_USER)" "ADMIN_USER is $(vq "$ADMIN_USER"), which is not a user name: write up to 32 letters, digits, _, . or -, starting with a letter, e.g. admin"
    elif [[ "$ADMIN_USER" == root ]]; then
        vsay WARN "$(vline ADMIN_USER)" "ADMIN_USER is root, but SSH refuses root logins except from the panel's sources: pick a normal user, e.g. admin"
    fi

    # Ports, addresses and formats
    for k in SSH_PORT CROWDSEC_LAPI_PORT; do
        v="${!k}"
        [[ "$v" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$v <= 65535 )) && continue
        vsay ERROR "$(vline "$k")" "$k is $(vq "$v"): write a number from 1 to 65535"
    done
    [[ "$SSH_PORT" == 22 ]] &&
        vsay WARN "$(vline SSH_PORT)" "SSH_PORT is 22, the port bots scan all day (and the Endlessh tarpit needs it): pick another port, e.g. 822"
    [[ "$CROWDSEC_LAPI_PORT" == 8080 ]] &&
        vsay WARN "$(vline CROWDSEC_LAPI_PORT)" "CROWDSEC_LAPI_PORT is 8080, which Traefik dashboards use: use 8091"
    read -rd '' -a list <<< "${ADMIN_IPS//,/ }"
    for item in "${list[@]}"; do
        if ! valid_ip "$item"; then
            vsay ERROR "$(vline ADMIN_IPS)" "ADMIN_IPS has $(vq "$item"), which is not an IP address or network: write IPs or networks like 203.0.113.4 192.168.1.0/24"
        elif [[ "$item" == */0 ]]; then
            # ufw would write it as "allow PORT/tcp" for one IP version, and the ips step would never ban anyone
            vsay ERROR "$(vline ADMIN_IPS)" "ADMIN_IPS has $(vq "$item"), which is every address: SSH would be open to everyone and fail2ban and CrowdSec would ban no one. Leave ADMIN_IPS empty to open SSH to everyone (rate-limited), or write your IPs or networks like 203.0.113.4 192.168.1.0/24"
        fi
    done
    read -rd '' -a list <<< "${EXTRA_PORTS//,/ }"
    for item in "${list[@]}"; do
        [[ "$item" =~ ^([1-9][0-9]{0,4})(/(tcp|udp))?$ ]] && (( 10#${BASH_REMATCH[1]} <= 65535 )) && continue
        vsay ERROR "$(vline EXTRA_PORTS)" "EXTRA_PORTS has $(vq "$item"): write port, port/tcp or port/udp with a port from 1 to 65535, e.g. 51820/udp"
    done
    # a panel dashboard or a database open to everyone: a warning, the run still opens it (issue #262)
    while read -r item port pname; do
        vsay WARN "$(vline EXTRA_PORTS)" "$(extra_port_warning "$item" "$port" "$pname")"
    done < <(extra_ports_sensitive "$EXTRA_PORTS")
    [[ "$AUTO_REBOOT_TIME" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]] ||
        vsay ERROR "$(vline AUTO_REBOOT_TIME)" "AUTO_REBOOT_TIME is $(vq "$AUTO_REBOOT_TIME"): write HH:MM, e.g. 04:00"
    [[ "$PTRACE_SCOPE" =~ ^[0-3]$ ]] ||
        vsay ERROR "$(vline PTRACE_SCOPE)" "PTRACE_SCOPE is $(vq "$PTRACE_SCOPE"): write 0, 1, 2 or 3 (2 is the default)"
    [[ "$SESSION_TIMEOUT" =~ ^(0|[1-9][0-9]{0,5})$ ]] ||
        vsay ERROR "$(vline SESSION_TIMEOUT)" "SESSION_TIMEOUT is $(vq "$SESSION_TIMEOUT"): write a number of seconds, like 900, or 0 to keep idle shells open"
    [[ "$SWAP_SIZE" =~ ^(0|[1-9][0-9]*[KMGTkmgt](iB|B)?)?$ ]] ||
        vsay ERROR "$(vline SWAP_SIZE)" "SWAP_SIZE is $(vq "$SWAP_SIZE"): write a size like 2G or 512M, or 0 for no swap"
    if [[ -n "$TIMEZONE" ]]; then
        if ! [[ "$TIMEZONE" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] ||
           { [[ -d /usr/share/zoneinfo ]] && [[ ! -f "/usr/share/zoneinfo/$TIMEZONE" ]]; }; then
            vsay ERROR "$(vline TIMEZONE)" "TIMEZONE is $(vq "$TIMEZONE"), which is not a known timezone: write a name like Europe/Paris or UTC (list them with: timedatectl list-timezones)"
        fi
    fi
    # Both are written into telegram.env, which root sources at every SSH login: nothing but a chat id and user names
    if [[ -n "$TELEGRAM_CHAT_ID" && ! "$TELEGRAM_CHAT_ID" =~ ^(-?[0-9]+|@[A-Za-z0-9_]+)$ ]]; then
        if [[ "$TELEGRAM_CHAT_ID" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
            # the bot token, swapped with the chat id: never printed, and the file mode is checked below
            [[ -n "${v_line[TELEGRAM_CHAT_ID]:-}" ]] && secret=1
            vsay ERROR "$(vline TELEGRAM_CHAT_ID)" "TELEGRAM_CHAT_ID looks like the bot token: put the token in TELEGRAM_BOT_TOKEN (or leave it empty and type it at the hidden prompt) and the chat id here, a number like 123456789. Revoke the token in @BotFather if this file was shared"
        else
            vsay ERROR "$(vline TELEGRAM_CHAT_ID)" "TELEGRAM_CHAT_ID is $(vq "$TELEGRAM_CHAT_ID"): write the chat id, a number like 123456789 or -1001234567890 (or @channelname)"
        fi
    fi
    read -rd '' -a list <<< "$TELEGRAM_IGNORE_USERS"
    for item in "${list[@]}"; do
        [[ "$item" =~ ^[A-Za-z_][A-Za-z0-9_.-]*[$]?$ ]] ||
            vsay ERROR "$(vline TELEGRAM_IGNORE_USERS)" "TELEGRAM_IGNORE_USERS has $(vq "$item"), which is not a user name: write user names separated by spaces, e.g. root deploy"
    done
    read -rd '' -a list <<< "$DISABLE_SERVICES"
    for item in "${list[@]}"; do
        if [[ ${item,,} == none ]]; then
            [[ ${#list[@]} -eq 1 ]] ||
                vsay WARN "$(vline DISABLE_SERVICES)" "DISABLE_SERVICES has none next to service names: write none alone to disable no service, or list only the services to disable"
            continue
        fi
        [[ " $SERVICE_CANDIDATES " == *" $item "* ]] ||
            vsay WARN "$(vline DISABLE_SERVICES)" "DISABLE_SERVICES has $(vq "$item"), which is not one of: ${SERVICE_CANDIDATES}. The service of that name will be disabled: check the name"
    done
    # save_answers writes none or a list since #74: an empty value in saved answers comes from 1.1.1 or older,
    # which saved "keep every service" that way, and a --yes re-run reads it as every candidate
    if [[ ${v_saved:-0} -eq 1 && -z "${DISABLE_SERVICES//[[:space:]]/}" ]]; then
        vsay WARN "$(vline DISABLE_SERVICES)" "DISABLE_SERVICES is empty, which disables every candidate (${SERVICE_CANDIDATES}). Answers saved by 1.1.1 or older hold it empty when you kept every service: if you did, write DISABLE_SERVICES=none, or list only the services to disable"
    fi
    for k in ONLY SKIP; do
        [[ -n "${v_line[$k]:-}" ]] || continue
        read -rd '' -a list <<< "${!k}"
        bad="$(invalid_steps "${list[@]}")"
        read -rd '' -a bad_list <<< "$bad"
        for item in "${bad_list[@]}"; do
            vsay ERROR "$(vline "$k")" "$k has $(vq "$item"), which is not a step: write step names separated by spaces, from: ${ALL_STEPS}"
        done
    done

    # Secrets: never printed. The file should stay on the server, readable by its owner only.
    for k in CLOUDFLARED_TOKEN TELEGRAM_BOT_TOKEN CROWDSEC_ENROLL_KEY; do
        [[ -n "${v_line[$k]:-}" && -n "${!k}" ]] || continue
        secret=1
        vsay WARN "$(vline "$k")" "$k holds a secret: never commit or paste this file (or leave it empty and type it at the hidden prompt)"
    done
    if [[ $secret -eq 1 ]]; then
        mode="$(stat -c %a -- "$v_file" 2>/dev/null)"
        if [[ "$mode" =~ ^[0-7]+$ ]] && (( 8#$mode & 8#044 )); then
            vsay WARN - "other users can read this file and it holds a secret: chmod 600 $v_file"
        fi
    fi
    return 0
}

# ----------------------------------------------------------------------------
# --upgrade: replace the scripts with the latest release. Only the operator starts it (never a timer),
# it never runs the downloaded code (bash -n only parses it), and every file must match the release's
# SHA256SUMS, downloaded over HTTPS from the same release. Old files go to .server-prep-old/ first.
# Each file is renamed into place, so the running script keeps reading its old copy.
# ----------------------------------------------------------------------------
UPGRADE_FILES="server-prep.sh server-preconfig.sh server-audit.sh server-prep.conf.example telegraf.conf.example"

version_newer() {   # version_newer A B: true when A is a newer version than B
    # sort -V is GNU; --upgrade also needs GNU sha256sum and stops earlier on systems without them
    [[ $1 != "$2" && $(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1) == "$1" ]]
}

upgrade_scripts() {
    local repo=${PROJECT_URL#https://github.com/} dir=$SCRIPT_DIR json latest tmp f answer backup stamp new n=0
    local -a files=()
    # HTTPS only, redirects included, and no answer over 4 MiB
    local -a get=(curl -fsSL --proto '=https' --proto-redir '=https' --max-filesize 4194304)
    if [[ -z "$dir" || ! -f "$dir/server-prep.sh" ]]; then
        echo "Cannot find the folder of server-prep.sh: run the file itself (./server-prep.sh --upgrade)." >&2
        return 1
    fi
    if [[ -e "$dir/.git" ]]; then
        echo "This copy is a git checkout. Update it with: git -C $dir pull"
        return 0
    fi
    for f in curl sha256sum; do
        command -v "$f" >/dev/null || { echo "--upgrade needs $f" >&2; return 1; }
    done
    json=$("${get[@]}" -m 20 -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/${repo}/releases/latest") \
        || { echo "Could not reach GitHub to read the latest release. Try again later." >&2; return 1; }
    latest=$(sed -n 's/.*"tag_name":[[:space:]]*"\(v[0-9][0-9.]*\)".*/\1/p' <<<"$json" | head -1)
    if [[ ! $latest =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "Could not read the latest release's version from GitHub." >&2
        return 1
    fi
    if [[ ${latest#v} == "$PREP_VERSION" ]]; then
        echo "server-prep v${PREP_VERSION} is the latest release. Nothing to do."
        return 0
    fi
    if version_newer "$PREP_VERSION" "${latest#v}"; then
        echo "This copy (v${PREP_VERSION}) is newer than the latest release (${latest}). Nothing to do."
        return 0
    fi

    tmp=$(mktemp -d) || return 1
    # EXIT, not RETURN: it also runs on Ctrl-C, and the script exits right after upgrade_scripts
    # shellcheck disable=SC2064   # expand now: tmp is local
    trap "rm -rf $(printf '%q' "$tmp")" EXIT
    local base="https://github.com/${repo}/releases/download/${latest}"
    "${get[@]}" -m 60 -o "$tmp/SHA256SUMS" "$base/SHA256SUMS" \
        || { echo "Could not download SHA256SUMS of ${latest}." >&2; return 1; }
    # only the known file names, each listed once with a 64-hex checksum
    for f in $UPGRADE_FILES; do
        if grep -qE "^[0-9a-f]{64}  ${f//./\\.}\$" "$tmp/SHA256SUMS"; then
            files+=("$f")
        fi
    done
    if [[ ${#files[@]} -eq 0 || " ${files[*]} " != *" server-prep.sh "* ]]; then
        echo "The SHA256SUMS of ${latest} does not list server-prep.sh: refusing to upgrade." >&2
        return 1
    fi
    for f in "${files[@]}"; do
        "${get[@]}" -m 120 -o "$tmp/$f" "$base/$f" || { echo "Could not download $f of ${latest}." >&2; return 1; }
    done
    if ! (cd "$tmp" && grep -E "  ($(IFS='|'; echo "${files[*]//./\\.}"))\$" SHA256SUMS | sha256sum -c --strict --quiet); then
        echo "A downloaded file does not match the release's SHA256SUMS: refusing to upgrade. Nothing was changed." >&2
        return 1
    fi
    for f in "${files[@]}"; do
        if [[ $f == *.sh ]] && ! bash -n "$tmp/$f" 2>/dev/null; then
            echo "$f of ${latest} does not parse: refusing to upgrade. Nothing was changed." >&2
            return 1
        fi
    done

    echo "server-prep v${PREP_VERSION} -> ${latest}: ${#files[@]} files checked against the release's SHA256SUMS."
    echo "Release notes: ${PROJECT_URL}/releases/tag/${latest}"
    echo "Files: ${files[*]}"
    echo "Folder: $dir"
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[dry-run] nothing replaced."
        return 0
    fi
    if [[ $ASSUME_YES -ne 1 ]]; then
        read -rp "Replace them now? The old files are kept in $dir/.server-prep-old/. [y/N] " answer || answer=""
        [[ ${answer,,} == y || ${answer,,} == yes ]] || { echo "Nothing changed."; return 0; }
    fi
    stamp=$(date +%Y%m%d-%H%M%S)
    backup="$dir/.server-prep-old/v${PREP_VERSION}-${stamp}"
    mkdir -p "$backup" || { echo "Cannot create $backup" >&2; return 1; }
    for f in "${files[@]}"; do
        if [[ -e "$dir/$f" ]]; then
            cp -p "$dir/$f" "$backup/$f" || { echo "Cannot back up $f to $backup: nothing was changed." >&2; return 1; }
        fi
    done
    for f in "${files[@]}"; do
        if [[ -e "$dir/$f" ]]; then
            chmod --reference="$dir/$f" "$tmp/$f" 2>/dev/null
            chown --reference="$dir/$f" "$tmp/$f" 2>/dev/null
        else
            if [[ $f == *.sh ]]; then chmod 755 "$tmp/$f"; else chmod 644 "$tmp/$f"; fi
        fi
        # a new name in the same folder (mktemp: no file or link can be there first), then rename:
        # atomic, and the running script keeps its old copy
        new=$(mktemp "$dir/.$f.XXXXXX") && cp -p "$tmp/$f" "$new" && mv -f "$new" "$dir/$f" \
            || { [[ -n $new ]] && rm -f "$new"; echo "Could not replace $f. The old files are in $backup." >&2; return 1; }
        n=$((n + 1))
    done
    echo "Upgraded to ${latest}: ${n} files replaced. Old files: $backup"
    echo "Next: read the release notes, re-run the steps they name with"
    echo "  sudo $dir/server-prep.sh --config /etc/server-prep/server-prep.conf --only <step> --yes"
    echo "then check with: sudo $dir/server-audit.sh"
    return 0
}

if [[ $UPGRADE -eq 1 ]]; then
    upgrade_scripts
    exit $?
fi

if [[ $VALIDATE -eq 1 ]]; then
    [[ -n "$CONFIG_FILE" ]] || { echo "--validate needs --config FILE" >&2; exit 2; }
    [[ -f "$CONFIG_FILE" && -r "$CONFIG_FILE" ]] || { echo "Cannot read $CONFIG_FILE" >&2; exit 2; }
    validate_config "$CONFIG_FILE"
    exit $?
fi

if [[ -n "$CONFIG_FILE" ]]; then
    [[ -r "$CONFIG_FILE" ]] || { echo "Cannot read $CONFIG_FILE" >&2; exit 2; }
    # The first line save_answers writes. Only from a regular file: reading a line of a pipe
    # (--config <(...)) would take it away from the source below.
    if [[ -f "$CONFIG_FILE" ]]; then
        saved_head=""
        IFS= read -r saved_head < "$CONFIG_FILE" || :
        [[ $saved_head == '# server-prep answers - '* ]] && SAVED_ANSWERS=1
        unset saved_head
    fi
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
    # save_answers writes none or a list since #74: empty saved answers come from 1.1.1 or older
    [[ $SAVED_ANSWERS -eq 1 && -z "${DISABLE_SERVICES//[[:space:]]/}" ]] && OLD_EMPTY_SERVICES=1
fi
# The command line wins over the file (issue #276): --only replaces ONLY, and --skip adds to SKIP,
# so a step the operator skipped anywhere never runs. Every line of the file's values counts, as for
# --validate. The parser refuses an empty --only (a wrapper's empty variable), which would mean every step.
ONLY="$(split_steps "$ONLY")"
if [[ -n "$CLI_ONLY" ]]; then
    if [[ -n "$ONLY" && "$(tr ' ' '\n' <<< "$ONLY" | sort)" != "$(tr ' ' '\n' <<< "$CLI_ONLY" | sort)" ]]; then
        echo "WARN: --only \"$CLI_ONLY\" is used, not ONLY=\"$ONLY\" from $CONFIG_FILE" >&2
    fi
    ONLY="$CLI_ONLY"
fi
SKIP="$(split_steps "$SKIP $CLI_SKIP")"
# Configs written before 1.1 used COOLIFY_* names
PANEL_PUBKEY="${PANEL_PUBKEY:-${COOLIFY_PUBKEY:-}}"
PANEL_ACCESS="${PANEL_ACCESS:-${COOLIFY_ACCESS:-}}"
PANEL_IP="${PANEL_IP:-${COOLIFY_IP:-}}"
read -ra parsed_only <<< "$ONLY"
read -ra parsed_skip <<< "$SKIP"
check_step_names "${parsed_only[@]}" "${parsed_skip[@]}"
[[ -z "$PANEL" && -n "${COOLIFY_PUBKEY:-}${COOLIFY_ACCESS:-}" ]] && PANEL=coolify
set_panel_label() {   # display name used in questions, notes and the report
    case "${PANEL,,}" in
        coolify) PANEL_LABEL="Coolify" ;;
        dokploy) PANEL_LABEL="Dokploy" ;;
        openship) PANEL_LABEL="Openship" ;;
        ""|none) PANEL_LABEL="your panel" ;;
        *) PANEL_LABEL="$PANEL" ;;
    esac
}
set_panel_label
# /dev/tty can have readable permissions without a controlling terminal.
if [[ $INTERACTIVE -eq 1 ]] && ! { true < /dev/tty; } 2>/dev/null; then
    echo "No terminal: use --yes with --config" >&2
    exit 2
fi

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_R=$'\033[0;31m'; C_G=$'\033[0;32m'; C_Y=$'\033[1;33m'; C_B=$'\033[0;34m'
    C_C=$'\033[0;36m'; C_D=$'\033[0;90m'; C_BOLD=$'\033[1m'; C_0=$'\033[0m'
else
    C_R=""; C_G=""; C_Y=""; C_B=""; C_C=""; C_D=""; C_BOLD=""; C_0=""
fi

log()   { printf '%s\n' "$*" >> "$LOG_FILE" 2>/dev/null || true; }
info()  { printf '%s\n' "${C_C}  ->${C_0} $*"; log "INFO: $*"; }
ok()    { printf '%s\n' "${C_G}  ok${C_0} $*"; log "OK: $*"; }
warn()  { printf '%s\n' "${C_Y}  !!${C_0} $*"; log "WARN: $*"; }
err()   { printf '%s\n' "${C_R}  xx${C_0} $*" >&2; log "ERROR: $*"; }
title() { printf '\n%s\n' "${C_B}${C_BOLD}=== $* ===${C_0}"; log "=== $* ==="; }
die()   { err "$*"; exit 1; }

# run CMD... : execute (or print in dry-run), output goes to the log
run() {
    log "+ $*"
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '%s\n' "${C_D}  [dry-run] $*${C_0}"
        return 0
    fi
    "$@" >> "$LOG_FILE" 2>&1
}

# run_secret SECRET CMD... : like run, but SECRET (a token or key) shows as *** in the log and on screen
run_secret() {
    local secret="$1" shown
    shift
    shown="$*"
    [[ -n "$secret" ]] && shown="${shown//"$secret"/***}"
    log "+ $shown"
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '%s\n' "${C_D}  [dry-run] ${shown}${C_0}"
        return 0
    fi
    "$@" >> "$LOG_FILE" 2>&1
}

have() { command -v "$1" >/dev/null 2>&1; }
yes_() { [[ "${1,,}" =~ ^(y|yes|true|1)$ ]]; }

# This server's Tailscale IPv4, or nothing when tailscale is missing, logged out or stopped.
# Bounded: step_ssh calls it while the 10-minute rollback timer runs.
tailscale_ipv4() {
    local ip=""
    have tailscale && ip="$(timeout 5 tailscale ip -4 2>/dev/null | head -1)"
    [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && printf '%s\n' "$ip"
    return 0
}

# ----------------------------------------------------------------------------
# Interactive prompts (read from /dev/tty so "curl | bash" also works)
# ----------------------------------------------------------------------------
ask() {   # ask VAR "question" "default" [optional]: on an optional question, - or none empties the answer
    local __var="$1" q="$2" def="${!1:-${3:-}}" opt="${4:-}" ans=""
    if [[ $INTERACTIVE -eq 1 ]]; then
        # Enter keeps the default, so - (or none) is the only way to empty a saved answer. A question
        # that needs a value asks again. At the end of input ans stays empty and the default is kept.
        while true; do
            ans=""
            read -r -p "${C_BOLD}?${C_0} ${q} ${C_D}[${def}]${C_0}: " ans < /dev/tty || true
            [[ $ans == - || ${ans,,} == none ]] || break
            [[ $opt == optional ]] && { printf -v "$__var" ''; return 0; }
            warn "This answer cannot be empty: type a value, or press Enter to keep [${def}]"
        done
        printf -v "$__var" '%s' "${ans:-$def}"
    else
        printf -v "$__var" '%s' "$def"
    fi
}
ask_yn() {   # ask_yn VAR "question" yes|no
    local __var="$1" q="$2" def="${!1:-${3:-no}}" ans=""
    yes_ "$def" && def=yes || def=no
    if [[ $INTERACTIVE -eq 1 ]]; then
        while true; do
            read -r -p "${C_BOLD}?${C_0} ${q} ${C_D}[$([[ $def == yes ]] && echo Y/n || echo y/N)]${C_0}: " ans < /dev/tty || true
            ans="${ans:-$def}"
            case "${ans,,}" in y|yes) printf -v "$__var" yes; return ;; n|no) printf -v "$__var" no; return ;; esac
        done
    else
        printf -v "$__var" '%s' "$def"
    fi
}
ask_secret() {   # ask_secret VAR "question"
    local __var="$1" q="$2" ans=""
    if [[ $INTERACTIVE -eq 1 ]]; then
        local hint=""; [[ -n "${!1:-}" ]] && hint=" ${C_D}[keep current]${C_0}"
        read -r -s -p "${C_BOLD}?${C_0} ${q}${hint}: " ans < /dev/tty || true
        echo
        [[ -n "$ans" ]] && printf -v "$__var" '%s' "$ans"
    fi
    return 0
}
# confirm "question" yes|no: 0 for yes, 1 for no. The default is what Enter answers and what --yes answers,
# so --yes never turns a default-no safety question into yes (issue #65). Only --yes --force answers yes to
# every question.
confirm() {
    local a def="${2:-}"
    [[ $def == yes || $def == no ]] || die "confirm: no default (yes or no) for: $1"
    if [[ $ASSUME_YES -eq 1 ]]; then
        if [[ $FORCE -eq 1 ]]; then
            info "$1 yes (--force)"
            return 0
        fi
        info "$1 ${def} (--yes keeps the default)"
        [[ $def == yes ]]
        return
    fi
    ask_yn a "$1" "$def"; [[ $a == yes ]]
}

# ----------------------------------------------------------------------------
# Step bookkeeping & file helpers
# ----------------------------------------------------------------------------
STEP_IDS=(); STEP_NAMES=(); STEP_RESULTS=(); STEP_DETAILS=()
CHANGED_FILES=(); NEW_FILES=(); MANUAL_TODO=()
STEP_CHANGED=0
STEP_NOTES=""
CURRENT_STEP=""   # the name of the step run_step is running, for the re-run commands of warnings

note()    { STEP_NOTES+="${STEP_NOTES:+; }$*"; log "NOTE: $*"; }
changed() { STEP_CHANGED=1; }
todo()    { MANUAL_TODO+=("$*"); }

backup_file() {   # copy a file into the backup dir (once per run)
    local f="$1"
    [[ -e "$f" ]] || return 0
    [[ -e "$BACKUP_DIR$f" ]] && return 0
    [[ $DRY_RUN -eq 1 ]] && return 0
    mkdir -p "$BACKUP_DIR$(dirname "$f")"
    cp -a "$f" "$BACKUP_DIR$f"
}

# write_file PATH MODE  (content on stdin) - only writes when content differs
write_file() {
    local path="$1" mode="${2:-644}" tmp
    tmp="$(mktemp)"
    cat > "$tmp"
    if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then
        rm -f "$tmp"; return 0
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '%s\n' "${C_D}  [dry-run] would write ${path}${C_0}"
        rm -f "$tmp"; changed; return 0
    fi
    if [[ -e "$path" ]]; then backup_file "$path"; CHANGED_FILES+=("$path"); else NEW_FILES+=("$path"); fi
    mkdir -p "$(dirname "$path")"
    install -m "$mode" "$tmp" "$path"
    rm -f "$tmp"
    log "wrote $path"
    changed
}

# set_kv FILE KEY VALUE [SEP] - set "key<SEP>value", replacing commented/uncommented lines
set_kv() {
    local file="$1" key="$2" value="$3" sep="${4:- = }" content
    if [[ -f "$file" ]]; then content="$(cat "$file")"; else content=""; fi
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*(=|[[:space:]])" <<<"$content"; then
        content="$(sed -E "0,/^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*(=|[[:space:]]).*/s||${key}${sep}${value}|" <<<"$content")"
    else
        content+=$'\n'"${key}${sep}${value}"
    fi
    printf '%s\n' "$content" | write_file "$file" "$(stat -c %a "$file" 2>/dev/null || echo 644)"
}

# apt helpers
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
APT_OPTS=(-y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "ok installed"; }
pkg_install() {   # install missing packages only
    local missing=() p
    for p in "$@"; do pkg_installed "$p" || missing+=("$p"); done
    [[ ${#missing[@]} -eq 0 ]] && return 0
    info "installing: ${missing[*]}"
    apt_get install --no-install-recommends "${missing[@]}" || return 1
    changed
}
pkg_available() { apt-cache show "$1" >/dev/null 2>&1; }

# log_size: the size of the log in bytes. log_says FROM ERE: true when a line written to the log after its
# first FROM bytes matches ERE. run writes the output of each command to the log, so this reads back the
# messages of the commands run since log_size was taken.
log_size() { wc -c 2>/dev/null <"$LOG_FILE" || echo 0; }
log_says() { tail -c "+$(($1 + 1))" "$LOG_FILE" 2>/dev/null | grep -qE "$2"; }

# apt_get COMMAND [ARGS...]: `apt-get COMMAND "${APT_OPTS[@]}" ARGS...` (full-upgrade, install) through run,
# tried once more when apt could not download a package that its lists name: "Failed to fetch ... 404  Not
# Found", then "Unable to fetch some archives". A mirror out of sync, or a package replaced after the lists
# were read, gives that (security.ubuntu.com, issue #240): apt_update reads the lists again APT_GET_WAIT
# seconds later, and the second try asks for the files the mirror serves now. apt prints "Unable to fetch
# some archives" after any failed download (DNS failure, timeout), so those get the second try too. apt stops
# before it installs anything when a download fails, so a second try is safe. Never --fix-missing: it would
# leave that package (often a security update) out and still exit 0. apt runs in the C locale so its messages
# read the same in every language, as in apt_update. Returns the status of the last try. It adds no step note,
# only a warning when the second try fails the same way: the caller says what failed.
APT_GET_WAIT=30
APT_FETCH_FAILED='^(E|Error): (Unable to fetch some archives|Failed to fetch .*404 +Not Found)'
apt_get() {
    local cmd="$1" from rc
    shift
    from="$(log_size)"
    LC_ALL=C run apt-get "$cmd" "${APT_OPTS[@]}" "$@"; rc=$?
    [[ $rc -eq 0 ]] && return 0
    log_says "$from" "$APT_FETCH_FAILED" || return "$rc"
    warn "apt-get ${cmd}: a package could not be downloaded (mirror out of sync, or network problem?), reading the package lists again in ${APT_GET_WAIT} s and trying once more"
    sleep "$APT_GET_WAIT"
    apt_update || warn "apt-get update failed, trying again with the lists already on the server"
    from="$(log_size)"
    LC_ALL=C run apt-get "$cmd" "${APT_OPTS[@]}" "$@"; rc=$?
    if [[ $rc -eq 0 ]]; then
        info "apt-get ${cmd} passed on try 2"
        return 0
    fi
    log_says "$from" "$APT_FETCH_FAILED" \
        && warn "apt-get ${cmd}: a package still could not be downloaded after the lists were read again (mirror out of sync, or network problem?): re-run this step later: sudo ./server-prep.sh --config ${CONF_DIR}/server-prep.conf --only ${CURRENT_STEP:-<step>}"
    return "$rc"
}

# apt_update: `apt-get update` through run, tried again when apt says an index changed while it was downloaded:
# "Mirror sync in progress?" (its size does not match the Release file) or "Hash Sum mismatch". A mirror being
# synced, or a CDN whose caches disagree for a while, gives that error for some minutes, and a try a little later
# often gets an index that matches (repos.influxdata.com and security.ubuntu.com, issue #241). APT_UPDATE_WAITS
# holds the seconds to wait before each new try. Any other error fails at once. apt runs in the C locale, so its
# message reads the same on a server set to another language; the message is read back from the log, where run
# writes apt's output. Returns the status of the last try. It adds no step note, only a warning after the last
# try: the caller says what failed. The docker and cloudflared steps go on with the lists already on the server,
# so a note to re-run them would stay in the details of a step that passed.
APT_UPDATE_WAITS=(30 60)
apt_update() {
    local from rc try=1 wait
    for wait in "${APT_UPDATE_WAITS[@]}" last; do
        from="$(log_size)"
        LC_ALL=C run apt-get -o DPkg::Lock::Timeout=600 update -q; rc=$?
        if [[ $rc -eq 0 ]]; then
            [[ $try -gt 1 ]] && info "apt-get update passed on try ${try}"
            return 0
        fi
        log_says "$from" 'Mirror sync in progress|Hash Sum mismatch' || return "$rc"
        if [[ $wait == last ]]; then
            warn "apt-get update: an index still changed while it was downloaded after ${try} tries (mirror sync in progress?): if this step fails, re-run it later"
            return "$rc"
        fi
        warn "apt-get update: an index changed while it was downloaded (mirror sync in progress?), trying again in ${wait} s"
        sleep "$wait"
        try=$((try + 1))
    done
}

# key_fingerprint GNUPGHOME FILE: the fingerprint of the key in FILE (armored or binary), or nothing when FILE
# holds no key, more than one primary key (pub or sec), or any secret key material (sec, ssb): apt would load a
# bundled secret key as one more signing key, so such a file never passes the fingerprint check.
# --no-autostart: listing a secret key would otherwise start a gpg-agent for the throwaway GNUPGHOME.
key_fingerprint() {
    local out
    out="$(GNUPGHOME="$1" gpg --batch --no-autostart --show-keys --with-fingerprint --with-colons "$2" 2>/dev/null)" || return 0
    awk -F: '$1=="pub" || $1=="sec" {n++} $1=="sec" || $1=="ssb" {s=1} $1=="fpr" && f=="" {f=$10}
             END {if (n==1 && !s) print f}' <<<"$out"
}

# apt_repo_key NAME URL FPR KEYRING: put a third-party apt key in KEYRING only when it is one key with the
# fingerprint its vendor publishes, so a swapped key on their server cannot sign our packages. A key already
# in place is checked the same way on every run and kept when it passes. A KEYRING ending in .asc is written
# armored (apt reads .asc files as text), any other one binary. A dry run downloads and writes nothing, and a
# throwaway GNUPGHOME keeps /root/.gnupg out.
apt_repo_key() {
    local name="$1" url="$2" fpr="$3" keyring="$4" home rc=0 armor=()
    [[ "$keyring" == *.asc ]] && armor=(--armor)
    home="$(mktemp -d)" || { note "cannot create a temp folder for the ${name} key"; return 1; }
    if [[ -s "$keyring" && "$(key_fingerprint "$home" "$keyring")" == "$fpr" ]]; then
        rm -rf "$home"; return 0
    fi
    info "adding the ${name} repository key"
    if [[ $DRY_RUN -eq 1 ]]; then
        rm -rf "$home"; changed; return 0
    fi
    if ! curl -fsSL "$url" -o "$home/key" >> "$LOG_FILE" 2>&1; then
        note "cannot download the ${name} key"; rc=1
    elif [[ "$(key_fingerprint "$home" "$home/key")" != "$fpr" ]]; then
        note "${name} key fingerprint mismatch - not installing"; rc=1
    # Only the checked key reaches the keyring: gpg imports the download into the throwaway home and exports that
    # one fingerprint, so nothing else in the file (a packet or a key gpg skips) is passed on to apt. The export
    # is checked again before it is installed, and install copies it in one go, so /etc/apt/keyrings never holds
    # a half-written key. --no-autostart: no gpg-agent is left running for the throwaway home.
    elif ! GNUPGHOME="$home" gpg --batch --no-autostart --import "$home/key" >> "$LOG_FILE" 2>&1 \
         || ! GNUPGHOME="$home" gpg --batch --no-autostart "${armor[@]}" --export "$fpr" > "$home/keyring" 2>> "$LOG_FILE" \
         || [[ "$(key_fingerprint "$home" "$home/keyring")" != "$fpr" ]] \
         || ! install -m 0755 -d "${keyring%/*}"; then
        note "cannot write ${keyring}"; rc=1
    else
        local existed=0
        if [[ -e "$keyring" ]]; then existed=1; backup_file "$keyring"; fi
        if install -m 0644 "$home/keyring" "$keyring"; then
            if [[ $existed -eq 1 ]]; then CHANGED_FILES+=("$keyring"); else NEW_FILES+=("$keyring"); fi
            log "wrote ${keyring}"; changed
        else
            note "cannot write ${keyring}"; rc=1
        fi
    fi
    rm -rf "$home"
    return "$rc"
}

# pkg_from PKG TEXT: true when the installed version of PKG is offered by an apt source whose `apt-cache madison`
# line contains TEXT (the repository URL without its scheme, then its suite). The version string alone cannot
# tell: a distro build such as 1.4.6-10.1 has no "ubuntu", "deb" or "esm" in it.
pkg_from() {
    local v
    pkg_installed "$1" || return 1
    v="$(dpkg-query -W -f='${Version}' "$1" 2>/dev/null)"
    apt-cache madison "$1" 2>/dev/null | awk -F'|' -v v="$v" -v t="$2" '
        { gsub(/^[ \t]+|[ \t]+$/, "", $2) } $2 == v && index($3, t) { f = 1 } END { exit !f }'
}

# drop_other_sources TEXT KEEP: back up and remove the files in sources.list.d, other than the one named KEEP,
# whose entries all point at TEXT (a repository URL without its scheme), such as the docker.list that
# get.docker.com or an older install guide left behind. apt refuses one repository listed twice with two keys
# ("Conflicting values set for option Signed-By"), and then every apt command fails. A file that also lists
# other repositories, or such a line in sources.list, is left alone and stops the step. Call it only after
# apt_repo_key has passed: a failed key download or check must leave the operator's working source in place.
APT_SOURCES=/etc/apt/sources.list   # tests point these two elsewhere
APT_SOURCES_D=/etc/apt/sources.list.d
drop_other_sources() {
    local text="$1" keep="$2" f entries
    if grep -sE '^[[:space:]]*deb(-src)?[[:space:]]' "$APT_SOURCES" | grep -qF "$text"; then
        note "${APT_SOURCES} lists ${text}: remove that line, then re-run this step"; return 1
    fi
    for f in "$APT_SOURCES_D"/*.list "$APT_SOURCES_D"/*.sources; do
        [[ -f "$f" && "${f##*/}" != "$keep" ]] || continue
        # the entries: deb lines of a .list file, URIs fields of a deb822 .sources file
        entries="$(grep -iE '^[[:space:]]*(deb(-src)?[[:space:]]|URIs:)' "$f")"
        grep -qF "$text" <<<"$entries" || continue
        if grep -vqF "$text" <<<"$entries"; then
            note "${f} also lists other repositories: remove its ${text} entry, then re-run this step"; return 1
        fi
        backup_file "$f"
        run rm -f "$f" || { note "cannot remove ${f}"; return 1; }
        # listed with the changed files, so rollback.sh copies the backup back and the report lists it
        [[ $DRY_RUN -eq 1 ]] || CHANGED_FILES+=("$f")
        if [[ $DRY_RUN -eq 1 ]]; then note "would remove ${f}, another source for ${text}"
        else note "removed ${f}, another source for ${text} (backed up)"; fi
        changed
    done
    return 0
}

svc_disable() {
    local u
    for u in "$@"; do
        systemctl list-unit-files "$u" >/dev/null 2>&1 || continue
        systemctl cat "$u" >/dev/null 2>&1 || continue
        if systemctl is-enabled --quiet "$u" 2>/dev/null || systemctl is-active --quiet "$u" 2>/dev/null; then
            # Two calls: for a unit made from an init script (apport on Ubuntu 22.04), "disable --now"
            # only disables it and leaves it running until the next reboot.
            run systemctl disable "$u" && run systemctl stop "$u" && changed
        fi
    done
}

step_selected() {
    local s="$1"
    if [[ -n "$ONLY" ]]; then [[ " $ONLY " == *" $s "* ]] || return 1; fi
    [[ " $SKIP " == *" $s "* ]] && return 1
    return 0
}

# run_step NAME "Title" function
run_step() {
    local name="$1" label="$2" fn="$3" rc
    step_selected "$name" || return 0
    title "$label"
    STEP_CHANGED=0; STEP_NOTES=""; CURRENT_STEP="$name"
    "$fn"; rc=$?
    CURRENT_STEP=""
    local res
    case $rc in
        0)  [[ $STEP_CHANGED -eq 1 ]] && res="CHANGED" || res="OK (already)" ;;
        20) res="SKIPPED" ;;
        *)  res="FAILED" ;;
    esac
    [[ $DRY_RUN -eq 1 && "$res" == "CHANGED" ]] && res="WOULD CHANGE"
    STEP_IDS+=("$name"); STEP_NAMES+=("$label"); STEP_RESULTS+=("$res"); STEP_DETAILS+=("${STEP_NOTES:--}")
    case "$res" in
        FAILED) err "$label: FAILED - ${STEP_NOTES}" ;;
        SKIPPED) warn "$label: skipped${STEP_NOTES:+ - $STEP_NOTES}" ;;
        *) ok "$label: $res" ;;
    esac
}
SKIP_RC=20

# ----------------------------------------------------------------------------
# Pre-flight
# ----------------------------------------------------------------------------
preflight() {
    if [[ $EUID -ne 0 ]]; then
        if [[ $DRY_RUN -eq 1 ]]; then
            LOG_DIR="$(mktemp -d)"; LOG_FILE="$LOG_DIR/run.log"
            REPORT_DIR="$PWD"; REPORT_FILE="$REPORT_DIR/server-prep-report-${HOST_SHORT}-${TS}-dryrun.md"
            BACKUP_DIR="$LOG_DIR/backups"
            echo "${C_Y}Not root: dry-run with partial detection.${C_0}"
        else
            die "Run as root: sudo $0"
        fi
    fi
    mkdir -p "$LOG_DIR" "$REPORT_DIR" 2>/dev/null
    chmod 700 "$LOG_DIR"   # root only, also when an older version created it as 755
    # logs from 1.1.1 and older are 644 and can hold the tunnel token: make every file root only
    find "$LOG_DIR" -maxdepth 1 -type f -perm /077 -exec chmod 600 {} + 2>/dev/null
    [[ $DRY_RUN -eq 1 ]] || { mkdir -p "$BACKUP_DIR" "$STATE_DIR" "$CONF_DIR"; chmod 700 "$STATE_DIR" "$REPORT_DIR" "$CONF_DIR"; }
    (umask 077; : >> "$LOG_FILE")
    chmod 600 "$LOG_FILE"

    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="$ID"; OS_CODENAME="${VERSION_CODENAME:-}"; OS_PRETTY="$PRETTY_NAME"
    case "$OS_ID" in
        debian|ubuntu) ;;
        *) [[ "${ID_LIKE:-}" == *debian* ]] || die "Unsupported OS: $OS_PRETTY (Debian/Ubuntu only)"
           warn "$OS_PRETTY is Debian-based but untested" ;;
    esac

    IS_LAPTOP=0
    ls /sys/class/power_supply/BAT* >/dev/null 2>&1 && IS_LAPTOP=1
    [[ "$LAPTOP_MODE" == "yes" ]] && IS_LAPTOP=1
    [[ "$LAPTOP_MODE" == "no" ]] && IS_LAPTOP=0
    HAS_DESKTOP=0
    systemctl is-active --quiet display-manager 2>/dev/null && HAS_DESKTOP=1
    HAS_DOCKER=0; have docker && HAS_DOCKER=1
    HAS_TAILSCALE=0; have tailscale && ip link show tailscale0 >/dev/null 2>&1 && HAS_TAILSCALE=1
    HAS_CLOUDFLARED=0; have cloudflared && HAS_CLOUDFLARED=1
    SSH_SOCKET=0; systemctl is-enabled --quiet ssh.socket 2>/dev/null && SSH_SOCKET=1

    DEFAULT_IFACE="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
    LAN_CIDR="$(ip -4 route show dev "$DEFAULT_IFACE" scope link 2>/dev/null | awk '$1 ~ /\// {print $1; exit}')"
    LOCAL_IP="$(ip -4 -o addr show dev "$DEFAULT_IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
    CURRENT_SSH_PORTS="$(sshd -T 2>/dev/null | awk '$1=="port" && !seen[$2]++ {print $2}' | tr '\n' ' ')"
    CURRENT_SSH_PORTS="${CURRENT_SSH_PORTS:-22 }"

    if [[ -z "$ADMIN_USER" ]]; then
        ADMIN_USER="${SUDO_USER:-}"
        [[ -z "$ADMIN_USER" || "$ADMIN_USER" == "root" ]] && ADMIN_USER="$(awk -F: '$3>=1000 && $3<60000 {print $1; exit}' /etc/passwd)"
        ADMIN_USER="${ADMIN_USER:-admin}"
    fi
    [[ -z "$TIMEZONE" ]] && TIMEZONE="$(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)"

    if [[ -z "$AUDIT_SCRIPT" ]]; then
        for c in ${SCRIPT_DIR:+"$SCRIPT_DIR/server-audit.sh"} /usr/local/sbin/server-audit; do
            [[ -f "$c" ]] && { AUDIT_SCRIPT="$c"; break; }
        done
    fi
}

intro() {
    [[ $INTERACTIVE -eq 1 ]] || return 0
    cat <<EOF

${C_BOLD}What is this script? (the 5W)${C_0}

  ${C_BOLD}WHAT${C_0}   It secures this server and prepares it so a self-hosted PaaS panel
         (Coolify, Dokploy, Openship...) can deploy apps on it:
         SSH locked down (keys only, new port), firewall, brute-force protection
         (fail2ban/CrowdSec), automatic security updates, safer kernel settings, logging,
         and root access reserved to the panel. It ends with a report of everything done.

  ${C_BOLD}WHY${C_0}    A fresh server is scanned and attacked within minutes of going online.
         Default settings (password SSH on port 22, no firewall, Docker bypassing it)
         are the usual way servers get compromised.

  ${C_BOLD}WHO${C_0}    Run it as an administrator (sudo) of THIS server. Afterwards:
         - you log in with your own admin account and SSH key,
         - the panel logs in as root, with its key, only from its own access route,
         - nobody else can log in.

  ${C_BOLD}WHEN${C_0}   Right after installing a new server, before deploying apps.
         It can be re-run anytime (it only changes what is not already done),
         e.g. after an OS upgrade or to change a setting.

  ${C_BOLD}WHERE${C_0}  On this machine only (${HOST_SHORT}). Settings go in /etc, backups in
         ${STATE_DIR}/backups, the log in ${LOG_DIR}, the report in ${REPORT_DIR}.

  ${C_BOLD}HOW${C_0}    1) you answer a few questions (each one is explained, Enter = default),
         2) you review the plan and confirm - nothing changes before that,
         3) each step runs, then the audit runs again to show before/after.
         Safety: SSH changes roll back automatically after 10 minutes unless you
         confirm that a new login works. Use --dry-run to only preview.

EOF
    confirm "Continue?" yes || die "Aborted by user"
}

# ----------------------------------------------------------------------------
# Questions
# ----------------------------------------------------------------------------
# explain "line" "line"... : help text shown before a question
explain() {
    local l
    echo
    for l in "$@"; do printf '%s\n' "  ${C_D}${l}${C_0}"; done
}

removed_words() {   # removed_words LABEL OLD NEW: a "LABEL item" line for each item of the list OLD that NEW no longer has
    local w new seen=" "
    local -a o=() n=()
    read -ra o <<< "${2//,/ }"
    read -ra n <<< "${3//,/ }"
    new=" ${n[*]} "
    for w in "${o[@]}"; do
        [[ $new == *" $w "* || $seen == *" $w "* ]] && continue
        seen+="$w "
        printf '%s %s\n' "$1" "$w"
    done
}

service_help() {
    case "$1" in
        avahi-daemon) echo "Avahi: announces this machine on the local network (printers, .local names). Useless on a server, and it listens on UDP 5353." ;;
        cups) echo "CUPS: printing service. A server does not print." ;;
        cups-browsed) echo "cups-browsed: discovers network printers automatically; it has had remote vulnerabilities." ;;
        bluetooth) echo "Bluetooth: wireless devices (mouse, headset). Not needed to serve apps." ;;
        ModemManager) echo "ModemManager: 3G/4G modems. Not needed unless the machine uses a SIM card for internet." ;;
        apport) echo "Apport: Ubuntu crash reporter. It forces fs.suid_dumpable=2 (crash dumps of privileged programs), which server-prep sets back to 0." ;;
        *) echo "$1" ;;
    esac
}

questions() {
    [[ $INTERACTIVE -eq 1 ]] || return 0
    title "Server preparation - questions"
    echo "  Host: ${HOST_SHORT} | ${OS_PRETTY} | laptop: $([[ $IS_LAPTOP == 1 ]] && echo yes || echo no) | docker: $([[ $HAS_DOCKER == 1 ]] && echo yes || echo no) | tailscale: $([[ $HAS_TAILSCALE == 1 ]] && echo yes || echo no) | cloudflared: $([[ $HAS_CLOUDFLARED == 1 ]] && echo yes || echo no)"
    echo "  Press Enter to accept the [default]. Where a question shows (- = ...), type - to leave it empty."
    echo "  Nothing changes until you confirm the plan at the end."
    # what opened firewall rules before the answers below (the to-do at the end of section 3)
    local old_ips="$ADMIN_IPS" old_ports="$EXTRA_PORTS" old_access="$PANEL_ACCESS" old_panel_ip="$PANEL_IP" old_web="$EXPOSE_WEB"

    # ---------------------------------------------------------------- 1
    echo; echo "${C_BOLD}1. Admin account${C_0}"
    explain "This is the personal account YOU use to manage the server (not the panel's)." \
            "It gets sudo rights and logs in over SSH with a key. Root login from the internet" \
            "will be disabled, so this account is your way in. It is created if it does not exist."
    ask ADMIN_USER "Admin user" "$ADMIN_USER"
    local home; home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    local nkeys=0
    [[ -n "$home" && -s "$home/.ssh/authorized_keys" ]] && nkeys=$(grep -cE '^(ssh-|ecdsa-|sk-)' "$home/.ssh/authorized_keys")
    explain "Password login over SSH will be turned OFF. Without a key here, ${ADMIN_USER} can only log in" \
            "on the physical console / provider console. ${ADMIN_USER} currently has ${nkeys} SSH key(s)." \
            "Get your PUBLIC key on the computer you connect FROM:  cat ~/.ssh/id_ed25519.pub" \
            "(no key yet? create one there with:  ssh-keygen -t ed25519). Paste the whole line." \
            "Never paste the private key (the file without .pub)."
    while true; do
        ask ADMIN_PUBKEY "Admin SSH public key (- = none, keep current keys)" "${ADMIN_PUBKEY:-}" optional
        [[ -z "$ADMIN_PUBKEY" ]] || valid_pubkey "$ADMIN_PUBKEY" && break
        warn "That is not a valid public key (expected one line like: ssh-ed25519 AAAA... comment)"
        ADMIN_PUBKEY=""
    done

    # ---------------------------------------------------------------- 2
    echo; echo "${C_BOLD}2. Deployment panel${C_0}"
    explain "A self-hosted PaaS panel (Coolify, Dokploy, Openship...) running on another server deploys" \
            "apps here by connecting over SSH as root with its own key. The name is used in messages, and two" \
            "names also change settings: coolify creates /data/coolify; openship leaves Openship's deploy files" \
            "out of AIDE and has auditd watch its SSH key folders."
    ask PANEL "Panel (coolify, dokploy, openship, other name; - = none)" "${PANEL:-}" optional
    set_panel_label
    explain "${PANEL_LABEL^}'s SSH public key: open the SSH key the panel uses for servers and copy its" \
            "public part (Coolify: Keys & Tokens -> Private Keys -> the key -> Public Key)." \
            "It is installed in /root/.ssh/authorized_keys and only accepted from the sources chosen below." \
            "Leave empty if this server will not be managed by a panel."
    while true; do
        ask PANEL_PUBKEY "${PANEL_LABEL^} SSH public key (- = skip)" "${PANEL_PUBKEY:-}" optional
        [[ -z "$PANEL_PUBKEY" ]] || valid_pubkey "$PANEL_PUBKEY" && break
        warn "Invalid public key"; PANEL_PUBKEY=""
    done
    local def_access="public"
    [[ $HAS_CLOUDFLARED -eq 1 || $IS_LAPTOP -eq 1 ]] && def_access="cloudflared"
    [[ $HAS_TAILSCALE -eq 1 && $def_access == "cloudflared" ]] && def_access="cloudflared,tailscale"
    explain "How does the ${PANEL_LABEL} server reach this server over SSH? (you can combine them, comma-separated)" \
            "  cloudflared : through a Cloudflare Tunnel. No port is opened on the router/firewall," \
            "                works behind a home box/NAT. Best for a laptop or home server." \
            "  tailscale   : through your Tailscale network (the panel server must join the same tailnet)." \
            "  public      : straight to this server's public IP - typical for a VPS. Only the panel" \
            "                server's IP will be allowed to log in as root." \
            "Root login is refused from every other address, even with the right key."
    # From the saved answers, an access emptied with - stays empty when you press Enter
    [[ $SAVED_ANSWERS -eq 1 ]] && def_access="$PANEL_ACCESS"
    ask PANEL_ACCESS "Access methods (- = none)" "${PANEL_ACCESS:-$def_access}" optional
    if [[ "$PANEL_ACCESS" == *public* ]]; then
        explain "The public IPv4 of the server running ${PANEL_LABEL}. On that server run:  curl -4 ifconfig.me"
        ask PANEL_IP "${PANEL_LABEL^} server public IP" "$PANEL_IP"
    fi
    if [[ "$PANEL_ACCESS" == *cloudflared* ]] && ! systemctl is-active --quiet cloudflared 2>/dev/null; then
        explain "The tunnel connector runs on THIS server and links it to Cloudflare." \
                "Cloudflare dashboard -> Zero Trust -> Networks -> Tunnels -> Create a tunnel (Cloudflared)" \
                "-> copy the token from the install command (the long string after 'service install')." \
                "The token is not saved in the answers file. Leave empty to install the tunnel later."
        ask_secret CLOUDFLARED_TOKEN "Cloudflare tunnel token (input hidden)"
    fi

    # ---------------------------------------------------------------- 3
    echo; echo "${C_BOLD}3. SSH & firewall${C_0}"
    explain "SSH moves away from port 22, which bots scan all day long." \
            "A port below 1024 can only be opened by root (safer, and required to pass the audit)." \
            "You will then connect with:  ssh -p <port> ${ADMIN_USER}@<server>  - and use this port in ${PANEL_LABEL}." \
            "Current SSH port(s): ${CURRENT_SSH_PORTS}"
    ask SSH_PORT "New SSH port" "$SSH_PORT"
    local def_ips="${ADMIN_IPS:-$LAN_CIDR}"
    # From the saved answers, sources emptied with - stay empty when you press Enter
    [[ $SAVED_ANSWERS -eq 1 ]] && def_ips="$ADMIN_IPS"
    explain "Addresses allowed to reach the SSH port directly (space-separated IPs or networks)." \
            "Suggested: your local network ${LAN_CIDR:-?} and your office/home public IP if it is fixed." \
            "The tunnel, Tailscale and the panel IP chosen above are allowed automatically." \
            "None (-) + no tunnel/tailscale/panel IP = SSH open to everyone (rate-limited, keys only)." \
            "None (-) + only the panel IP = only the panel server reaches SSH: you are locked out." \
            "On a re-run, the SSH rules of addresses removed here are deleted (the plan lists them)."
    ask ADMIN_IPS "Allowed SSH sources (- = none)" "$def_ips" optional
    local def_web=no; [[ "$PANEL_ACCESS" == *public* ]] && def_web=yes
    explain "Ports 80/443 are where your deployed apps answer (the panel's reverse proxy, e.g. Traefik or Caddy)." \
            "  yes : visitors reach the apps directly on this server's IP (normal for a VPS)." \
            "  no  : apps are only reachable through the Cloudflare Tunnel (hostname -> http://localhost:80)." \
            "        Nothing is exposed on the internet - recommended behind a home box."
    ask_yn EXPOSE_WEB "Open 80/443 to the internet?" "${EXPOSE_WEB:-$def_web}"
    explain "Other ports to open to everyone, Docker containers included, e.g. a WireGuard VPN (51820/udp)." \
            "Never a panel dashboard or a database: reach those through Tailscale, an SSH tunnel or a domain." \
            "Format: port/proto separated by spaces. Most setups need none - keep it empty unless sure." \
            "On a re-run, the rules of ports removed here are deleted (the plan lists them)."
    ask EXTRA_PORTS "Extra ports (- = none)" "$EXTRA_PORTS" optional
    # A panel dashboard or a database (issue #262): warn and ask once more. Enter keeps the answer, and
    # the plan warns again.
    if warn_sensitive_extra; then
        explain "Change the list now (- = none), or press Enter to keep it."
        ask EXTRA_PORTS "Extra ports (- = none)" "$EXTRA_PORTS" optional
    fi
    # step_firewall deletes the rules server-prep added for an answer removed here, and the plan lists
    # them (#67). A run without that step leaves them open: name them (#74). cloudflared has no rule:
    # the tunnel arrives on loopback.
    local gone=""
    if ! step_selected firewall; then
        gone="$(
            yes_ "$old_web" && ! yes_ "$EXPOSE_WEB" && echo "ports 80/443"
            removed_words port "$old_ports" "$EXTRA_PORTS"
            removed_words "SSH source" "$old_ips" "$ADMIN_IPS"
            removed_words access "${old_access//cloudflared/}" "$PANEL_ACCESS"
            [[ "$PANEL_ACCESS" == *public* ]] && removed_words "panel IP" "$old_panel_ip" "$PANEL_IP"
        )"
    fi
    if [[ -n "$gone" ]]; then
        gone="$(paste -sd ';' <<< "$gone")"
        todo "The firewall step is not part of this run, so UFW still allows what an earlier run opened for the answers you removed (${gone//;/, }). The firewall step deletes those rules, and its plan lists them: sudo ./server-prep.sh --config $CONF_DIR/server-prep.conf --only firewall --dry-run, then the same without --dry-run"
    fi

    # ---------------------------------------------------------------- 4
    echo; echo "${C_BOLD}4. Protection${C_0}"
    explain "fail2ban reads the SSH logs and bans an IP for 1h (longer each time) after 5 failed logins." \
            "Free, local, no web interface (command: fail2ban-client status sshd)."
    ask_yn INSTALL_FAIL2BAN "Install fail2ban" "$INSTALL_FAIL2BAN"
    explain "CrowdSec does the same detection and also blocks IPs reported by its community" \
            "(known attackers are banned before they even try). Its 'bouncer' enforces the bans in the" \
            "firewall, including for Docker containers. Free; optional web dashboard at app.crowdsec.net." \
            "Both together are fine: fail2ban guards SSH, CrowdSec adds the shared blocklist."
    ask_yn INSTALL_CROWDSEC "Install CrowdSec" "$INSTALL_CROWDSEC"
    if yes_ "$INSTALL_CROWDSEC"; then
        explain "Optional: link this server to the free CrowdSec web console to see alerts and bans." \
                "app.crowdsec.net -> Security Engines -> Add -> copy the enroll key. Empty = skip (can do later" \
                "with: sudo cscli console enroll <key>). The key is not saved in the answers file."
        ask_secret CROWDSEC_ENROLL_KEY "CrowdSec enroll key (input hidden)"
    fi
    explain "Self-hosted panels run every app in Docker. If Docker is missing it is installed from Docker's" \
            "official repository. In all cases: container logs are capped (10 MB x 3 per container)" \
            "so they cannot fill the disk, and container ports are made to obey the firewall" \
            "(by default Docker silently bypasses UFW)."
    ask_yn INSTALL_DOCKER "Install / configure Docker" "$INSTALL_DOCKER"
    explain "Security updates are installed automatically every night. Including Docker means the" \
            "Docker engine is updated too; containers restart briefly when that happens."
    ask_yn DOCKER_AUTO_UPDATE "Include Docker in automatic updates" "$DOCKER_AUTO_UPDATE"
    explain "CrowdSec, cloudflared, Telegraf and Tailscale come from their own repositories, which automatic" \
            "security updates skip by default. Including them installs their security fixes with the daily" \
            "update run (each restarts its service for a moment; SSH over Tailscale pauses a few seconds)." \
            "'no' = you update them yourself."
    ask_yn THIRD_PARTY_AUTO_UPDATE "Include CrowdSec, cloudflared, Telegraf and Tailscale in automatic updates" "$THIRD_PARTY_AUTO_UPDATE"
    explain "Some updates (kernel) only apply after a reboot. 'yes' reboots automatically at ${AUTO_REBOOT_TIME}" \
            "when needed (apps go down ~1 min). 'no' = you reboot yourself; the audit/report tells you when."
    ask_yn AUTO_REBOOT "Automatic reboot when required" "$AUTO_REBOOT"

    # ---------------------------------------------------------------- 5
    echo; echo "${C_BOLD}5. Services${C_0}"
    explain "Every running service is something that can be attacked. These are desktop services" \
            "a server does not need. Disabling is reversible: sudo systemctl enable --now <name>"
    local s sel="" a def asked=0
    for s in $SERVICE_CANDIDATES; do
        systemctl cat "$s" >/dev/null 2>&1 || continue
        [[ $asked -eq 0 && $OLD_EMPTY_SERVICES -eq 1 ]] &&
            warn "The saved answers hold an empty DISABLE_SERVICES, which means every service, but 1.1.1 or older saved it so when you kept every service. Each question below defaults to yes: answer n to keep a service"
        asked=1
        def=yes   # empty = every candidate; none, or a list without it, = no
        [[ -n "$DISABLE_SERVICES" && " $DISABLE_SERVICES " != *" $s "* ]] && def=no
        echo "  ${C_D}- $(service_help "$s")${C_0}"
        a=$def; ask_yn a "  Disable ${s}" "$def"
        [[ $a == yes ]] && sel+="$s "
    done
    # The answer is what you chose, whatever else is installed: none when you kept every service, since
    # an empty value means every candidate to a --yes re-run (#74). With no candidate installed nothing
    # was asked, so the value stays as it was (empty: every candidate, the default of each question).
    if [[ $asked -eq 1 ]]; then
        DISABLE_SERVICES="${sel% }"
        DISABLE_SERVICES="${DISABLE_SERVICES:-none}"
    else
        explain "None of them is installed: nothing to ask. If one gets installed later, a re-run from the saved" \
                "answers disables it when DISABLE_SERVICES lists it (now: ${DISABLE_SERVICES:-every one}; none = keep them)."
    fi
    OLD_EMPTY_SERVICES=0   # answered here, or nothing to answer: the plan need not warn
    if [[ $IS_LAPTOP -eq 1 ]]; then
        explain "Laptop detected: closing the lid and idle sleep will be disabled so the apps stay online." \
                "Tip: keep it plugged in, and if the BIOS allows it, limit battery charge to ~80%."
        if [[ $HAS_DESKTOP -eq 1 ]]; then
            explain "The graphical desktop (GNOME) runs ~20 services and uses 1-2 GB of RAM." \
                    "'yes' = after the next reboot the machine starts in text mode only (you can still log in" \
                    "on the screen, and start the desktop with: sudo systemctl start gdm)." \
                    "Undo anytime: sudo systemctl set-default graphical.target"
            ask_yn HEADLESS "Boot without the graphical desktop" "$HEADLESS"
        fi
    fi

    # ---------------------------------------------------------------- 6
    echo; echo "${C_BOLD}6. Monitoring extras${C_0}"
    explain "auditd records who changed sensitive things: users, passwords, sudo rules, SSH config," \
            "firewall, cron jobs, Docker config. Lets you investigate after an incident (ausearch -k <key>)."
    ask_yn INSTALL_AUDITD "Install auditd" "$INSTALL_AUDITD"
    explain "rkhunter scans daily for rootkits/backdoors (hidden files, modified system commands)." \
            "Results in /var/log/rkhunter.log and in the Telegram daily report."
    ask_yn INSTALL_RKHUNTER "Install rkhunter" "$INSTALL_RKHUNTER"
    explain "AIDE takes a fingerprint of every system file now, then checks daily that none was" \
            "modified. Docker/app data is excluded. First fingerprint takes a few minutes (in background)."
    ask_yn INSTALL_AIDE "Install AIDE" "$INSTALL_AIDE"
    explain "Endlessh is a trap on port 22 (free once SSH has moved): bots that connect get stuck for" \
            "hours receiving an endless fake banner, wasting their time instead of attacking."
    ask_yn INSTALL_ENDLESSH "Install Endlessh" "$INSTALL_ENDLESSH"
    explain "Telegraf is the metrics agent of InfluxDB: it collects CPU, memory, disk, network, Docker" \
            "stats and sends them to an InfluxDB server (then shown in Grafana / InfluxDB UI)." \
            "It is only installed here, from InfluxData's official repository, and left stopped:" \
            "configure it later with telegraf.conf.example, then enable it. Guide:" \
            "${PROJECT_URL}/blob/main/docs/monitoring.md"
    ask_yn INSTALL_TELEGRAF "Install Telegraf" "$INSTALL_TELEGRAF"
    explain "Telegram alerts: a message on your phone at every SSH login, plus a daily report at 09:00" \
            "(disk, memory, updates, bans, rootkit/integrity results, containers)."
    ask_yn TELEGRAM_ENABLE "Enable Telegram alerts" "$TELEGRAM_ENABLE"
    if yes_ "$TELEGRAM_ENABLE"; then
        explain "1) In Telegram, talk to @BotFather -> /newbot -> copy the token (123456:ABC...)." \
                "2) Send any message to your new bot." \
                "3) Open https://api.telegram.org/bot<TOKEN>/getUpdates and copy \"chat\":{\"id\": <number>}." \
                "On a re-run, leave the token empty to keep the one already installed."
        ask_secret TELEGRAM_BOT_TOKEN "Telegram bot token (input hidden)"
        ask TELEGRAM_CHAT_ID "Telegram chat id" "$TELEGRAM_CHAT_ID"
        explain "${PANEL_LABEL^} logs in as root every few minutes; alerting on those would spam you." \
                "Users listed here never trigger a login alert (space-separated)."
        ask TELEGRAM_IGNORE_USERS "Users without login alerts (- = none)" "$TELEGRAM_IGNORE_USERS" optional
    fi
    explain "Timezone used for logs, scheduled reboots and reports (e.g. Europe/Paris, UTC)."
    ask TIMEZONE "Timezone" "$TIMEZONE"
}

summary_and_confirm() {
    [[ -z "$EXPOSE_WEB" && "$PANEL_ACCESS" == *public* ]] && EXPOSE_WEB=yes
    yes_ "$EXPOSE_WEB" && EXPOSE_WEB=yes || EXPOSE_WEB=no
    if [[ -n "$PANEL_PUBKEY" && -z "$PANEL_ACCESS" ]]; then
        warn "PANEL_ACCESS is empty: root login will be refused everywhere, ${PANEL_LABEL} will not connect"
    fi
    if [[ "$PANEL_ACCESS" == *public* && -z "$PANEL_IP" ]]; then
        die "PANEL_ACCESS contains 'public' but PANEL_IP is empty"
    fi
    # Empty = every candidate (a config without the setting, or questions that asked nothing because no
    # candidate is installed), none = disable nothing. save_answers writes the list, or none (#74).
    [[ -z "${DISABLE_SERVICES//[[:space:]]/}" ]] && DISABLE_SERVICES="$SERVICE_CANDIDATES"
    title "Plan"
    cat <<EOF
  Admin user ........ ${ADMIN_USER} $([[ -n "$ADMIN_PUBKEY" ]] && echo "(+1 key)")
  Panel ............. ${PANEL:-none} | root key: $([[ -n "$PANEL_PUBKEY" ]] && echo yes || echo no) | access: ${PANEL_ACCESS:-none} ${PANEL_IP:+| server IP ${PANEL_IP}}
  SSH ............... port ${SSH_PORT} (now: ${CURRENT_SSH_PORTS}) | keys only | root only from trusted sources
  SSH allowed from .. ${ADMIN_IPS:-"(none)"} $([[ "$PANEL_ACCESS" == *tailscale* ]] && echo "+ tailscale0") $([[ "$PANEL_ACCESS" == *cloudflared* ]] && echo "+ tunnel (localhost)")
  Web 80/443 ........ $([[ $EXPOSE_WEB == yes ]] && echo "open to the internet" || echo "closed (tunnel/localhost only)") ${EXTRA_PORTS:+| extra: $EXTRA_PORTS}
  IPS ............... fail2ban: ${INSTALL_FAIL2BAN} | CrowdSec: ${INSTALL_CROWDSEC} (LAPI 127.0.0.1:${CROWDSEC_LAPI_PORT})
  Docker ............ ${INSTALL_DOCKER} | auto-update: ${DOCKER_AUTO_UPDATE} | auto-reboot: ${AUTO_REBOOT}
  Tools auto-update . ${THIRD_PARTY_AUTO_UPDATE} (CrowdSec, cloudflared, Telegraf, Tailscale)
  Disable services .. ${DISABLE_SERVICES:-none}
  Laptop mode ....... $([[ $IS_LAPTOP == 1 ]] && echo "yes (lid/sleep off) | headless: ${HEADLESS}" || echo no)
  Extras ............ auditd: ${INSTALL_AUDITD} | rkhunter: ${INSTALL_RKHUNTER} | AIDE: ${INSTALL_AIDE} | endlessh: ${INSTALL_ENDLESSH} | telegraf: ${INSTALL_TELEGRAF} | telegram: ${TELEGRAM_ENABLE}
  Steps ............. ${ONLY:-all}${SKIP:+ (skip: $SKIP)}
  Mode .............. $([[ $DRY_RUN == 1 ]] && echo "DRY-RUN (nothing will change)" || echo "APPLY")$([[ $ASSUME_YES -eq 1 ]] && { [[ $FORCE -eq 1 ]] && echo " | --yes --force: yes to every question" || echo " | --yes: each question's default"; })
EOF
    # A panel dashboard or a database in EXTRA_PORTS (issue #262): a warning and a to-do, the run goes on
    if warn_sensitive_extra; then
        todo "EXTRA_PORTS opens ${SENSITIVE_EXTRA} to everyone, Docker containers included. Remove these ports from EXTRA_PORTS in $CONF_DIR/server-prep.conf and re-run the firewall step, which deletes their rules: sudo ./server-prep.sh --config $CONF_DIR/server-prep.conf --only firewall --dry-run, then the same without --dry-run. Reach them through Tailscale, an SSH tunnel or a domain on 443"
    fi
    # The rules the firewall step will delete, shown before the operator says yes (issue #67)
    if step_selected firewall && have ufw; then ufw_plan_cleanup; fi
    # --validate warns about this lockout, but the questions never run it: an answer of - at "Allowed SSH
    # sources" leads here. Make Proceed default to no: --yes keeps that default, so a --yes run stops there
    # before any change, and only --yes --force goes on (#65). Worked out first, because the warning about
    # old answers below says whether the run goes on; its own warning comes last, just above Proceed?.
    local go=yes stop="Aborted by user" how="Answer n and add your IP or network at 'Allowed SSH sources' (ADMIN_IPS)"
    if step_selected firewall && [[ -z "${ADMIN_IPS//[[:space:],]/}" && "$PANEL_ACCESS" == *public* &&
          "$PANEL_ACCESS" != *tailscale* && "$PANEL_ACCESS" != *cloudflared* ]]; then
        go=no
        [[ $ASSUME_YES -eq 1 ]] && stop="Stopped before any change: no allowed SSH source (ADMIN_IPS), see the warning above"
    fi
    if [[ $ASSUME_YES -eq 1 && $FORCE -eq 1 ]]; then
        how="With --yes --force the run goes on: until ADMIN_IPS holds your IP or network, only a console lets you log in"
    elif [[ $ASSUME_YES -eq 1 ]]; then
        how="With --yes the run stops here (Proceed? keeps its default, no): add your IP or network to ADMIN_IPS, or use --yes --force only with a console at hand (--validate warns about this before a run)"
    fi
    # Answers saved by 1.1.1 or older, read with --yes (the questions warn at a terminal): this run reads the
    # empty value as every candidate, so say it here and in the to-do. save_answers then lists them all when
    # the services step runs, and keeps the empty value otherwise, so the next run warns again.
    # Proceed? keeps its default, so the run does not wait here: say what it does, not to press Ctrl-C. It
    # goes on (default yes, or --force), or stops at Proceed? on the lockout above, before it disables anything.
    if [[ $OLD_EMPTY_SERVICES -eq 1 ]]; then
        local next
        if [[ $go == yes || $FORCE -eq 1 ]]; then
            next="With --yes the run goes on$(step_selected services && printf '%s' " and disables them"): if you kept them, the to-do at the end says what to do."
        else
            next="With --yes this run stops at Proceed? below, before any change (no allowed SSH source, see the warning below)."
        fi
        warn "The saved answers hold an empty DISABLE_SERVICES, which means every service listed above. Answers saved by 1.1.1 or older hold it empty when you kept every service. ${next} To keep them, set DISABLE_SERVICES=none in ${CONFIG_FILE} before a --yes run (--validate warns about this)"
        todo "The saved answers held an empty DISABLE_SERVICES, which means every candidate service: ${SERVICE_CANDIDATES}. Answers saved by 1.1.1 or older hold it empty when you kept every service: if you did, set DISABLE_SERVICES=none in $CONF_DIR/server-prep.conf$(step_selected services && printf '%s' ", and turn back on each service you use: sudo systemctl enable --now <name>")"
    fi
    [[ $go == no ]] &&
        warn "No allowed SSH source and no Tailscale or tunnel: the firewall will allow SSH only from ${PANEL_LABEL}'s server (${PANEL_IP}), so you will be locked out of new SSH logins. ${how}"
    confirm "Proceed?" "$go" || die "$stop"
}

save_answers() {
    [[ $DRY_RUN -eq 1 ]] && return 0
    local f="$CONF_DIR/server-prep.conf" services="$DISABLE_SERVICES"
    # Answers saved by 1.1.1 or older with an empty DISABLE_SERVICES, on a --yes run without the services
    # step: keep it empty, so the next run with that step still warns (this run read it as every candidate).
    [[ $OLD_EMPTY_SERVICES -eq 1 ]] && ! step_selected services && services=""
    {
        echo "# server-prep answers - ${TS} - reuse with: --config $f --yes"
        # AUDIT_SCRIPT (found at run time by preflight) and AUDIT_URL (a re-run would fetch and run the
        # remote audit again) are left out on purpose: NOT_SAVED in scripts/check-consistency.sh
        local v
        for v in ADMIN_USER ADMIN_PUBKEY PANEL PANEL_PUBKEY PANEL_ACCESS PANEL_IP SSH_PORT ADMIN_IPS EXPOSE_WEB EXTRA_PORTS \
                 TIMEZONE INSTALL_FAIL2BAN INSTALL_CROWDSEC CROWDSEC_LAPI_PORT INSTALL_DOCKER DOCKER_AUTO_UPDATE THIRD_PARTY_AUTO_UPDATE AUTO_REBOOT \
                 AUTO_REBOOT_TIME DISABLE_SERVICES HEADLESS LAPTOP_MODE INSTALL_AUDITD INSTALL_RKHUNTER INSTALL_AIDE INSTALL_ENDLESSH INSTALL_TELEGRAF \
                 TELEGRAM_ENABLE TELEGRAM_CHAT_ID TELEGRAM_IGNORE_USERS SWAP_SIZE PTRACE_SCOPE SESSION_TIMEOUT; do
            if [[ $v == DISABLE_SERVICES ]]; then printf '%s=%q\n' "$v" "$services"; else printf '%s=%q\n' "$v" "${!v}"; fi
        done
        echo "# secrets (CLOUDFLARED_TOKEN, TELEGRAM_BOT_TOKEN, CROWDSEC_ENROLL_KEY) are not saved here"
    } > "$f"
    chmod 600 "$f"
}

# ----------------------------------------------------------------------------
# Audit before / after
# ----------------------------------------------------------------------------
AUDIT_BEFORE=""; AUDIT_AFTER=""
run_audit() {   # run_audit before|after
    local which="$1" out="$STATE_DIR/audit-$TS-$1"
    [[ $DRY_RUN -eq 1 ]] && out="$LOG_DIR/audit-$1"
    if [[ -z "$AUDIT_SCRIPT" && -n "$AUDIT_URL" ]] && have curl; then
        AUDIT_SCRIPT="$STATE_DIR/server-audit.sh"
        [[ $DRY_RUN -eq 1 ]] && AUDIT_SCRIPT="$LOG_DIR/server-audit.sh"
        (umask 077; curl -fsSL "$AUDIT_URL" -o "$AUDIT_SCRIPT") || AUDIT_SCRIPT=""
    fi
    if [[ -z "$AUDIT_SCRIPT" ]]; then
        warn "server-audit.sh not found - skipping the ${which} audit"
        return 0
    fi
    info "running audit (${which})..."
    # umask 077: in a dry-run these files land in $LOG_DIR, which preflight made root only (600 files),
    # and the audit check mon.prep_secrets counts any file there that others can read
    (umask 077; bash "$AUDIT_SCRIPT" --quiet --no-color --no-network --no-txt --tsv "$out.tsv" --md "$out.md") >/dev/null 2>&1 || true
    [[ -s "$out.tsv" ]] || { warn "audit produced no output"; return 0; }
    if [[ "$which" == before ]]; then AUDIT_BEFORE="$out.tsv"; else AUDIT_AFTER="$out.tsv"; fi
    local p w f
    p=$(awk -F'\t' '$2=="PASS"' "$out.tsv" | wc -l); w=$(awk -F'\t' '$2=="WARN"' "$out.tsv" | wc -l); f=$(awk -F'\t' '$2=="FAIL"' "$out.tsv" | wc -l)
    ok "audit ${which}: ${p} PASS, ${w} WARN, ${f} FAIL"
}

# ============================================================================
# STEPS
# ============================================================================

step_update() {
    apt_update || { note "apt-get update failed"; return 1; }
    local n
    n=$(apt-get -s dist-upgrade 2>/dev/null | grep -c '^Inst ' || true)
    if [[ $n -gt 0 ]]; then
        info "upgrading ${n} package(s)"
        apt_get full-upgrade || { note "full-upgrade failed"; return 1; }
        note "${n} package(s) upgraded"; changed
    else
        note "already up to date"
    fi
    pkg_install sudo curl wget git jq openssl ca-certificates gnupg ufw unattended-upgrades apt-listchanges \
        libpam-pwquality cracklib-runtime chrony lsof vim || return 1
    if [[ "$(timedatectl show -p Timezone --value 2>/dev/null)" != "$TIMEZONE" ]]; then
        run timedatectl set-timezone "$TIMEZONE" && { changed; note "timezone ${TIMEZONE}"; }
    fi
    [[ -f /var/run/reboot-required ]] && todo "Reboot to finish updates: sudo reboot"
    return 0
}

# Tailscale's address ranges, IPv4 and IPv6: a tailnet device can connect over either (MagicDNS can
# give the IPv6 address first). With PANEL_ACCESS=tailscale, root may log in from both
# (compute_root_sources), and both are on the whitelists of fail2ban and CrowdSec (ips_whitelist).
# The audit's f2b_wanted (server-audit.sh) looks for the same two in fail2ban's whitelist.
TAILNET_RANGES=(100.64.0.0/10 fd7a:115c:a1e0::/48)
ROOT_SOURCES=()
compute_root_sources() {
    ROOT_SOURCES=()
    [[ "$PANEL_ACCESS" == *cloudflared* ]] && ROOT_SOURCES+=(127.0.0.1 ::1)
    [[ "$PANEL_ACCESS" == *tailscale* ]] && ROOT_SOURCES+=("${TAILNET_RANGES[@]}")
    [[ "$PANEL_ACCESS" == *public* && -n "$PANEL_IP" ]] && ROOT_SOURCES+=("$PANEL_IP")
    return 0
}

add_key() {   # add_key USER FILE KEY [OPTIONS]
    local user="$1" file="$2" key="$3" opts="${4:-}" blob line
    blob="$(awk '{print $2}' <<<"$key")"
    line="${opts:+$opts }$key"
    if [[ -f "$file" ]] && grep -qF "$blob" "$file"; then
        # key already present - replace the line if options changed
        if ! grep -qxF "$line" "$file"; then
            { grep -vF "$blob" "$file"; echo "$line"; } | write_file "$file" 600
            note "updated options of an existing key in $file"
        fi
    else
        { [[ -f "$file" ]] && cat "$file"; echo "$line"; } | write_file "$file" 600
        note "key added to $file"
    fi
    [[ $DRY_RUN -eq 1 ]] && return 0
    chown "$user": "$(dirname "$file")" "$file"
    chmod 700 "$(dirname "$file")"
}

step_users() {
    if ! id "$ADMIN_USER" >/dev/null 2>&1; then
        info "creating user ${ADMIN_USER}"
        # Ubuntu cloud images already have an "admin" group: useradd then refuses to create the
        # user's own group, so use the existing one.
        local gid=()
        getent group "$ADMIN_USER" >/dev/null 2>&1 && gid=(--gid "$ADMIN_USER")
        run useradd --create-home --shell /bin/bash "${gid[@]}" --groups sudo "$ADMIN_USER" \
            || { note "useradd ${ADMIN_USER} failed (see $LOG_FILE)"; return 1; }
        changed; note "user ${ADMIN_USER} created"
        if [[ $DRY_RUN -eq 0 ]]; then
            if [[ $INTERACTIVE -eq 1 ]]; then
                echo "  Set a sudo password for ${ADMIN_USER} (12+ chars):"
                until passwd "$ADMIN_USER" < /dev/tty; do :; done
            else
                local pw; pw="$(openssl rand -base64 18)"
                echo "${ADMIN_USER}:${pw}" | chpasswd
                printf '%s\n' "$pw" > "$CONF_DIR/${ADMIN_USER}.initial-password"; chmod 600 "$CONF_DIR/${ADMIN_USER}.initial-password"
                todo "Initial sudo password of ${ADMIN_USER} is in $CONF_DIR/${ADMIN_USER}.initial-password - change it (passwd) and delete the file"
            fi
        fi
    fi
    if ! id -nG "$ADMIN_USER" 2>/dev/null | grep -qw sudo; then
        run usermod -aG sudo "$ADMIN_USER" && { changed; note "${ADMIN_USER} added to sudo group"; }
    fi
    local home; home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    [[ -z "$home" ]] && home="/home/$ADMIN_USER"
    if [[ -n "$ADMIN_PUBKEY" ]]; then
        valid_pubkey "$ADMIN_PUBKEY" || { note "ADMIN_PUBKEY is invalid"; return 1; }
        add_key "$ADMIN_USER" "$home/.ssh/authorized_keys" "$ADMIN_PUBKEY"
    fi

    compute_root_sources
    if [[ -n "$PANEL_PUBKEY" ]]; then
        valid_pubkey "$PANEL_PUBKEY" || { note "PANEL_PUBKEY is invalid"; return 1; }
        local from=""
        if [[ ${#ROOT_SOURCES[@]} -gt 0 ]]; then
            from="from=\"$(IFS=,; echo "${ROOT_SOURCES[*]}")\""
        fi
        add_key root /root/.ssh/authorized_keys "$PANEL_PUBKEY" "$from"
        note "${PANEL_LABEL^} key installed for root${from:+ (restricted: ${ROOT_SOURCES[*]})}"
    fi
    if [[ ${PANEL,,} == coolify && ! -d /data/coolify ]]; then
        run mkdir -p /data/coolify && changed
    fi
    return 0
}

# docker_repo DISTRO: Docker's official apt repository on a checked key, pinned at 900
docker_repo() {
    pkg_install gnupg || return 1
    # key checked against the fingerprint Docker publishes (docs.docker.com/engine/install). docker.asc is the name
    # Docker's guide and get.docker.com use, so a source they left behind, or write again later, names the same key.
    apt_repo_key Docker "https://download.docker.com/linux/$1/gpg" 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 \
        /etc/apt/keyrings/docker.asc || return 1
    # another source for the same repository with another key would break every apt command. Removed only once the
    # key has passed: a failed download or check leaves the operator's working source in place.
    drop_other_sources "download.docker.com/linux/$1" docker.sources || return 1
    write_file /etc/apt/sources.list.d/docker.sources 644 <<EOF
Types: deb
URIs: https://download.docker.com/linux/$1
Suites: ${OS_CODENAME}
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    # Ubuntu/ESM may ship other Docker builds: prefer the official ones
    write_file /etc/apt/preferences.d/docker 644 <<'EOF'
Package: docker-ce* docker-buildx-plugin docker-compose-plugin containerd.io
Pin: origin download.docker.com
Pin-Priority: 900
EOF
}

# The built-in Docker log drivers that refuse max-size and max-file: their option check (moby's
# daemon/logger/<driver>) takes only its own options, and dockerd does not start when its default
# driver ("log-driver" in /etc/docker/daemon.json) gets an option it refuses (issue #239). json-file
# and local take them, none takes any option, and a plugin driver gets them as they are. The same
# list is in server-audit.sh (tests/audit-docker-logs.sh checks that they match).
DOCKER_NO_ROTATION_DRIVERS="journald syslog gelf fluentd awslogs splunk gcplogs logentries"
docker_driver_refuses_rotation() {   # docker_driver_refuses_rotation DRIVER: true for a driver in that list
    [[ " $DOCKER_NO_ROTATION_DRIVERS " == *" $1 "* ]]
}
# The command the operator runs to remove max-size and max-file from log-opts, then restart Docker. jq
# runs as root (daemon.json can be 600) and the file is written only when jq read it: a pipe from jq to
# "sudo tee" would empty daemon.json when jq fails or is missing, and still restart Docker. The same
# line is in server-audit.sh (tests/audit-docker-logs.sh checks that they match and runs it).
DOCKER_LOG_OPTS_FIX="daemon_json=\"\$(sudo jq 'del(.[\"log-opts\"][\"max-size\", \"max-file\"])' /etc/docker/daemon.json)\" && sudo cp /etc/docker/daemon.json /etc/docker/daemon.json.bak && printf '%s\n' \"\$daemon_json\" | sudo tee /etc/docker/daemon.json > /dev/null && sudo systemctl restart docker"

step_docker() {
    if ! yes_ "$INSTALL_DOCKER"; then return $SKIP_RC; fi
    pkg_install jq curl ca-certificates || return 1
    local distro="$OS_ID"; [[ "$distro" == ubuntu || "$distro" == debian ]] || distro=debian
    if ! have docker; then
        info "installing Docker CE from download.docker.com"
        docker_repo "$distro" || return 1
        apt_update || warn "apt-get update failed, installing from the lists already on the server"
        run apt-get install "${APT_OPTS[@]}" docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
            || { note "Docker install failed (is ${OS_CODENAME} supported by download.docker.com?)"; return 1; }
        run systemctl enable --now docker
        HAS_DOCKER=1; changed; note "Docker CE installed"
    else
        note "Docker already installed"
        # Docker CE from download.docker.com for this release (an earlier run, get.docker.com, Docker's guide): its
        # key is checked and the repository pinned, as on a new install. Another Docker (docker.io, another suite)
        # is left as it is.
        if pkg_from docker-ce "download.docker.com/linux/${distro} ${OS_CODENAME}/stable "; then
            docker_repo "$distro" || return 1
        fi
        if ! docker compose version >/dev/null 2>&1; then pkg_install docker-compose-plugin || true; fi
    fi

    # Log rotation (merge into existing daemon.json)
    if ! have jq; then
        # a dry run only printed the jq install above
        if [[ $DRY_RUN -eq 1 ]]; then info "[dry-run] check /etc/docker/daemon.json and merge log rotation (10m x 3) if missing"; return 0; fi
        note "jq is missing - /etc/docker/daemon.json left untouched"; return 1
    fi
    local cur='{}' new driver
    [[ -s /etc/docker/daemon.json ]] && cur="$(cat /etc/docker/daemon.json)"
    if ! jq -e . >/dev/null 2>&1 <<<"$cur"; then
        note "/etc/docker/daemon.json is not valid JSON - left untouched"; return 1
    fi
    if ! driver="$(jq -r '.["log-driver"] // "json-file"' 2>/dev/null <<<"$cur")"; then
        note "/etc/docker/daemon.json is not a JSON object - left untouched"; return 1
    fi
    # only json-file and local take max-size and max-file: dockerd does not start when another
    # built-in driver gets them (issue #239)
    case $driver in
        json-file | local | '') ;;
        *)
            if docker_driver_refuses_rotation "$driver" &&
                jq -e '.["log-opts"] | type == "object" and (has("max-size") or has("max-file"))' >/dev/null 2>&1 <<<"$cur"; then
                warn "/etc/docker/daemon.json sets max-size or max-file for the ${driver} log driver, which refuses them: Docker will not start with this file"
                note "log driver ${driver} with max-size or max-file in /etc/docker/daemon.json: Docker will not start (file left as it is)"
                todo "Docker: remove max-size and max-file from log-opts in /etc/docker/daemon.json (the ${driver} log driver refuses them, so Docker will not start). This restarts Docker and its running containers: ${DOCKER_LOG_OPTS_FIX}"
                # Docker will not start with this file: the run says FAILED, as the audit does
                return 1
            elif [[ $driver == none ]]; then
                note "log driver none: containers keep no logs, nothing to rotate"
            elif [[ $driver == journald ]]; then
                note "log driver journald: rotation is left to it (the journal's SystemMaxUse, set by the logging step)"
            else
                note "log driver ${driver}: rotation is left to it"
            fi
            return 0 ;;
    esac
    # a failed merge (log-opts not an object) gives no output: never write that empty file
    if ! new="$(jq '. + {"log-driver": (.["log-driver"] // "json-file"),
                   "log-opts": ((.["log-opts"] // {}) + {"max-size": (.["log-opts"]["max-size"] // "10m"),
                                                         "max-file": (.["log-opts"]["max-file"] // "3")})}' 2>/dev/null <<<"$cur")"; then
        note "/etc/docker/daemon.json: log-opts is not a JSON object - left untouched"; return 1
    fi
    if [[ "$(jq -S . <<<"$cur")" != "$(jq -S . <<<"$new")" ]]; then
        printf '%s\n' "$new" | write_file /etc/docker/daemon.json 644
        note "container log rotation set (10m x 3)"
        if [[ $DRY_RUN -eq 0 ]]; then
            local running; running=$(docker ps -q 2>/dev/null | wc -l)
            # --yes keeps the default (no): only --yes --force restarts running containers
            if [[ $running -eq 0 ]] || confirm "Restart Docker now to apply log rotation? (${running} container(s) will restart)" no; then
                if ! run systemctl restart docker; then
                    # Docker is down: the run must say FAILED, not CHANGED
                    note "docker restart failed: check /etc/docker/daemon.json (journalctl -u docker)"
                    todo "Docker did not start again after the log rotation change: read sudo journalctl -u docker -n 50, fix /etc/docker/daemon.json (this run's backups and rollback.sh are in ${BACKUP_DIR}), then sudo systemctl restart docker"
                    return 1
                fi
                note "docker restarted"
            else
                todo "Restart Docker when convenient to apply log rotation: sudo systemctl restart docker"
            fi
        fi
    fi
    return 0
}

# ufw-docker (https://github.com/chaifeng/ufw-docker, GPL-3.0) is downloaded at runtime, never bundled.
# Pinned release + checksum: update both together after reading the upstream diff.
UFW_DOCKER_VERSION="251123"
UFW_DOCKER_SHA256="c3e5f0bf6061a3a2e7d7ac06abc80665707d2f4c91e90d76f22e4168863fb472"

crowdsec_in_docker_user() {   # false when the CrowdSec bouncer should filter DOCKER-USER but its rule is missing
    local bc=/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml
    systemctl is-active -q crowdsec-firewall-bouncer 2>/dev/null || return 0
    grep -Eqs '^mode:[[:space:]]*iptables' "$bc" || return 0
    grep -Eqs '^[[:space:]]*-[[:space:]]*DOCKER-USER' "$bc" || return 0
    # CROWDSEC_CHAIN in recent bouncers, a match on the crowdsec-blacklists set in older ones
    iptables -S DOCKER-USER 2>/dev/null | grep -qi crowdsec
}

# strip_rule_comments: reads `iptables -S` output on stdin and removes the quoted strings (rule
# comments). Keep the sed the same as in docker_user_filtered (server-audit.sh), so the step and the
# audit read the chain the same way.
strip_rule_comments() {
    sed -E 's/"([^"\\]|\\.)*"//g'
}

# ufw_docker_missing: prints the families (IPv4, IPv6) whose live DOCKER-USER chain does not jump to
# ufw-docker's rules, nothing when they all do. ufw-docker's IPv6 block (after6.rules) uses other
# names: ufw6-user-forward. IPv6 counts only when ip6tables has a DOCKER-USER chain: Docker creates
# it when it manages ip6tables (the default since Docker 27), and forwards ports published on a
# network with IPv6 through it. UFW loads after6.rules only with IPV6=yes in /etc/default/ufw.
# The jump is matched as the audit's docker_user_filtered does: quoted rule comments are left out
# first, so a comment that holds "-j ufw-user-forward" does not count, nor does a -custom chain.
ufw_docker_missing() {
    local miss="" rules
    rules=$(iptables -S DOCKER-USER 2>/dev/null | strip_rule_comments)
    grep -qE -- '^-A DOCKER-USER( .*)? -j ufw-user-forward( |$)' <<<"$rules" || miss="IPv4"
    if have ip6tables && rules=$(ip6tables -S DOCKER-USER 2>/dev/null); then
        rules=$(strip_rule_comments <<<"$rules")
        grep -qE -- '^-A DOCKER-USER( .*)? -j ufw6-user-forward( |$)' <<<"$rules" || miss+="${miss:+ and }IPv6"
    fi
    printf '%s' "$miss"
}

ufw_reload() {   # reload UFW from its files, including after.rules and the ufw-docker rules
    run ufw reload || return 1
    # The reload empties DOCKER-USER and refills it from after.rules, which drops the CrowdSec
    # bouncer's rule. The bouncer adds it only when it starts.
    crowdsec_in_docker_user || run systemctl restart crowdsec-firewall-bouncer
    return 0
}

ufw_docker_rules() {   # make published container ports obey UFW (DOCKER-USER chain), Docker networking intact
    local bin=/usr/local/bin/ufw-docker tmp
    if [[ ! -x $bin ]] || ! sha256sum "$bin" 2>/dev/null | grep -q "^$UFW_DOCKER_SHA256 "; then
        if [[ $DRY_RUN -eq 1 ]]; then
            info "[dry-run] download ufw-docker $UFW_DOCKER_VERSION to $bin (sha256 checked)"
        else
            have curl || pkg_install curl || return 1
            tmp=$(mktemp)
            if ! curl -fsSL --max-time 30 -o "$tmp" "https://raw.githubusercontent.com/chaifeng/ufw-docker/${UFW_DOCKER_VERSION}/ufw-docker"; then
                rm -f "$tmp"; warn "cannot download ufw-docker: Docker can still bypass UFW"; return 1
            fi
            if ! sha256sum "$tmp" | grep -q "^$UFW_DOCKER_SHA256 "; then
                rm -f "$tmp"; err "ufw-docker checksum mismatch: not installed"; return 1
            fi
            write_file "$bin" 755 < "$tmp"; rm -f "$tmp"
            # write_file leaves an identical file as it is, so restore a lost exec bit here
            [[ -x $bin ]] || { run chmod 755 "$bin" && changed; }
            note "ufw-docker $UFW_DOCKER_VERSION installed (checksum verified)"
        fi
    fi
    if [[ $DRY_RUN -eq 1 ]]; then info "[dry-run] ufw-docker install && ufw reload"; return 0; fi
    # Don't use 'ufw-docker check': it exits 0 even when the rules are missing. 'install' only
    # rewrites the files when they differ, so compare them before and after, and check the live chain.
    local before after
    before=$(cat /etc/ufw/after.rules /etc/ufw/after6.rules 2>/dev/null | sha256sum)
    backup_file /etc/ufw/after.rules; backup_file /etc/ufw/after6.rules
    if ! "$bin" install >>"$LOG_FILE" 2>&1; then warn "ufw-docker install failed (see $LOG_FILE)"; return 1; fi
    after=$(cat /etc/ufw/after.rules /etc/ufw/after6.rules 2>/dev/null | sha256sum)
    local missing v6no=0
    missing=$(ufw_docker_missing)
    if [[ $before == "$after" && -z $missing ]]; then
        return 0                                        # rules written and loaded
    fi
    # Changing IPV6 needs 'ufw disable' and 'ufw enable', so it is left to the operator. With IPV6=no,
    # a reload never loads after6.rules: skip it when the files did not change and only IPv6 is
    # missing, so each re-run does not reload UFW (and restart the CrowdSec bouncer) for nothing.
    grep -qsE '^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*"?no' /etc/default/ufw && v6no=1
    if [[ $before != "$after" || $missing != IPv6 || $v6no -eq 0 ]]; then
        # Not 'systemctl restart ufw': when 'ufw enable' turned UFW on (Debian installs it off), the
        # unit was never started, so a restart only starts it and ufw-init skips a running firewall.
        ufw_reload
        missing=$(ufw_docker_missing)
    fi
    if [[ -z $missing ]]; then
        changed
        note "DOCKER-USER rules installed by ufw-docker: published container ports now obey UFW"
        return 0
    fi
    warn "ufw-docker rules written but not loaded for $missing"
    if [[ $missing == *IPv4* ]]; then
        todo "Docker ports still bypass UFW: run 'sudo ufw reload', then 'sudo iptables -S DOCKER-USER' must show ufw-user-forward"
    fi
    if [[ $missing == *IPv6* ]]; then
        if [[ $v6no -eq 1 ]]; then
            todo "Docker ports still bypass UFW over IPv6: UFW has IPV6=no, so it never loads ufw-docker's IPv6 rules. Set IPV6=yes in /etc/default/ufw, run 'sudo ufw disable && sudo ufw --force enable', then run this step again: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --yes (it checks the IPv6 rules and puts back the CrowdSec bouncer's DOCKER-USER rule, which the disable removes)"
        else
            todo "Docker ports still bypass UFW over IPv6: run 'sudo ufw reload', then 'sudo ip6tables -S DOCKER-USER' must show ufw6-user-forward"
        fi
    fi
    return 1
}

# 'ufw allow/limit/route/default' exit 0 even when the rule or policy already exists, so compare the rule files instead.
ufw_state() { cat /etc/ufw/user.rules /etc/ufw/user6.rules /etc/default/ufw 2>/dev/null | sha256sum; }

# ufw_status [verbose|numbered]: 'ufw status' in English, for every check that reads it and the report. ufw translates
# "Status: active" and "Default:" (Python gettext reads LANGUAGE before LC_ALL, so both are set here).
# Only this command: apt and the other tools keep the operator's language.
ufw_status() { LC_ALL=C LANGUAGE='' ufw status "$@"; }

# Every UFW rule server-prep adds has a comment that starts with this tag (issue #67), so a firewall
# re-run can delete the rules it added for earlier answers and never touch the operator's own rules.
# Versions before the tag wrote the same comments without it: see ufw_fw_owned.
UFW_TAG="server-prep: "

# ufw_added: "ufw show added", the rules of /etc/ufw/user.rules and user6.rules as the commands that
# add them ("ufw allow 80/tcp comment 'server-prep: http'"), once for both IP versions, even while UFW
# is off. In English like ufw_status, though only its first line is translated.
ufw_added() { LC_ALL=C LANGUAGE='' ufw show added; }

# Where ufw keeps its rules and settings, for the readers of the rule files alone (ufw_ipv6_on,
# ufw_tuples): globals, so the tests can point them at sample files. ufw_state, the backups of
# step_firewall and write_rollback name /etc/ufw themselves.
UFW_DIR=/etc/ufw                   # user.rules (IPv4 rules), user6.rules (IPv6 rules), ufw.conf
UFW_DEFAULTS=/etc/default/ufw      # IPV6=yes|no
UFW_PROC_IPV6=/proc/sys/net/ipv6   # missing when the kernel runs without IPv6

# ufw_ipv6_on: ufw applies IPv6 rules (user6.rules), decided as ufw does (use_ipv6 in its backend.py):
# IPV6=yes in /etc/default/ufw or in ufw.conf, read in that order (the last line wins, any case, quotes
# allowed), and a kernel with IPv6. With IPV6=no, ufw reads and loads user.rules only. Reads files only.
ufw_ipv6_on() {
    local f line v="" re='^[[:alnum:]_]+="?[[:alnum:]_]+"?'
    [[ -e $UFW_PROC_IPV6 ]] || return 1
    for f in "$UFW_DEFAULTS" "$UFW_DIR/ufw.conf"; do
        [[ -r $f ]] || continue
        while IFS= read -r line || [[ -n $line ]]; do
            [[ $line =~ $re && ${line%%=*} == [Ii][Pp][Vv]6 ]] || continue
            line="${line%"${line##*[![:space:]]}"}"   # ufw strips the line, then splits it on "="
            v="${line#*=}"; v="${v%%=*}"; v="${v,,}"
            while [[ $v == [\"\']* ]]; do v="${v:1}"; done
            while [[ $v == *[\"\'] ]]; do v="${v%?}"; done
        done < "$f"
    done
    [[ $v == yes ]]
}

# ufw_tuples: the rules ufw applies, read from the "### tuple ###" line ufw writes above each rule in
# UFW_DIR/user.rules (IPv4) and user6.rules (IPv6, only when ufw applies IPv6 rules: ufw_ipv6_on), as ufw
# reads them (_read_rules in its backend_iptables.py), in file order: ufw checks a packet against the
# rules of its IP version in that order. "ufw show added" cannot tell this: it prints a rule for one IP
# version ("limit from ::/0 to any port 822 proto tcp", or from 0.0.0.0/0) like a rule for both ("limit
# 822/tcp"), and only once. One line per rule, 15 fields separated by tabs; every field but the comment
# is never empty ("-" when there is none):
#    1 IP version: 4 (user.rules) or 6 (user6.rules)
#    2 action: allow, deny, reject or limit
#    3 route: "route" for a route rule (ufw route ..., forwarded traffic), "-" otherwise
#    4 log option: log, log-all or -
#    5 protocol: tcp, udp... or any
#    6 destination port(s): 822, 6000:6007, 80,443... or any
#    7 destination address: an address or network as ufw writes it, 0.0.0.0/0 (IPv4) or ::/0 (IPv6) for any
#    8 source port(s): as 6
#    9 source address: as 7
#   10 direction: in or out
#   11 interface in ("in on IFACE"), or -
#   12 interface out ("out on IFACE"), or -
#   13 destination app profile ("to any app NAME"), or -
#   14 source app profile, or -
#   15 comment: its text, as "ufw show added" prints it (ufw stores it in hex), tabs and line breaks as
#      spaces; empty when the rule has none
# A tuple ufw skips (not 6 to 9 fields, an interface field it cannot read, an unknown log option) is
# left out. Returns 1 and prints nothing when a file ufw reads cannot be read: the
# defaults, user.rules, or user6.rules when ufw applies IPv6 rules. Only root can read the rule files,
# so a dry run without root gets 1 (its "ufw show added" fails too). Reads files only.
ufw_tuples() {
    local v=4 f line h c i act route log dir fin fout dapp sapp
    local -a t=() files=("$UFW_DIR/user.rules")
    [[ -r $UFW_DEFAULTS && -r ${files[0]} ]] || return 1
    if ufw_ipv6_on; then
        [[ -r $UFW_DIR/user6.rules ]] || return 1
        files+=("$UFW_DIR/user6.rules")
    fi
    for f in "${files[@]}"; do
        while IFS= read -r line || [[ -n $line ]]; do
            [[ $line == '### tuple ###'* ]] || continue
            c=""
            # comment= is always last: ufw cuts it off before it reads the tuple
            if [[ $line == *' comment='* ]]; then
                h="${line#* comment=}"; line="${line%% comment=*}"
                h="${h#"${h%%[![:space:]]*}"}"; h="${h%"${h##*[![:space:]]}"}"
                if [[ $h =~ ^[0-9A-Fa-f]*$ ]]; then
                    for ((i = 0; i + 1 < ${#h}; i += 2)); do c+="\\x${h:i:2}"; done
                    printf -v c '%b' "$c"
                else
                    c="$h"
                fi
                c="${c//[$'\t\n\r']/ }"
            fi
            read -ra t <<<"${line#'### tuple ###'}"
            (( ${#t[@]} >= 6 && ${#t[@]} <= 9 )) || continue
            dir=in; fin=-; fout=-; dapp=-; sapp=-
            # 7 or 9 fields end with the direction and interfaces: in, out, in_eth0, out_eth0, in_eth0!out_eth1.
            # 6 or 8 fields are the old format, without them: in.
            if (( ${#t[@]} == 7 || ${#t[@]} == 9 )); then
                h="${t[-1]}"; dir="${h%%_*}"
                if [[ $h == *_* ]]; then
                    if [[ $h == *'!'* && $h =~ in_[[:alnum:]_] && $h =~ out_[[:alnum:]_] ]]; then
                        fin="${h%%!*}"; fin="${fin#*_}"; fout="${h#*!}"; fout="${fout#*_}"
                    elif [[ $h == in_* ]]; then
                        fin="${h#*_}"
                    elif [[ $h == out_* ]]; then
                        fout="${h#*_}"
                    else
                        continue
                    fi
                fi
            fi
            [[ $dir == in || $dir == out ]] || continue
            if (( ${#t[@]} >= 8 )); then   # app profiles, spaces written as %20
                dapp="${t[6]//%20/ }"; sapp="${t[7]//%20/ }"
            fi
            # "route:allow_log": route rule, action, log option
            act="${t[0],,}"; route=-
            [[ $act == *:* ]] && { route=route; act="${act#*:}"; act="${act%%:*}"; }
            log=-
            if [[ $act == *_* ]]; then
                log="${act#*_}"; log="${log%%_*}"; act="${act%%_*}"
                [[ $log == log || $log == log-all ]] || continue
            fi
            [[ $act == allow || $act == reject || $act == limit ]] || act=deny
            printf '%s\t' "$v" "$act" "$route" "$log" "${t[@]:1:5}" "$dir" "$fin" "$fout" "$dapp" "$sapp"
            printf '%s\n' "$c"
        done < "$f"
        v=6
    done
}

# ufw_rule_split LINE: one line of "ufw show added" into UFW_R_SPEC (the rule without "ufw" and its
# comment) and UFW_R_COMMENT (empty when the rule has none). False for the other lines (the header,
# "(None)"). Globals, not output, so the callers need no subshell.
ufw_rule_split() {
    local with="^ufw (.+) comment '(.*)'$" without="^ufw (.+)$"
    if [[ $1 =~ $with ]]; then
        UFW_R_SPEC="${BASH_REMATCH[1]}"; UFW_R_COMMENT="${BASH_REMATCH[2]}"
    elif [[ $1 =~ $without ]]; then
        UFW_R_SPEC="${BASH_REMATCH[1]}"; UFW_R_COMMENT=""
    else
        return 1
    fi
}

# ufw_rule_key SPEC: the rule without its action (allow, limit...) and log option. ufw keeps one rule
# per key: adding a rule whose key is there replaces that rule, its action and comment included. ufw
# writes the log option after the direction and the interfaces: "allow log 80/tcp", "allow out log
# 80/tcp", "allow in on tailscale0 log to any port 822 proto tcp" (get_command in ufw's parser.py).
ufw_rule_key() {
    local IFS=' ' i=1
    local -a w=() key=()
    read -ra w <<<"$1"
    [[ ${w[0]:-} == route ]] && { key=(route); w=("${w[@]:1}"); }
    while [[ ${w[i]:-} == in || ${w[i]:-} == out ]]; do
        if [[ ${w[i + 1]:-} == on ]]; then
            key+=("${w[@]:i:3}"); i=$((i + 3))   # in on IFACE, out on IFACE
        else
            key+=("${w[i]}"); i=$((i + 1))        # out
        fi
    done
    [[ ${w[i]:-} == log || ${w[i]:-} == log-all ]] && i=$((i + 1))
    key+=("${w[@]:i}")
    printf '%s\n' "${key[*]}"
}

# ufw_fw_comment TEXT: TEXT is a comment the firewall step writes after the tag. "coolify" was the
# name of "panel" before PANEL_IP (COOLIFY_IP). Since the first version, the step wrote only these.
ufw_fw_comment() {
    case $1 in
        ssh|"ssh admin"|"ssh panel"|"ssh tailscale"|"ssh coolify") ;;
        server-prep-temp|"server-prep-temp admin"|"server-prep-temp panel"|"server-prep-temp tailscale"|"server-prep-temp coolify") ;;
        http|https|http3|"docker http"|"docker https"|"docker http3"|extra|"docker extra") ;;
        *) return 1 ;;
    esac
}

# ufw_fw_shape SPEC COMMENT: SPEC (as ufw show added writes it) is the rule the firewall step adds with
# COMMENT: SSH on one port, rate-limited from anywhere, from one address or network, or in on the
# tailnet; 80 and 443; an extra port or range; and the route (Docker) copies of those.
ufw_fw_shape() {
    local spec="$1" port='[1-9][0-9]{0,4}' src='[0-9a-f.:]+(/[0-9]{1,3})?' re
    local ports="${port}(:${port})?/(tcp|udp)"
    case $2 in
        ssh|server-prep-temp) re="^limit ${port}/tcp$" ;;
        "ssh tailscale"|"server-prep-temp tailscale") re="^allow in on tailscale0 to any port ${port} proto tcp$" ;;
        "ssh "*|"server-prep-temp "*) re="^allow from ${src} to any port ${port} proto tcp$" ;;
        http) re="^allow 80/tcp$" ;;
        https) re="^allow 443/tcp$" ;;
        http3) re="^allow 443/udp$" ;;
        "docker http") re="^route allow 80/tcp$" ;;
        "docker https") re="^route allow 443/tcp$" ;;
        "docker http3") re="^route allow 443/udp$" ;;
        extra) re="^allow ${ports}$" ;;
        "docker extra") re="^route allow ${ports}$" ;;
        *) return 1 ;;
    esac
    [[ $spec =~ $re ]]
}

# ufw_fw_owned SPEC COMMENT: the firewall step manages this rule, so a re-run may delete it. With the
# tag: one of its comments after the tag. Without (a version before the tag): one of its comments, on
# the shape it adds for that comment. Never any other rule: the operator's, a panel's, the Endlessh
# rule (the endlessh step's), or one whose words are not plain (ufw quotes an app profile name).
ufw_fw_owned() {
    local plain='^[[:alnum:] ./:_-]+$'
    [[ $1 =~ $plain ]] || return 1
    if [[ $2 == "$UFW_TAG"* ]]; then
        ufw_fw_comment "${2#"$UFW_TAG"}"
    else
        ufw_fw_comment "$2" && ufw_fw_shape "$1" "$2"
    fi
}

# ufw_addr ADDR: ADDR as ufw writes it in its rules (normalize_address in ufw): no /32 or /128, a
# netmask as a prefix length, the network address of an IPv4 network, an IPv6 address in its short
# form (inet_ntop, as ufw does; Python is there, since ufw is a Python program). False when ADDR is none
# of these: the firewall step then cannot compare its rules with ufw's and deletes nothing.
ufw_addr() {
    local a="${1%%/*}" m="" o ip=0 nm=0 quad='^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$'
    [[ $1 == */* ]] && m="${1#*/}"
    if [[ $a =~ $quad ]]; then
        for o in "${BASH_REMATCH[@]:1}"; do
            (( 10#$o <= 255 )) || return 1
            ip=$(( ip * 256 + 10#$o ))
        done
        # a netmask in four numbers: its prefix length when its bits are contiguous
        if [[ $m =~ $quad ]]; then
            for o in "${BASH_REMATCH[@]:1}"; do
                (( 10#$o <= 255 )) || return 1
                nm=$(( nm * 256 + 10#$o ))
            done
            m=0
            while (( m < 32 && (nm >> (31 - m) & 1) )); do m=$(( m + 1 )); done
            (( nm == (0xFFFFFFFF << (32 - m) & 0xFFFFFFFF) )) || return 1
        fi
        [[ $m == 32 ]] && m=""
        if [[ -n $m ]]; then
            # ufw writes 0.0.0.0/0 as "any"
            [[ $m =~ ^[1-9][0-9]?$ ]] && (( 10#$m <= 32 )) || return 1
            ip=$(( ip & (0xFFFFFFFF << (32 - 10#$m)) & 0xFFFFFFFF ))
            a="$(( ip >> 24 & 255 )).$(( ip >> 16 & 255 )).$(( ip >> 8 & 255 )).$(( ip & 255 ))"
        fi
    elif [[ $a == *:* && $a =~ ^[0-9A-Fa-f:.]+$ ]]; then
        [[ $m == 128 ]] && m=""
        [[ -z $m ]] || { [[ $m =~ ^[1-9][0-9]{0,2}$ ]] && (( 10#$m <= 128 )); } || return 1
        a="$(python3 -I -c 'import socket, sys
print(socket.inet_ntop(socket.AF_INET6, socket.inet_pton(socket.AF_INET6, sys.argv[1])))' "$a" 2>/dev/null)" || return 1
        [[ -n $a ]] || return 1
    else
        return 1
    fi
    printf '%s%s\n' "$a" "${m:+/$m}"
}

# ufw_addr_problem ADDR: why ufw_addr refused ADDR, for the firewall step's messages. A /0 network is
# every address: ufw writes its rule as "allow PORT/tcp" for one IP version only, and the ips step
# would never ban anyone (ADMIN_IPS goes to the fail2ban and CrowdSec allow lists).
ufw_addr_problem() {
    if [[ $1 =~ /(0+|0\.0\.0\.0)$ ]]; then
        printf '%s is every address (leave ADMIN_IPS empty to open SSH to everyone, rate-limited)\n' "$1"
    else
        printf '%s is not an IP address or network\n' "$1"
    fi
}

UFW_WANT=()        # the rules the current answers ask for: "SPEC<tab>COMMENT", SPEC as ufw show added writes it
UFW_WANT_KEYS=()   # their keys (ufw_rule_key), in the same order
UFW_WANT_EXACT=1   # 0 when an address could not be written as ufw does (ufw_addr): then nothing is deleted
UFW_WANT_BAD=""    # those addresses and why (ufw_addr_problem), "; " between them
declare -gA UFW_WANT_SWAP=()   # ufw_want: the wanted rules (SPEC) that took the place of a temporary SSH rule
UFW_RULES_RESTORE=0   # 1 once step_firewall found UFW on: rollback.sh copies its rule files back

# ufw_temp_comment COMMENT: COMMENT is one of the temporary SSH rules', tagged or not (server-prep-temp)
ufw_temp_comment() { [[ ${1#"$UFW_TAG"} == server-prep-temp* ]]; }

# ufw_want ufw WORDS... comment TEXT: the runner of the firewall step for ufw_allow_ssh. It only records
# the rule in UFW_WANT. A rule whose key is already there is left out: ufw would keep only the last one,
# and the comment would change at every run (ADMIN_IPS and PANEL_IP can name the same address). Except
# that a permanent rule takes the place of a temporary one (server-prep-temp): phase B of the SSH step
# deletes the temporary rules, and an old SSH port that the answers open too (443, an EXTRA_PORTS
# entry) would close, since without SSH sources both rules are "PORT/tcp". That rule is then the old
# port's SSH opening: UFW_WANT_SWAP marks it, for ufw_ssh_opening.
ufw_want() {
    local IFS=' ' n=$# spec key i
    spec="${*:2:n-3}"
    key="$(ufw_rule_key "$spec")"
    for i in "${!UFW_WANT_KEYS[@]}"; do
        [[ ${UFW_WANT_KEYS[i]} == "$key" ]] || continue
        if ufw_temp_comment "${UFW_WANT[i]#*$'\t'}" && ! ufw_temp_comment "${!n}"; then
            UFW_WANT[i]="${spec}"$'\t'"${!n}"
            UFW_WANT_SWAP["$spec"]=1
        fi
        return 0
    done
    UFW_WANT+=("${spec}"$'\t'"${!n}")
    UFW_WANT_KEYS+=("$key")
}

# ufw_want_addr ADDR: ADDR as ufw writes it (ufw_addr), or ADDR itself when it cannot say, and then
# the comparison with ufw show added cannot hold: UFW_WANT_EXACT goes to 0 and UFW_WANT_BAD says why.
# Sets UFW_A (a global, so the call needs no subshell).
ufw_want_addr() {
    local why
    UFW_A="$(ufw_addr "$1")" && return 0
    UFW_A="$1"; UFW_WANT_EXACT=0
    why="$(ufw_addr_problem "$1")"
    # once, though the rules of the old SSH port name the same address
    [[ "; $UFW_WANT_BAD; " == *"; $why; "* ]] || UFW_WANT_BAD+="${UFW_WANT_BAD:+; }$why"
}

# RUNNER is ufw_want (step_firewall records the rules first) or rollback_cmd, which only prints the
# commands for rollback.sh. The addresses go as ufw writes them, so the rules compare with ufw show added.
# The lists are split with read: no pathname expansion of an entry.
ufw_allow_ssh() {   # ufw_allow_ssh PORT COMMENT RUNNER
    local port="$1" c="${UFW_TAG}$2" r="$3" ip any=1
    local -a ips=()
    read -rd '' -a ips <<<"${ADMIN_IPS//,/ }"
    for ip in "${ips[@]}"; do
        ufw_want_addr "$ip"
        "$r" ufw allow from "$UFW_A" to any port "$port" proto tcp comment "$c admin"; any=0
    done
    if [[ "$PANEL_ACCESS" == *public* && -n "$PANEL_IP" ]]; then
        ufw_want_addr "$PANEL_IP"
        "$r" ufw allow from "$UFW_A" to any port "$port" proto tcp comment "$c panel"; any=0
    fi
    if [[ "$PANEL_ACCESS" == *tailscale* ]]; then
        "$r" ufw allow in on tailscale0 to any port "$port" proto tcp comment "$c tailscale"; any=0
    fi
    [[ "$PANEL_ACCESS" == *cloudflared* ]] && any=0   # tunnel arrives on loopback (always allowed)
    [[ $any -eq 1 ]] && "$r" ufw limit "${port}/tcp" comment "$c"
    return 0
}

# ufw_wanted_rules: every rule the current answers ask for, in UFW_WANT (see ufw_want)
ufw_wanted_rules() {
    local p e
    local -a extra=()
    UFW_WANT=(); UFW_WANT_KEYS=(); UFW_WANT_EXACT=1; UFW_WANT_BAD=""; UFW_WANT_SWAP=()
    ufw_allow_ssh "$SSH_PORT" ssh ufw_want
    # keep the current SSH port(s) reachable until the new port is confirmed
    for p in $CURRENT_SSH_PORTS; do
        [[ "$p" == "$SSH_PORT" ]] || ufw_allow_ssh "$p" server-prep-temp ufw_want
    done
    if yes_ "$EXPOSE_WEB"; then
        ufw_want ufw allow 80/tcp comment "${UFW_TAG}http"
        ufw_want ufw allow 443/tcp comment "${UFW_TAG}https"
        ufw_want ufw allow 443/udp comment "${UFW_TAG}http3"
        # "route allow 80/tcp" is "route allow proto tcp from any to any port 80" as ufw writes it
        ufw_want ufw route allow 80/tcp comment "${UFW_TAG}docker http"
        ufw_want ufw route allow 443/tcp comment "${UFW_TAG}docker https"
        ufw_want ufw route allow 443/udp comment "${UFW_TAG}docker http3"
    fi
    read -rd '' -a extra <<<"${EXTRA_PORTS//,/ }"
    for e in "${extra[@]}"; do
        [[ "$e" == */* ]] || e="$e/tcp"
        ufw_want ufw allow "$e" comment "${UFW_TAG}extra"
        ufw_want ufw route allow "$e" comment "${UFW_TAG}docker extra"
    done
}

# ssh_move_pending: the SSH step may still need the temporary rules (server-prep-temp) of an old SSH
# port: sshd is set to another port than SSH_PORT (phase A, or a move this run starts), still listens
# on one (a move an earlier run could not finish, see ssh_finish_move), or the SSH step's rollback
# timer is armed (it would put the old port back). Read-only.
ssh_move_pending() {
    [[ -n "$(ports_except "$SSH_PORT" <<<"$CURRENT_SSH_PORTS")" ]] && return 0
    [[ -n "$(ssh_listen_ports | ports_except "$SSH_PORT")" ]] && return 0
    systemctl list-units --all --plain --no-legend --state=active 'server-prep-ssh-rollback-*.timer' 2>/dev/null | grep -q .
}

# ufw_stale_rules KEEP_TEMP: "ufw show added" on stdin, the wanted rules in UFW_WANT_KEYS. Prints
# "SPEC<tab>COMMENT" for each rule the firewall step manages (ufw_fw_owned) that no wanted rule shares
# a key with: a rule of earlier answers. With KEEP_TEMP=1 (ssh_move_pending), the temporary SSH rules
# stay: phase B of the SSH step deletes them once the new port is confirmed.
ufw_stale_rules() {
    local keep_temp="$1" line key k found
    while IFS= read -r line; do
        ufw_rule_split "$line" && ufw_fw_owned "$UFW_R_SPEC" "$UFW_R_COMMENT" || continue
        [[ $keep_temp -eq 1 ]] && ufw_temp_comment "$UFW_R_COMMENT" && continue
        key="$(ufw_rule_key "$UFW_R_SPEC")"
        found=0
        for k in "${UFW_WANT_KEYS[@]}"; do [[ $k == "$key" ]] && { found=1; break; }; done
        [[ $found -eq 1 ]] || printf '%s\t%s\n' "$UFW_R_SPEC" "$UFW_R_COMMENT"
    done
    return 0
}

# ufw_ssh_ports: the ports SSH may need during this run, once each, as "a b ": SSH_PORT, the ports sshd
# is set to (CURRENT_SSH_PORTS, read before the first step) and the ports SSH listens on
# (ssh_listen_ports), as ssh_move_pending reads them. While the SSH step's rollback timer is armed, the
# temporary rules of the old port stay anyway (ufw_stale_rules with KEEP_TEMP=1).
ufw_ssh_ports() { printf '%s %s %s' "$SSH_PORT" "$CURRENT_SSH_PORTS" "$(ssh_listen_ports)" | uniq_ports; }

# ufw_ssh_rule SPEC PORTS: SPEC, a rule of earlier answers as ufw show added writes it, may let SSH in on
# one of PORTS ("822 22 "): an incoming rule for tcp or for every protocol, on every port, one of PORTS, or
# a range or list that holds one (EXTRA_PORTS=2000:2300/tcp holds 2222). Decided by port, not by comment:
# whatever its comment, such a rule lets SSH in, and without SSH sources the https or extra rule took the
# place of the temporary rule of an old SSH port 443 or EXTRA_PORTS entry (ufw_want), so that rule is the
# old port's SSH opening. A route rule never is: route rules filter the traffic the host forwards (to
# containers, through ufw-docker), while SSH to the host goes through the incoming rules. A rule this
# cannot read, such as an app profile (its ports are not in the rule), counts: the cleanup then keeps it
# rather than close SSH. The wanted rules that are not applied go by ufw_ssh_opening.
ufw_ssh_rule() {
    local spec="$1" item p dports="" proto=any
    local short='^[a-z]+( log| log-all)? ([0-9][0-9:,]*)(/([a-z0-9]+))?$' full=' (from|to|on) '
    local to=' to [^ ]+ port ([0-9][0-9:,]*)( |$)' pr=' proto ([a-z0-9]+)$'
    local -a items=() sshp=()
    [[ $spec == 'route '* ]] && return 1
    if [[ $spec =~ $short ]]; then                  # "limit 822/tcp", "allow 2000:2300/tcp", "allow 822"
        dports="${BASH_REMATCH[2]}"; proto="${BASH_REMATCH[4]:-any}"
    elif [[ " $spec " =~ $full && " $spec " != *' app '* ]]; then
        # "allow from 192.168.1.50 to any port 822 proto tcp", "allow in on tailscale0 to any port 822
        # proto tcp"; without "to ... port", every port ("allow from 192.168.1.50")
        [[ $spec =~ $to ]] && dports="${BASH_REMATCH[1]}"
        [[ $spec =~ $pr ]] && proto="${BASH_REMATCH[1]}"
    else
        return 0
    fi
    [[ $proto == any || $proto == tcp ]] || return 1   # SSH is tcp
    [[ -n $dports ]] || return 0
    IFS=, read -ra items <<<"$dports"
    for item in "${items[@]}"; do
        [[ $item =~ ^[0-9]{1,5}(:[0-9]{1,5})?$ ]] || return 0   # a port this cannot read counts
    done
    read -ra sshp <<<"$2"
    for p in "${sshp[@]}"; do
        [[ $p =~ ^[0-9]{1,5}$ ]] && ufw_port_holds "$dports" "$p" && return 0
    done
    return 1
}

UFW_SSH_PORTS=""   # ufw_ssh_ports, read by ufw_cleanup_split when the cleanup holds back rules on the SSH ports
UFW_BLOCKED=""     # the wanted rules that are not applied (ufw_unapplied), ", " between them
UFW_SSH_HELD=""    # those that leave out an SSH opening of the answers (ufw_ssh_opening), ", " between them
UFW_DEL=""         # the rules of earlier answers the firewall step deletes, "SPEC<tab>COMMENT" lines
UFW_KEEP=""        # the ones it keeps on the SSH ports while UFW_SSH_HELD or exceptions hold them back

# ufw_cleanup_split ADDED STALE EXC: sorts the rules of earlier answers (STALE, ufw_stale_rules on ADDED, the
# output of ufw show added) into UFW_DEL and UFW_KEEP, the same way for the plan and ufw_prune_rules. EXC is
# the output of ufw_exceptions on STALE. Two things hold back the deletes that may close SSH:
#   - a wanted rule that is not applied (ufw_unapplied: a rule the firewall step does not manage holds it
#     with another action, for both IP versions or one, or in rule files that do not show it; or a deny or
#     reject rule of the operator's refuses a wanted SSH rule first, ufw_shadowed) and leaves out an SSH
#     opening the answers ask for (ufw_ssh_opening: an SSH rule, or the rule that took the place of an old
#     SSH port's temporary rule): with the operator's "deny from ADDR to any port 822" where ADMIN_IPS asks
#     to allow ADDR, the old SSH rule may be the only SSH opening left;
#   - a rule of earlier answers that is the exception of a deny or reject rule of the operator's (EXC): its
#     delete would refuse SSH sources the answers let in.
# Then the rules of earlier answers that may let SSH in on ufw_ssh_ports stay (ufw_ssh_rule: by port, never
# by comment, a range or list that holds an SSH port too), those of EXC among them, and the others go.
# Without either, all of them go, also while a wanted rule that is no SSH opening is not applied: on another
# port (the operator's "deny 80/tcp" with EXPOSE_WEB=yes), or on an SSH port beside the answers' own SSH
# rules (EXTRA_PORTS=822, or a range that holds 822, where ADMIN_IPS gives SSH sources). Those SSH rules say
# whether SSH is open, and one that a deny refuses first is not applied either (ufw_shadowed); holding the
# cleanup back for the extra port kept the SSH rule of a removed address, and failed every run, while the
# admin's own SSH rule came before the deny. Deleting them never closes an SSH opening the answers ask for.
# Globals, so the callers need no subshell.
ufw_cleanup_split() {
    local blocked s spec c w hold=0 nl=$'\n'
    local -A exc=() wc=()
    UFW_SSH_PORTS=""; UFW_BLOCKED=""; UFW_SSH_HELD=""; UFW_DEL=""; UFW_KEEP=""
    blocked="$(ufw_unapplied <<<"$1")"
    UFW_BLOCKED="$blocked"
    while IFS=$'\t' read -r spec c _; do
        [[ -n $spec ]] && exc["${spec}"$'\t'"${c}"]=1
    done <<<"$3"
    [[ -n $blocked || ${#exc[@]} -gt 0 ]] && UFW_SSH_PORTS="$(ufw_ssh_ports)"
    if [[ -n $blocked ]]; then
        for w in "${UFW_WANT[@]}"; do wc["${w%%$'\t'*}"]="${w#*$'\t'}"; done
        # ufw_unapplied names rules of UFW_WANT: one that is not there would count, to be safe
        while IFS= read -r s; do
            [[ -n $s ]] || continue
            if [[ -z ${wc["$s"]+x} ]] || ufw_ssh_opening "$s" "${wc["$s"]}"; then
                UFW_SSH_HELD+="${UFW_SSH_HELD:+, }$s"
            fi
        done <<<"${blocked//, /$nl}"
    fi
    [[ -n $UFW_SSH_HELD || ${#exc[@]} -gt 0 ]] && hold=1
    while IFS=$'\t' read -r spec c; do
        [[ -n $spec ]] || continue
        if [[ -n ${exc["${spec}"$'\t'"${c}"]:-} ]] ||
            { [[ $hold -eq 1 ]] && ufw_ssh_rule "$spec" "$UFW_SSH_PORTS"; }; then
            UFW_KEEP+="${UFW_KEEP:+$nl}${spec}"$'\t'"${c}"
        else
            UFW_DEL+="${UFW_DEL:+$nl}${spec}"$'\t'"${c}"
        fi
    done <<<"$2"
    return 0
}

# ufw_ssh_ports_shown: UFW_SSH_PORTS for a message, ", " between the ports ("822, 2222")
ufw_ssh_ports_shown() { local p="${UFW_SSH_PORTS% }"; printf '%s\n' "${p// /, }"; }

# ufw_keep_why EXC: why ufw_cleanup_split keeps rules of earlier answers, for the plan: the wanted SSH openings
# that are not applied (UFW_SSH_HELD, ufw_ssh_opening), then the exceptions (EXC, ufw_exceptions), "; " between
# them
ufw_keep_why() {
    local why=""
    [[ -z $UFW_SSH_HELD ]] || why="a UFW rule the firewall step does not manage blocks ${UFW_SSH_HELD}"
    [[ -z $1 ]] || why+="${why:+; }$(ufw_exception_text "$1")"
    printf '%s\n' "$why"
}

# ufw_plan_cleanup: for the plan, the rules of earlier answers the firewall step will delete, and those it
# keeps on the SSH ports (ufw_cleanup_split). Nothing when UFW is not installed yet, or ufw show added does
# not run (a dry run without root).
ufw_plan_cleanup() {
    local added stale keep_temp=0 spec c ssh=0 exc why
    ufw_wanted_rules
    ssh_move_pending && keep_temp=1
    added="$(ufw_added 2>/dev/null)"
    stale="$(ufw_stale_rules "$keep_temp" <<<"$added")"
    [[ -n $stale ]] || return 0
    if [[ $UFW_WANT_EXACT -ne 1 ]]; then
        echo "  Firewall cleanup .. none, the rules of earlier answers stay: in ADMIN_IPS / PANEL_IP, ${UFW_WANT_BAD}"
        return 0
    fi
    ufw_tuples_now
    exc="$(ufw_exceptions "$stale")"
    ufw_cleanup_split "$added" "$stale" "$exc"
    why="$(ufw_keep_why "$exc")"
    if [[ -z $UFW_DEL ]]; then
        echo "  Firewall cleanup .. none, the rules of earlier answers stay: ${why}"
        return 0
    fi
    echo "  Firewall cleanup .. deletes the UFW rules server-prep added for earlier answers:"
    while IFS=$'\t' read -r spec c; do
        printf '                        %s  # %s\n' "$spec" "$c"
        ufw_ssh_comment "$c" && ssh=1
    done <<<"$UFW_DEL"
    if [[ $ssh -eq 1 ]]; then
        warn "SSH rules among them: new SSH logins then come only from the sources answered above (sessions already open stay up)"
    fi
    [[ -z $UFW_KEEP ]] ||
        echo "  Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) $(ufw_ssh_ports_shown): ${why}"
    # an old tailnet rule whose delete lets a deny of another network refuse what comes in on tailscale0
    # from it (ufw_exceptions DEL iface): the run warns once, at the delete
    exc="$(ufw_exceptions "$UFW_DEL" iface)"
    [[ -z $exc ]] || warn "$(ufw_iface_loss_text "$exc") (devices behind a subnet router that keeps their own addresses, or a site-to-site link)"
    # a wanted limit rule the files show for IPv4 alone: ufw may skip it for IPv6 when the run adds it
    # (ufw_missing_rules), whether ufw skipped it before or the IPv4 rule is the operator's own. Only the
    # rules the run deletes count: those it keeps on the SSH ports stay open.
    ufw_missing_rules "$added" "$UFW_DEL" 0
    if [[ -n $UFW_MAYBE ]]; then
        warn "UFW's files have no 'limit' rule for ${UFW_MAYBE}, but have it for IPv4: if ufw skips it when the run adds it (a kernel that cannot rate-limit IPv6), the run keeps them and fails"
    fi
    return 0
}

# ufw_stale_near SPEC VERSIONS: the rules of earlier answers on stdin ("SPEC<tab>COMMENT", ufw_stale_rules).
# True when one of them has a port of the wanted rule SPEC, with its protocol, in one of VERSIONS ("4",
# "6" or "4 6"): the IP version of its source address, or both without one. Route or not: deleting such
# a rule may close an opening that SPEC, missing in that IP version, would give. A rule of a shape that
# ufw_spec_fields cannot read counts too. Reads stdin only.
ufw_stale_near() {
    local vers=" $2 " proto lo hi spec slo shi v sv
    ufw_spec_fields "$1" || return 0
    proto="$UFW_F_PROTO"; lo="${UFW_F_PORT%%:*}"; hi="${UFW_F_PORT##*:}"
    while IFS=$'\t' read -r spec _; do
        [[ -n $spec ]] || continue
        ufw_spec_fields "$spec" || return 0
        [[ $UFW_F_PROTO == "$proto" ]] || continue
        slo="${UFW_F_PORT%%:*}"; shi="${UFW_F_PORT##*:}"
        (( 10#$slo <= 10#$hi && 10#$lo <= 10#$shi )) || continue
        case $UFW_F_SRC in
            -) sv="4 6" ;;
            *:*) sv=6 ;;
            *) sv=4 ;;
        esac
        for v in $sv; do [[ $vers == *" $v "* ]] && return 0; done
    done
    return 1
}

UFW_MISSING=""       # ufw_missing_rules: the wanted rules missing, ", " between them ("KEY" or "KEY (IPv6)")
UFW_MISSING_PART=0   # 1 when one of them is missing for one IP version alone
UFW_MAYBE=""         # before the adds: the wanted limit rules ufw may skip for IPv6, as "KEY (IPv6)"

# ufw_missing_rules ADDED STALE AFTER: the wanted rules (UFW_WANT) the cleanup must wait for, in UFW_MISSING,
# UFW_MISSING_PART and UFW_MAYBE (globals, so the callers need no subshell). ADDED is "ufw show added",
# STALE the rules of earlier answers the cleanup deletes (UFW_DEL of ufw_cleanup_split: those it keeps on
# the SSH ports stay open). Reads the rule files again (ufw_tuples_now).
# AFTER=1, once step_firewall has added the wanted rules: every one must be there, under the key it has
# here, with its action (its own add, or a rule held with that action). Otherwise an add failed or ufw
# wrote it another way: the comparison cannot be trusted. An IP version where a rule the step does not
# manage holds it with another action is not missing: that answer is not applied there (ufw_unapplied),
# and ufw_cleanup_split has decided what it holds back. Nor is a wanted rule that ufw_unapplied names
# (UFW_BLOCKED) while the files show no rule with its key at all and "ufw show added" lists one: the rule
# files do not show the rule that holds it (ufw_held_state unseen). "ufw show added" prints a rule for one
# IP version like one for both, so the rule files say which IP versions have it (ufw_want_halves). A rule
# missing in one IP version alone counts only when a rule of earlier answers on its port covers that IP
# version (ufw_stale_near): that rule may be the only opening left there. Then 80/443 after
# EXPOSE_WEB=no, or an IPv4 admin rule, still go. When the rule files cannot be read, by its key in
# "ufw show added" alone.
# AFTER=0, before the adds (the plan, a dry run): UFW_MISSING stays empty, since nothing tells whether
# an add will work. ufw skips a limit rule the kernel cannot apply for IPv6 ("Skipping unsupported IPv6
# 'limit' rule") and exits 0, at every run, and only ufw's own test tells (as root, it adds a rule to a
# test chain, which a dry run must not do). So UFW_MAYBE lists the wanted limit rules the files show for
# IPv4 but not for IPv6, while a rule of earlier answers covers IPv6 (ufw_stale_near): after such a skip,
# the real run keeps the rules of earlier answers. The same files come from an operator who deleted their
# own IPv6 rule beside the step's IPv4 half, or from IPV6=no turned to yes: then the add works and the
# real run deletes them, so the plan and the dry run still list them, and only say they may stay.
ufw_missing_rules() {
    local stale="$2" after="$3" w spec k wa halves v a o miss nv nm nd c
    local -A have=()
    UFW_MISSING=""; UFW_MISSING_PART=0; UFW_MAYBE=""
    while IFS= read -r c; do
        ufw_rule_split "$c" && have["$(ufw_rule_key "$UFW_R_SPEC")"]=1
    done <<<"$1"
    ufw_tuples_now
    for w in "${UFW_WANT[@]}"; do
        spec="${w%%$'\t'*}"; k="$(ufw_rule_key "$spec")"
        if halves="$(ufw_want_halves "$spec")"; then
            wa="$(ufw_rule_action "$spec")"; miss=""; nv=0; nm=0; nd=0
            while read -r v a o _; do   # the rest (its comment) is not needed here
                nv=$((nv + 1))
                [[ $a == "$wa" ]] && continue
                # a rule the step does not manage with another action holds that IP version: the answer is
                # not applied there (ufw_unapplied), and ufw_cleanup_split decides what that holds back
                [[ $a != - && $o -eq 0 ]] && continue
                [[ $a == - ]] && nd=$((nd + 1))
                nm=$((nm + 1)); miss+="${miss:+ }$v"
            done <<<"$halves"
            # no rule with its key in the files, while "ufw show added" lists one and ufw_unapplied names it:
            # the files do not show the rule that holds it (unseen), not applied either
            [[ $nd -eq $nv && -n ${have[$k]:-} && ", ${UFW_BLOCKED}, " == *", ${spec}, "* ]] && continue
            if [[ $nm -gt 0 && $nm -eq $nv ]]; then
                [[ $after -eq 1 ]] && UFW_MISSING+="${UFW_MISSING:+, }$k"
            elif [[ $nm -gt 0 ]] && { [[ $after -eq 1 ]] || [[ $wa == limit && $miss == 6 ]]; } &&
                ufw_stale_near "$spec" "$miss" <<<"$stale"; then
                if [[ $after -eq 1 ]]; then
                    UFW_MISSING+="${UFW_MISSING:+, }$k ($(ufw_versions "$miss"))"; UFW_MISSING_PART=1
                else
                    UFW_MAYBE+="${UFW_MAYBE:+, }$k (IPv6)"
                fi
            fi
        elif [[ $after -eq 1 && -z ${have[$k]:-} ]]; then
            UFW_MISSING+="${UFW_MISSING:+, }$k"
        fi
    done
    return 0
}

# ufw_prune_rules: deletes the rules of earlier answers (ufw_stale_rules), once step_firewall has added
# the wanted ones, so SSH stays reachable throughout. A dry run only prints the commands, and warns when
# the real run may keep them (UFW_MAYBE). Each rule goes by its words and comment, not its number: ufw
# deletes its IPv6 copy too, and nothing else. Returns 1, and deletes nothing, when it cannot tell which
# rules to keep: an address it cannot write as ufw does, or a wanted rule missing after the adds. Returns 1,
# keeps the rules of earlier answers on the SSH ports and deletes the others (ufw_cleanup_split), while a
# wanted SSH rule, or the rule in the place of an old SSH port's temporary one (ufw_ssh_opening), is not
# applied (ufw_unapplied: a rule the step does not manage holds it with another action or the rule files do
# not show it, also in a dry run, from "ufw show added"; or a deny or reject rule of the operator's refuses
# a wanted SSH rule first, ufw_shadowed), or while a rule of earlier answers is the exception of such a rule
# (ufw_exceptions: its delete would refuse SSH sources the answers let in). Another wanted rule that is not
# applied, on another port or a range that holds an SSH port, holds nothing back: its warning and to-do
# (ufw_keep_held) stay, and the result follows the deletes. Returns 1 too when a delete fails. While a rule
# it does not manage blocks a wanted SSH rule, the to-do also gives the deletes of the rules it keeps: that
# rule may hold the answers back on purpose, which no answer can say. The to-dos with inserts
# (ufw_warn_exceptions, ufw_warn_iface_losses) name the numbers after the deletes and stay queued:
# step_firewall gives them with those of ufw_warn_shadowed, in one order (ufw_flush_insert_todos).
ufw_prune_rules() {
    local keep_temp=0 added stale spec c list="" n=0 failed="" exc loss="" lost="" line dels="" kept="" rc=0
    local -a words=()
    local -A bad=()
    UFW_DEL=""; UFW_KEEP=""   # ufw_cleanup_split sets them below; nothing deleted when it does not run
    ssh_move_pending && keep_temp=1
    added="$(ufw_added 2>/dev/null)"
    stale="$(ufw_stale_rules "$keep_temp" <<<"$added")"
    [[ -n $stale ]] || return 0
    if [[ $UFW_WANT_EXACT -ne 1 ]]; then
        warn "the UFW rules of earlier answers are kept: in ADMIN_IPS / PANEL_IP, ${UFW_WANT_BAD}"
        note "UFW rules of earlier answers kept: in ADMIN_IPS / PANEL_IP, ${UFW_WANT_BAD}"
        todo "Fix ADMIN_IPS / PANEL_IP in /etc/server-prep/server-prep.conf (${UFW_WANT_BAD}), then re-run the firewall step: it deletes the UFW rules server-prep added for earlier answers"
        return 1
    fi
    # A wanted rule held by a rule the step does not manage with another action (or that the rule files
    # do not show), or a wanted SSH rule such a rule refuses first (a deny that comes before it), is not
    # applied; a rule of earlier answers that lets SSH sources the answers let in pass before such a deny,
    # which refuses them once it is gone, is its exception (ufw_exceptions). While one of them may let SSH
    # in, the rules of earlier answers that may too stay (an old SSH rule may be the only SSH opening left),
    # and the others go (ufw_cleanup_split). In a dry run too: the rules that hold or refuse wanted ones are
    # there before any add.
    ufw_tuples_now
    exc="$(ufw_exceptions "$stale")"
    ufw_cleanup_split "$added" "$stale" "$exc"
    if [[ -n $UFW_DEL ]]; then
        # Every wanted rule must be there after the adds, with its action (ufw_missing_rules), but those that
        # are not applied: ufw_cleanup_split decided for them. Only the rules it deletes count. A dry run adds
        # nothing and cannot tell whether an add will work: it lists the deletes, and says when the files show
        # a wanted limit rule for IPv4 alone, which ufw may skip for IPv6 when the real run adds it (then that
        # run keeps them).
        ufw_missing_rules "$added" "$UFW_DEL" "$((1 - DRY_RUN))"
        if [[ -n $UFW_MAYBE ]]; then
            warn "UFW's files have no 'limit' rule for ${UFW_MAYBE}, but have it for IPv4: if ufw skips it when the real run adds it (\"Skipping unsupported IPv6 'limit' rule\" in the log: a kernel that cannot rate-limit IPv6), that run keeps the rules of earlier answers below and fails"
            note "the real run keeps the rules of earlier answers if ufw skips the rule for ${UFW_MAYBE} when it adds it"
        fi
        if [[ -n $UFW_MISSING ]]; then
            warn "UFW does not show the new rule(s) for ${UFW_MISSING}: the rules of earlier answers are kept (see $LOG_FILE)"
            note "UFW rules of earlier answers kept: no new rule for ${UFW_MISSING}"
            if [[ $UFW_MISSING_PART -eq 1 ]]; then
                todo "Check the firewall step's ufw commands in $LOG_FILE, then re-run it: it deletes the UFW rules server-prep added for earlier answers. When ufw printed \"Skipping unsupported IPv6 'limit' rule\" there, the kernel cannot rate-limit IPv6 and every run skips that rule again: give SSH sources in ADMIN_IPS (or PANEL_ACCESS=tailscale) in /etc/server-prep/server-prep.conf, which get allow rules, then re-run the firewall step"
            else
                todo "Check the firewall step's ufw commands in $LOG_FILE, then re-run it: it deletes the UFW rules server-prep added for earlier answers"
            fi
            UFW_DEL=""; rc=1
        fi
    fi
    if [[ -n $UFW_DEL ]]; then
        # What an old tailnet rule lets in from outside the tailnet's range, which a deny of the operator's
        # refuses once it is gone (ufw_exceptions DEL iface, the rules kept on the SSH ports staying): read
        # before the deletes, said after them
        loss="$(ufw_exceptions "$UFW_DEL" iface)"
        while IFS=$'\t' read -r spec c; do
            read -ra words <<<"$spec"   # the plain words of the rule (ufw_fw_owned), as ufw show added writes them
            if [[ ${words[0]} == route ]]; then
                run ufw --force route delete "${words[@]:1}" comment "$c"
            else
                run ufw --force delete "${words[@]}" comment "$c"
            fi || bad["$spec"]=1
        done <<<"$UFW_DEL"
        # A delete that matches no rule only prints "Could not delete non-existent rule": ufw exits 0. So the
        # rules are read again, and a rule of earlier answers still there counts as a failed delete.
        if [[ $DRY_RUN -eq 0 ]]; then
            while IFS=$'\t' read -r spec c; do
                [[ -n $spec ]] && bad["$spec"]=1
            done <<<"$(ufw_added 2>/dev/null | ufw_stale_rules "$keep_temp")"
        fi
        while IFS=$'\t' read -r spec c; do
            if [[ -n ${bad[$spec]:-} ]]; then
                failed+="${failed:+; }$spec"
            else
                list+="${list:+; }${spec} (${c})"
                n=$((n + 1))
            fi
        done <<<"$UFW_DEL"
        if [[ $DRY_RUN -eq 1 ]]; then
            note "would delete ${n} UFW rule(s) of earlier answers: ${list}"
        elif [[ $n -gt 0 ]]; then
            note "deleted ${n} UFW rule(s) of earlier answers: ${list}"
        fi
    fi
    # The exceptions' warnings and to-dos name rules by their number in "ufw status numbered": after the
    # deletes above, which can move them up, read again (the rules kept stay, so the same exceptions). A dry
    # run deletes nothing: it reads the rule files as those deletes leave them (ufw_tuples_without), so it
    # names the numbers the run names, but for an IPv6 rule: "ufw status numbered" lists every IPv4 rule
    # first, so each IPv4 rule the run adds moves it down one, and the dry run adds none.
    if [[ -n $exc && $DRY_RUN -eq 0 && $n -gt 0 ]]; then
        ufw_tuples_now
        exc="$(ufw_exceptions "$(ufw_added 2>/dev/null | ufw_stale_rules "$keep_temp")")"
    elif [[ -n $exc && $DRY_RUN -eq 1 && -n $UFW_DEL ]]; then
        ufw_tuples_now
        ufw_tuples_without "$UFW_DEL"
        exc="$(ufw_exceptions "$UFW_KEEP")"
        ufw_tuples_now
    fi
    [[ -z $exc ]] || ufw_warn_exceptions "$exc"
    while IFS= read -r line; do
        [[ -n $line && -z ${bad["${line%%$'\t'*}"]:-} ]] && lost+="${line}"$'\n'
    done <<<"$loss"
    [[ -z $lost ]] || ufw_warn_iface_losses "$lost"
    while IFS=$'\t' read -r spec c; do
        [[ -n $spec ]] || continue
        kept+="${kept:+; }${spec} (${c})"
        read -ra words <<<"$spec"
        if [[ ${words[0]} == route ]]; then
            dels+="${dels:+; }sudo ufw route delete ${words[*]:1} comment '${c}'"
        else
            dels+="${dels:+; }sudo ufw delete ${spec} comment '${c}'"
        fi
    done <<<"$UFW_KEEP"
    if [[ -n $UFW_SSH_HELD && -n $UFW_KEEP ]]; then
        warn "the UFW rules of earlier answers on the SSH port(s) $(ufw_ssh_ports_shown) are kept: a UFW rule the firewall step does not manage blocks ${UFW_SSH_HELD} (see its warning)"
        note "UFW rules of earlier answers kept: not applied: ${UFW_SSH_HELD}; kept on the SSH port(s) $(ufw_ssh_ports_shown): ${kept}"
        # the rule that blocks it may be there on purpose ("deny from ::/0 to any port 822": no SSH over
        # IPv6), and no answer says so: the to-do also gives the deletes, which the operator then runs
        todo "UFW: the rules server-prep added for earlier answers on the SSH port(s) $(ufw_ssh_ports_shown) stay while ${UFW_SSH_HELD} is not applied: ${kept}. Apply it with the command of its to-do, or change the answers, then re-run the firewall step: it deletes them. Or, when the rule that blocks it is there on purpose, delete them yourself once you know the SSH rules that stay let you in (sessions already open stay up): ${dels}"
        rc=1
    fi
    if [[ -n $exc ]]; then
        if [[ -n $UFW_SSH_HELD ]]; then
            note "UFW rules of earlier answers kept: $(ufw_exception_text "$exc")"
        else
            note "UFW rules of earlier answers kept: $(ufw_exception_text "$exc"); kept on the SSH port(s) $(ufw_ssh_ports_shown): ${kept}"
        fi
        rc=1
    fi
    if [[ -n $failed ]]; then
        note "could not delete: ${failed} (see $LOG_FILE)"
        todo "Delete the UFW rule(s) server-prep could not: ${failed} (sudo ufw status numbered, then sudo ufw delete <number>, highest first)"
        return 1
    fi
    return "$rc"
}

# ufw_held_rules: "ufw show added" on stdin, the wanted rules in UFW_WANT. Prints
# "WANT_SPEC<tab>WANT_COMMENT<tab>SPEC<tab>COMMENT" for each wanted rule whose key a rule the firewall
# step does not manage (ufw_fw_owned) holds: the operator's, a panel's, the endlessh step's. The step
# leaves that rule as it is: adding the wanted one would replace it, comment included, and a later run
# could then delete it. ufw keeps one rule per key in each IP version, so two rules can show for one key
# (one for IPv4, one for IPv6, see ufw_tuples): then the one with another action than the wanted rule's.
ufw_held_rules() {
    local line w h key pick
    local -A theirs=()
    while IFS= read -r line; do
        ufw_rule_split "$line" || continue
        ufw_fw_owned "$UFW_R_SPEC" "$UFW_R_COMMENT" && continue
        key="$(ufw_rule_key "$UFW_R_SPEC")"
        theirs["$key"]+="${UFW_R_SPEC}"$'\t'"${UFW_R_COMMENT}"$'\n'
    done
    for w in "${UFW_WANT[@]}"; do
        pick=""
        while IFS= read -r h; do
            [[ -n $h ]] || continue
            [[ -n $pick ]] || pick="$h"
            if [[ $(ufw_rule_action "${h%%$'\t'*}") != "$(ufw_rule_action "${w%%$'\t'*}")" ]]; then
                pick="$h"; break
            fi
        done <<<"${theirs["$(ufw_rule_key "${w%%$'\t'*}")"]:-}"
        [[ -n $pick ]] && printf '%s\t%s\n' "$w" "$pick"
    done
    return 0
}

# ufw_rule_action SPEC: the action of a rule (allow, deny, reject, limit), route or not
ufw_rule_action() { local s="${1#route }"; printf '%s\n' "${s%% *}"; }

# ufw_spec_fields SPEC: SPEC, a rule as "ufw show added" writes it, in the fields of its "### tuple ###"
# line (ufw_tuples), when it has one of the shapes the firewall step adds (ufw_wanted_rules): "[route ]ACTION
# PORT/PROTO", "ACTION from ADDR to any port PORT proto PROTO" or "ACTION in on IFACE to any port PORT proto
# PROTO", each also with a log option where ufw writes it (after the action, or after "in on IFACE": an
# operator's rule held in the place of a wanted one can have one). Sets UFW_F_ROUTE (route or -),
# UFW_F_ACTION, UFW_F_LOG (log, log-all or -), UFW_F_IN (the interface, or -), UFW_F_SRC (the source
# address, or - for any), UFW_F_PORT and UFW_F_PROTO: globals, so the callers need no subshell. False
# for any other rule.
ufw_spec_fields() {
    local a='^(route )?(allow|deny|reject|limit)' lg='( log| log-all)?' p='([0-9]+(:[0-9]+)?)' pr='(tcp|udp)$'
    local short="${a}${lg} ${p}/${pr}" from="${a}${lg} from ([0-9A-Fa-f.:/]+) to any port ${p} proto ${pr}"
    local on="${a} in on ([^ ]+)${lg} to any port ${p} proto ${pr}"
    UFW_F_IN=-; UFW_F_SRC=-
    if [[ $1 =~ $short ]]; then
        UFW_F_LOG="${BASH_REMATCH[3]}"; UFW_F_PORT="${BASH_REMATCH[4]}"; UFW_F_PROTO="${BASH_REMATCH[6]}"
    elif [[ $1 =~ $from ]]; then
        UFW_F_LOG="${BASH_REMATCH[3]}"; UFW_F_SRC="${BASH_REMATCH[4]}"; UFW_F_PORT="${BASH_REMATCH[5]}"
        UFW_F_PROTO="${BASH_REMATCH[7]}"
    elif [[ $1 =~ $on ]]; then
        UFW_F_IN="${BASH_REMATCH[3]}"; UFW_F_LOG="${BASH_REMATCH[4]}"; UFW_F_PORT="${BASH_REMATCH[5]}"
        UFW_F_PROTO="${BASH_REMATCH[7]}"
    else
        return 1
    fi
    UFW_F_LOG="${UFW_F_LOG# }"; UFW_F_LOG="${UFW_F_LOG:--}"
    UFW_F_ROUTE="${BASH_REMATCH[1]:+route}"; UFW_F_ROUTE="${UFW_F_ROUTE:--}"; UFW_F_ACTION="${BASH_REMATCH[2]}"
}

UFW_TUPLES=""     # ufw_tuples output, read by ufw_tuples_now
UFW_TUPLES_OK=0   # 1 when it could be read
UFW_V6=0          # 1 when ufw applies IPv6 rules (ufw_ipv6_on)

# ufw_tuples_now: reads the rule files again into UFW_TUPLES (ufw_tuples). When they cannot be read (a
# dry run without root), UFW_TUPLES_OK is 0 and the callers go by "ufw show added" alone, as before
# server-prep read the files.
ufw_tuples_now() {
    UFW_TUPLES_OK=0; UFW_V6=0
    UFW_TUPLES="$(ufw_tuples)" || { UFW_TUPLES=""; return 1; }
    UFW_TUPLES_OK=1
    ufw_ipv6_on && UFW_V6=1
    return 0
}

# ufw_tuples_without DEL: UFW_TUPLES (ufw_tuples_now) without the rules of DEL ("SPEC<tab>COMMENT" lines, the
# UFW_DEL of ufw_cleanup_split), as the rule files are once the firewall step has deleted them: ufw deletes a
# rule by its words and comment (ufw_tuple_command and its comment), its copy for the other IP version too.
# For a dry run, which deletes nothing: the numbers its warnings and to-dos name (ufw_numbered) are then the
# ones the run names after its deletes, but for an IPv6 rule, which each IPv4 rule the run adds moves down one
# ("ufw status numbered" lists every IPv4 rule first): the run's adds are not counted. A rule without a
# comment is never one of them, so a block list of the operator's is not rewritten into commands.
ufw_tuples_without() {
    local line ver act route log proto dport dst sport src dir fin fout dapp sapp c cmd out=""
    local -A del=()
    while IFS= read -r line; do
        [[ -n $line ]] && del["$line"]=1
    done <<<"$1"
    [[ ${#del[@]} -gt 0 && $UFW_TUPLES_OK -eq 1 ]] || return 0
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        IFS=$'\t' read -r ver act route log proto dport dst sport src dir fin fout dapp sapp c <<<"$line"
        if [[ -n $c ]]; then
            cmd="$(ufw_tuple_command "$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp")"
            [[ -n ${del["${cmd}"$'\t'"${c}"]:-} ]] && continue
        fi
        out+="${line}"$'\n'
    done <<<"$UFW_TUPLES"
    UFW_TUPLES="${out%$'\n'}"
}

# ufw_want_halves SPEC: for each IP version the wanted rule SPEC applies to, "VERSION ACTION OURS[ COMMENT]":
# the action of the rule with SPEC's key in that version's rule file, "-" when there is none (ufw keeps
# one rule per key in each file), whether the firewall step manages that rule (ufw_fw_owned: 1, so its
# own add replaces it) or not (0), then its comment, when it has one (spaces and all, to the end of the
# line). SPEC applies to the IP version of its source address, or without one to both (IPv4 alone when
# ufw applies no IPv6 rules). Reads UFW_TUPLES (ufw_tuples_now), through ufw_key_rule. False, and prints
# nothing, when it cannot tell: the files could not be read, SPEC is not one of the shapes the firewall
# step adds (ufw_spec_fields), or it is an IPv6 rule while ufw applies none.
ufw_want_halves() {
    local v got
    local -a vers=()
    [[ $UFW_TUPLES_OK -eq 1 ]] && ufw_spec_fields "$1" && ufw_want_vers "$UFW_F_SRC" || return 1
    vers=("${UFW_WV[@]}")
    for v in "${vers[@]}"; do
        got="- 0"
        ufw_key_rule "$1" "$v" && got="$UFW_K_ACT $UFW_K_OWNED${UFW_K_COMMENT:+ $UFW_K_COMMENT}"
        printf '%s %s\n' "$v" "$got"
    done
}

# ufw_held_state WANT SPEC [WANT_COMMENT]: what the rule files say of the wanted rule WANT (comment
# WANT_COMMENT), whose key SPEC holds, a rule the firewall step does not manage (ufw_held_rules), from
# ufw_want_halves. "The step's own rule" below is a rule it manages with WANT's action and WANT_COMMENT
# (any comment when WANT_COMMENT is empty). One line:
#   same           every IP version WANT applies to has a rule with WANT's action: the answer holds
#   same V         the same, but only IP version V has a rule the step does not manage (SPEC covers V
#                  only), and the other one the step's own rule
#   add V          SPEC covers one IP version only, with WANT's action, and IP version V (4 or 6) has no
#                  rule with WANT's key, or one the step manages that is not its own rule (another action
#                  or comment, such as the server-prep-temp comment of a move that could not finish, which
#                  phase B of the SSH step deletes by number): the step adds WANT for V alone
#                  (ufw_half_spec), which replaces that rule, and ufw leaves SPEC as it is
#   other          a rule the step does not manage has another action in every IP version WANT applies to:
#                  the answer is not applied
#   other O        that rule covers IP version O only: the answer is not applied there, and the other IP
#                  version has the step's own rule, or a rule it does not manage with WANT's action
#   other O add V  the same, but IP version V has no rule with WANT's key, or one the step manages that is
#                  not its own rule: the step adds WANT for V alone, so a rule of the operator for one IP
#                  version never leaves the other one without the opening the answers ask for (SSH on a
#                  first run with UFW off)
#   unseen         WANT has no source address, and the files show no rule the step does not manage with
#                  its key, although "ufw show added" (which ufw prints from these files) lists SPEC: they
#                  changed since, or server-prep reads them another way than ufw. Nothing tells which IP
#                  versions SPEC covers: the answer is not applied, as for other
# "ufw show added" prints a rule for one IP version like a rule for both, so SPEC alone cannot tell
# these apart. When the files cannot tell (ufw_want_halves is false: they cannot be read, which makes
# "ufw show added" fail too, or WANT is a shape the step never adds), or they show no rule the step does
# not manage for WANT's source address (ufw show added names it, and so its IP version), by the actions
# of WANT and SPEC alone, as before: same or other.
ufw_held_state() {
    local wc="${3:-}" wa halves v a ours cm add="" oth="" them="" mine=0 n=0
    wa="$(ufw_rule_action "$1")"
    if halves="$(ufw_want_halves "$1")"; then
        while read -r v a ours cm; do
            n=$((n + 1))
            if [[ $a == "$wa" && $ours -eq 1 && ( -z $wc || $cm == "$wc" ) ]]; then
                mine=1
            elif [[ $a == "$wa" && $ours -eq 0 ]]; then
                them+="${them:+ }$v"
            elif [[ $a == - || $ours -eq 1 ]]; then
                add+="${add:+ }$v"
            else
                oth+="${oth:+ }$v"
            fi
        done <<<"$halves"
        if [[ -n $oth ]]; then
            if [[ $n -gt 1 && $oth != *' '* ]]; then echo "other ${oth}${add:+ add $add}"; else echo other; fi
            return 0
        fi
        if [[ -n $them ]]; then
            if [[ -n $add ]]; then
                echo "add ${add}"
            elif [[ $mine -eq 1 ]]; then
                echo "same ${them}"
            else
                echo same
            fi
            return 0
        fi
        ufw_spec_fields "$1"
        if [[ $UFW_F_SRC == - ]]; then echo unseen; return 0; fi
    fi
    if [[ $(ufw_rule_action "$2") == "$wa" ]]; then echo same; else echo other; fi
}

# ufw_half_spec SPEC VERSION: the rule SPEC (without a source address, see ufw_spec_fields) for one IP
# version: "from 0.0.0.0/0" (4) or "from ::/0" (6), its log option where ufw writes it (get_command in
# ufw's parser.py: after the action, or after "in on IFACE"). ufw adds it to that version's file alone,
# and prints it like SPEC in "ufw show added". False for another rule.
ufw_half_spec() {
    local any=0.0.0.0/0 r="" i="" l=""
    ufw_spec_fields "$1" && [[ $UFW_F_SRC == - ]] || return 1
    [[ $2 == 6 ]] && any=::/0
    [[ $UFW_F_ROUTE == route ]] && r="route "
    [[ $UFW_F_IN == - ]] || i="in on $UFW_F_IN "
    [[ $UFW_F_LOG == - ]] || l="$UFW_F_LOG "
    printf '%s%s %s%sfrom %s to any port %s proto %s\n' "$r" "$UFW_F_ACTION" "$i" "$l" "$any" "$UFW_F_PORT" "$UFW_F_PROTO"
}

# ufw_versions VERSIONS: "4 6" as "IPv4 and IPv6", for the messages
ufw_versions() { local s="IPv${1// / and IPv}"; printf '%s\n' "$s"; }

# ufw_whose COMMENT: whose rule a UFW rule the firewall step does not manage is, from its comment, for
# the messages
ufw_whose() {
    if [[ ${1#"$UFW_TAG"} == "endlessh tarpit" ]]; then
        echo "the endlessh step's UFW rule"
    elif [[ $1 == "$UFW_TAG"* ]]; then
        echo "a UFW rule of another server-prep step"
    else
        echo "a UFW rule without the server-prep tag"
    fi
}

# ufw_keep_held WANT WANT_COMMENT SPEC COMMENT STATE: the firewall step leaves SPEC, a rule it does not
# manage, in the place of the wanted rule WANT (ufw_held_rules). STATE is ufw_held_state's. same (or same
# V, SPEC covers V alone): the answer holds, a note. add V: SPEC covers the other IP version only, a note:
# step_firewall adds WANT for V alone. other (deny where the answers open a port, allow where they ask
# for limit), for every IP version or one: the answer is not applied, a warning and a to-do with the
# command that applies it, for the IP version SPEC covers alone when it covers one (so the to-do leaves a
# rule of the operator for the other one as it is). Returns 1 then. unseen (the rule files do not show
# SPEC): the same, and the warning says so. A rule for one IP version is named in the words that add it
# ("limit from ::/0 to any port 822 proto tcp", log option included): "ufw show added" prints it like a
# rule for both.
ufw_keep_held() {
    local want="$1" wc="$2" rule="$3${4:+ # $4}" st="$5" whose miss="" covers="" fix="$1" h where=""
    whose="$(ufw_whose "$4")"
    case $st in
        add*) miss="${st#add }"; covers=4; [[ $miss == 4 ]] && covers=6 ;;
        'same '*) covers="${st#same }" ;;
        'other '*)
            covers="${st#other }"; covers="${covers%% *}"
            [[ $st == *' add '* ]] && miss="${st##* add }"
            fix="$(ufw_half_spec "$want" "$covers")" || fix="$want" ;;
    esac
    if [[ -n $covers ]] && h="$(ufw_half_spec "$3" "$covers")"; then rule="${h}${4:+ # $4}"; fi
    case $st in
        same)
            note "${whose} left as it is: ${rule}"
            return 0 ;;
        'same '*)
            h=4; [[ $covers == 4 ]] && h=6
            note "${whose} left as it is, for IPv${covers} only: ${rule}. IPv${h} has the firewall step's own rule"
            return 0 ;;
        add*)
            note "${whose} left as it is, but it covers IPv${covers} only: ${rule}. For IPv${miss}, the firewall step adds the rule the answers ask for: $(ufw_half_spec "$want" "$miss")"
            return 0 ;;
        unseen) where=", not in ${UFW_DIR}/user.rules or user6.rules" ;;
    esac
    warn "the answers ask for '${want}', but ${whose} is in its place${where:+${where} (its IP versions are unknown),} and stays: ${rule}"
    note "not applied: ${want} (${whose} is in its place${where}: ${rule})"
    [[ -z $miss ]] || note "for IPv${miss}, the firewall step adds the rule the answers ask for: $(ufw_half_spec "$want" "$miss")"
    todo "UFW: the answers ask for '${want}', but ${whose} is in its place: ${rule}. server-prep never changes it. To apply the answers, run (it replaces that rule): sudo ufw ${fix} comment '${wc}'"
    return 1
}

# ufw_held_refuses WANT WANT_COMMENT SPEC STATE: WANT, a wanted SSH rule (ufw_ssh_opening), is not applied
# because SPEC, a rule the firewall step does not manage with its key (ufw_held_rules), holds it with
# another action (STATE, ufw_held_state: other..., or unseen), and that rule is a deny or reject in at
# least one IP version: once UFW is on, it refuses there the new SSH logins WANT would let in, as a rule
# of ufw_shadowed does. "deny 822/tcp" where the answers ask for "limit 822/tcp", "deny from 192.168.1.50
# to any port 822 proto tcp" where ADMIN_IPS=192.168.1.50, "deny 22/tcp" where a move of the SSH port from
# 22 asks for the temporary rule of 22, "deny 443/tcp" where a move from 443 without SSH sources asks for
# "allow 443/tcp" (https) in its place. An allow where the answers ask for limit, or a limit where they
# ask for allow, lets them in: false. Per IP version from the rule files (ufw_want_halves); when they
# cannot tell (not read, unseen, or no rule the step does not manage there), by SPEC's action.
ufw_held_refuses() {
    local halves v a ours cm seen=0
    ufw_ssh_opening "$1" "$2" || return 1
    case $4 in other*|unseen) ;; *) return 1 ;; esac
    if [[ $4 != unseen ]] && halves="$(ufw_want_halves "$1")"; then
        while read -r v a ours cm; do
            [[ $ours -eq 0 && $a != - ]] || continue
            seen=1
            [[ $a == deny || $a == reject ]] && return 0
        done <<<"$halves"
        [[ $seen -eq 1 ]] && return 1
    fi
    case "$(ufw_rule_action "$3")" in deny|reject) return 0 ;; esac
    return 1
}

# ufw_port_holds PORTS PORT: PORTS, the destination port field of a rule in ufw's files (any, 822,
# 800:900, or a list such as 22,800:900), holds PORT
ufw_port_holds() {
    local e lo hi
    local -a list=()
    [[ $1 == any ]] && return 0
    IFS=, read -ra list <<<"$1"
    for e in "${list[@]}"; do
        lo="${e%%:*}"; hi="${e##*:}"
        [[ $lo =~ ^[0-9]+$ && $hi =~ ^[0-9]+$ ]] || continue
        (( 10#$lo <= 10#$2 && 10#$2 <= 10#$hi )) && return 0
    done
    return 1
}

# ufw_sport_meets PORTS: a deny or reject rule with the source port field PORTS (as for ufw_port_holds)
# can meet an admin's SSH packet: any, or a port, range or list that reaches the ports a client picks for
# its side of a connection (Linux 32768-60999, Windows and macOS 49152-65535: from 32768 on). Even a
# range that holds a part of them refuses some logins, and a warning is safer than a lockout.
ufw_sport_meets() {
    local e hi
    local -a list=()
    [[ $1 == any ]] && return 0
    IFS=, read -ra list <<<"$1"
    for e in "${list[@]}"; do
        hi="${e##*:}"
        [[ $hi =~ ^[0-9]+$ ]] && (( 10#$hi >= 32768 )) && return 0
    done
    return 1
}

UFW_NIBBLES=(0000 0001 0010 0011 0100 0101 0110 0111 1000 1001 1010 1011 1100 1101 1110 1111)
UFW_NB_V=0; UFW_NB_BITS=""; UFW_NB_LEN=0   # ufw_net_bits
UFW_NT=""                                  # ufw_net_text

# ufw_net_bits NET: NET, an address or network (ADDR/LEN) as ufw writes it in its files, in UFW_NB_V (4
# or 6), UFW_NB_BITS (every bit of its address, 32 or 128 of them, as 0 and 1) and UFW_NB_LEN (its prefix
# length, 32 or 128 for an address). Bash alone: a rule file can hold thousands of addresses (a block
# list), each compared with the wanted SSH sources, and a Python process for each comparison made a
# firewall run take minutes. False for any other form (a netmask, an IPv6 address that ends in IPv4
# numbers, a name): the callers then ask Python's ipaddress module.
ufw_net_bits() {
    local a="${1%%/*}" n max o h v b="" k quad='^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$'
    local -a g=() t=()
    if [[ $a =~ $quad ]]; then
        max=32
        for o in "${BASH_REMATCH[@]:1}"; do
            (( o <= 255 )) || return 1
            b+="${UFW_NIBBLES[o >> 4]}${UFW_NIBBLES[o & 15]}"
        done
        UFW_NB_V=4
    elif [[ $a == *:* && $a =~ ^[0-9A-Fa-f:]+$ && $a != *[!:]: && $a != :[!:]* ]]; then
        max=128
        if [[ $a == *::* ]]; then
            [[ $a != *::*::* ]] || return 1
            IFS=: read -ra g <<<"${a%%::*}"
            IFS=: read -ra t <<<"${a#*::}"
            k=$(( 8 - ${#g[@]} - ${#t[@]} ))
            (( k >= 1 )) || return 1
            while (( k-- > 0 )); do g+=(0); done
            g+=("${t[@]}")
        else
            IFS=: read -ra g <<<"$a"
        fi
        (( ${#g[@]} == 8 )) || return 1
        for h in "${g[@]}"; do
            [[ $h =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
            v=$(( 16#$h ))
            b+="${UFW_NIBBLES[v >> 12]}${UFW_NIBBLES[v >> 8 & 15]}${UFW_NIBBLES[v >> 4 & 15]}${UFW_NIBBLES[v & 15]}"
        done
        UFW_NB_V=6
    else
        return 1
    fi
    n=$max
    if [[ $1 == */* ]]; then
        n="${1#*/}"
        [[ $n =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( n <= max )) || return 1
    fi
    UFW_NB_BITS="$b"; UFW_NB_LEN=$n
}

# ufw_net_text VERSION BITS LEN: in UFW_NT, the network of ufw_net_bits' fields as Python's ipaddress
# writes it: the bits after LEN set to 0, no /32 or /128, an IPv6 address in its short form (the first
# longest run of two or more 0 groups as "::")
ufw_net_text() {
    local max=32 b z h i run=0 start=0 best=-1 blen=1 IFS=:
    local -a g=()
    [[ $1 == 6 ]] && max=128
    printf -v z '%*s' $(( max - $3 )) ''
    b="${2:0:$3}${z// /0}"
    if [[ $1 == 4 ]]; then
        printf -v UFW_NT '%d.%d.%d.%d' "$(( 2#${b:0:8} ))" "$(( 2#${b:8:8} ))" "$(( 2#${b:16:8} ))" "$(( 2#${b:24:8} ))"
    else
        for (( i = 0; i < 8; i++ )); do
            printf -v h '%x' "$(( 2#${b:i * 16:16} ))"
            g+=("$h")
            if [[ $h == 0 ]]; then
                (( run++ == 0 )) && start=$i
                (( run > blen )) && { best=$start; blen=$run; }
            else
                run=0
            fi
        done
        if (( best >= 0 )); then
            UFW_NT="${g[*]:0:best}::${g[*]:best + blen}"
        else
            UFW_NT="${g[*]}"
        fi
    fi
    (( $3 == max )) || UFW_NT+="/$3"
}

UFW_MEET=""   # ufw_net_meet

# ufw_net_holds NET ADDR: NET, an address or network of a rule as ufw writes it in its files (its source,
# or its destination for ufw_dst_counts), holds ADDR, the source of a wanted rule or one of the server's
# addresses (an address or network of the same IP version, 0.0.0.0/0 or ::/0 for any): NET is any, or a
# network that holds ADDR. In Bash (ufw_net_bits), or for a form it does not read, with Python's
# ipaddress module (ufw is a Python program, so python3 is there, as for ufw_addr). False when neither can
# read them.
ufw_net_holds() {
    local v b n
    [[ $1 == 0.0.0.0/0 || $1 == ::/0 ]] && return 0
    [[ $2 == 0.0.0.0/0 || $2 == ::/0 ]] && return 1
    if ufw_net_bits "$1"; then
        v="$UFW_NB_V"; b="$UFW_NB_BITS"; n="$UFW_NB_LEN"
        if ufw_net_bits "$2"; then
            [[ $v == "$UFW_NB_V" ]] && (( n <= UFW_NB_LEN )) && [[ ${b:0:n} == "${UFW_NB_BITS:0:n}" ]]
            return
        fi
    fi
    python3 -I -c 'import ipaddress, sys
n, a = (ipaddress.ip_network(x, strict=False) for x in sys.argv[1:3])
sys.exit(0 if a.version == n.version and a.subnet_of(n) else 1)' "$1" "$2" 2>/dev/null
}

# ufw_net_meet A B: in UFW_MEET, the addresses that A and B, two sources as ufw writes them in its files
# (0.0.0.0/0 or ::/0 for any), have in common, as Python's ipaddress writes them (ufw_net_text): the
# smaller one, since two networks are disjoint or one holds the other. In Bash, or with Python for a
# form ufw_net_bits does not read. A global, so the callers need no subshell. False when they have none,
# are of two IP versions, or cannot be read.
ufw_net_meet() {
    local v b n m
    UFW_MEET=""
    if ufw_net_bits "$1"; then
        v="$UFW_NB_V"; b="$UFW_NB_BITS"; n="$UFW_NB_LEN"
        if ufw_net_bits "$2"; then
            [[ $v == "$UFW_NB_V" ]] || return 1
            m=$(( n < UFW_NB_LEN ? n : UFW_NB_LEN ))
            [[ ${b:0:m} == "${UFW_NB_BITS:0:m}" ]] || return 1
            (( n >= UFW_NB_LEN )) || { b="$UFW_NB_BITS"; n="$UFW_NB_LEN"; }
            ufw_net_text "$v" "$b" "$n"
            UFW_MEET="$UFW_NT"
            return 0
        fi
    fi
    UFW_MEET="$(python3 -I -c 'import ipaddress, sys
a, b = (ipaddress.ip_network(x, strict=False) for x in sys.argv[1:3])
if a.version != b.version or not a.overlaps(b):
    sys.exit(1)
n = a if a.prefixlen >= b.prefixlen else b
print(n.network_address if n.prefixlen == n.max_prefixlen else n)' "$1" "$2" 2>/dev/null)" && [[ -n $UFW_MEET ]]
}

UFW_OWN_ADDRS=""    # the server's own addresses (ufw_read_own_addrs), spaces between them
UFW_OWN_IFACES=""   # the interfaces that hold them, each once, spaces between them

# ufw_read_own_addrs: the server's own addresses in UFW_OWN_ADDRS, and the interfaces that hold them in
# UFW_OWN_IFACES, from `ip -o addr show` (field 2 is the interface, field 3 inet or inet6, field 4 the
# address with its prefix), loopback left out: ufw's before.rules accept loopback before any rule of the
# operator. Both empty when `ip` gives none.
ufw_read_own_addrs() {
    local ifc fam addr
    UFW_OWN_ADDRS=""; UFW_OWN_IFACES=""
    while read -r _ ifc fam addr _; do
        [[ $fam == inet || $fam == inet6 ]] || continue
        addr="${addr%%/*}"
        [[ $addr == 127.* || $addr == ::1 ]] && continue
        UFW_OWN_ADDRS+="${UFW_OWN_ADDRS:+ }$addr"
        ifc="${ifc%%@*}"
        [[ " $UFW_OWN_IFACES " == *" $ifc "* ]] || UFW_OWN_IFACES+="${UFW_OWN_IFACES:+ }$ifc"
    done < <(ip -o addr show 2>/dev/null)
    return 0
}

# ufw_dst_counts DST: a deny or reject rule to DST, the destination of a rule in ufw's files, can meet an
# admin's SSH packet: DST is any, or holds one of the server's own addresses (UFW_OWN_ADDRS, IPv4 or IPv6
# like DST: ufw_net_holds), or those are unknown (a warning is safer than a lockout). ufw checks incoming
# packets to the server's addresses, broadcast and multicast against its input rules, so a rule to
# another address never meets one.
ufw_dst_counts() {
    local x
    [[ $1 == 0.0.0.0/0 || $1 == ::/0 || -z $UFW_OWN_ADDRS ]] && return 0
    for x in $UFW_OWN_ADDRS; do ufw_net_holds "$1" "$x" && return 0; done
    return 1
}

# ufw_iface_holds IFACE WANT_IFACE: a rule "in on IFACE" (- for none) meets every packet that comes in on
# WANT_IFACE (- for any interface): no interface, the same one, or a name that ends with "+", which
# iptables reads as every interface whose name starts with what comes before it: "tailscale+" holds
# tailscale0, and "+" every interface. ufw takes such names as they are.
ufw_iface_holds() {
    [[ $1 == - || $1 == + || $1 == "$2" ]] && return 0
    [[ $1 == *+ && $2 != - && $2 == "${1%+}"* ]]
}

# ufw_iface_meets IFACE WANT_IFACE: a deny or reject rule "in on IFACE" (- for none) can meet an SSH
# packet that the wanted rule on WANT_IFACE (- for every interface) lets in: no interface, the wanted
# rule's or a "+" name that holds it (ufw_iface_holds), or for a wanted rule without one, an interface an
# admin can come in on. A rule "in on eth0" counts against it: the admin comes in on one interface, often
# that one, and a warning is safer than a lockout. Loopback (ufw's before.rules accept it first) and the
# bridges Docker names (docker0, docker_gwbridge, and br- with the first 12 hex digits of a network's ID:
# the containers) never count. Nor does br-+ (every br- interface), unless the server has a br- interface
# Docker does not name (UFW_OWN_IFACES, ufw_read_own_addrs) or its interfaces are unknown: a LAN bridge
# such as br-lan is an interface an admin comes in on, so a rule on it, or on br-+, counts. A rule on
# another interface than the wanted rule's never meets it.
ufw_iface_meets() {
    local i
    ufw_iface_holds "$1" "$2" && return 0
    [[ $2 == - ]] || return 1
    [[ $1 == lo || $1 == docker0 || $1 == docker_gwbridge || $1 =~ ^br-[0-9a-f]{12}$ ]] && return 1
    [[ $1 == br-+ && -n $UFW_OWN_IFACES ]] || return 0
    for i in $UFW_OWN_IFACES; do
        [[ $i == br-* && ! $i =~ ^br-[0-9a-f]{12}$ ]] && return 0
    done
    return 1
}

# ufw_want_src SRC IFACE VERSION: the sources a wanted SSH rule lets in: SRC, its source as ufw writes it
# (0.0.0.0/0 or ::/0 for any), but the tailnet's range for the tailnet rule (in on tailscale0, from any):
# Tailscale gives each device an address in 100.64.0.0/10 (IPv4) and fd7a:115c:a1e0::/48 (IPv6). So a deny
# of that range refuses every tailnet SSH login, and a deny of a part of it only narrows the rule. A device
# behind a subnet router that keeps its own address (no SNAT) comes in on tailscale0 too: the cleanup does
# not wait for it, but warns when the delete of an old tailnet rule leaves it to a deny of the operator's
# (ufw_exceptions DEL iface: the rules the run deletes, UFW_DEL of ufw_cleanup_split).
ufw_want_src() {
    if [[ $2 == tailscale0 && ($1 == 0.0.0.0/0 || $1 == ::/0) ]]; then
        if [[ $3 == 6 ]]; then echo fd7a:115c:a1e0::/48; else echo 100.64.0.0/10; fi
    else
        printf '%s\n' "$1"
    fi
}

# ufw_ssh_comment COMMENT: COMMENT is one of the firewall step's SSH rules' (ssh*, server-prep-temp*),
# tagged or not
ufw_ssh_comment() { [[ ${1#"$UFW_TAG"} == ssh* ]] || ufw_temp_comment "$1"; }

# ufw_ssh_opening SPEC COMMENT: the wanted rule SPEC (UFW_WANT, with COMMENT) is an SSH opening the answers
# ask for: an SSH rule (ufw_ssh_comment), or the rule that took the place of the temporary rule of an old SSH
# port (UFW_WANT_SWAP: "allow 443/tcp", comment https, where SSH moves from 443 without SSH sources). That
# one lets SSH in on the old port until the move is done, whatever its comment: a deny that refuses it there
# refuses SSH, as for the temporary rule it replaced.
ufw_ssh_opening() { ufw_ssh_comment "$2" || [[ -n ${UFW_WANT_SWAP["$1"]:-} ]]; }

# ufw_wanted_key SPEC: a wanted rule (UFW_WANT_KEYS) has the key of SPEC
ufw_wanted_key() {
    local key k
    key="$(ufw_rule_key "$1")"
    for k in "${UFW_WANT_KEYS[@]}"; do [[ $k == "$key" ]] && return 0; done
    return 1
}

UFW_WV=()      # ufw_want_vers
UFW_WTK=""     # ufw_want_tkey

# ufw_want_vers SRC: in UFW_WV, the IP versions a wanted rule whose source is SRC (UFW_F_SRC of
# ufw_spec_fields, - for any) applies to: its source's, or without one both (IPv4 alone when ufw applies
# no IPv6 rules: UFW_V6, ufw_tuples_now). False for an IPv6 source while ufw applies none.
ufw_want_vers() {
    UFW_WV=(4)
    if [[ $1 == - ]]; then
        [[ $UFW_V6 -eq 1 ]] && UFW_WV+=(6)
    elif [[ $1 == *:* ]]; then
        [[ $UFW_V6 -eq 1 ]] || return 1
        UFW_WV=(6)
    fi
    return 0
}

# ufw_want_tkey VERSION: in UFW_WTK, the fields that the rule with the key of the wanted rule in UFW_F_*
# (ufw_spec_fields) has in that IP version's file, where ufw keeps one rule per key: fields 3 and 5 to
# 14 of ufw_tuples (route, protocol, ports, addresses, direction, interfaces, app profiles), tabs between
# them, for ufw_is_tkey
ufw_want_tkey() {
    local any=0.0.0.0/0 src="$UFW_F_SRC" IFS=$'\t'
    local -a f=()
    [[ $1 == 6 ]] && any=::/0
    [[ $src == - ]] && src="$any"
    f=("$UFW_F_ROUTE" "$UFW_F_PROTO" "$UFW_F_PORT" "$any" any "$src" in "$UFW_F_IN" - - -)
    UFW_WTK="${f[*]}"
}

# ufw_is_tkey TKEY ROUTE PROTO DPORT DST SPORT SRC DIR IN OUT DAPP SAPP: the rule with these fields of
# ufw_tuples (3 and 5 to 14) is the rule with the key TKEY (ufw_want_tkey)
ufw_is_tkey() { local IFS=$'\t'; [[ "${*:2}" == "$1" ]]; }

UFW_K_ACT=""; UFW_K_RULE=""; UFW_K_COMMENT=""; UFW_K_OWNED=0   # ufw_key_rule

# ufw_key_rule SPEC VERSION: the rule with the key of SPEC, a wanted rule (a shape of ufw_spec_fields),
# in that IP version's rule file (UFW_TUPLES). Sets UFW_K_ACT (its action), UFW_K_RULE (as "ufw show
# added" prints it: ufw_tuple_command), UFW_K_COMMENT and UFW_K_OWNED (1 when the firewall step manages
# it: ufw_fw_owned), and UFW_F_* (ufw_spec_fields of SPEC). False when there is none.
ufw_key_rule() {
    local tk ver act route log proto dport dst sport tsrc dir tin tout dapp sapp c
    ufw_spec_fields "$1" || return 1
    ufw_want_tkey "$2"; tk="$UFW_WTK"
    while IFS=$'\t' read -r ver act route log proto dport dst sport tsrc dir tin tout dapp sapp c; do
        [[ $ver == "$2" ]] && ufw_is_tkey "$tk" "$route" "$proto" "$dport" "$dst" "$sport" "$tsrc" "$dir" "$tin" "$tout" "$dapp" "$sapp" || continue
        UFW_K_ACT="$act"; UFW_K_COMMENT="$c"; UFW_K_OWNED=0
        UFW_K_RULE="$(ufw_tuple_command "$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$tsrc" "$dir" "$tin" "$tout" "$dapp" "$sapp")"
        ufw_fw_owned "$UFW_K_RULE" "$c" && UFW_K_OWNED=1
        return 0
    done <<<"$UFW_TUPLES"
    return 1
}

# ufw_numbered: UFW_TUPLES, each line after its number in "ufw status numbered" and a tab: the IPv4
# rules, then the IPv6 ones, in file order, route and outgoing rules included (get_status in ufw's
# backend_iptables.py), the tuples of one app rule once (get_app_tuple in ufw: they show as one rule)
ufw_numbered() {
    local num=0 line app ver act route log proto dport dst sport src dir fin fout dapp sapp
    local -A apps=()
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        IFS=$'\t' read -r ver act route log proto dport dst sport src dir fin fout dapp sapp _ <<<"$line"
        if [[ $dapp == - && $sapp == - ]]; then
            num=$((num + 1))
        else
            app="$dapp $dst $sapp $src $dir $fin $fout"
            [[ $dapp == - ]] && app="$dport $dst $sapp $src $dir $fin $fout"
            [[ $sapp == - ]] && app="$dapp $dst $sport $src $dir $fin $fout"
            [[ -n ${apps[$app]:-} ]] || { apps[$app]=1; num=$((num + 1)); }
        fi
        printf '%s\t%s\n' "$num" "$line"
    done <<<"$UFW_TUPLES"
}

# ufw_tuple_command ACTION ROUTE LOG PROTO DPORT DST SPORT SRC DIR IN OUT DAPP SAPP: a rule of ufw_tuples
# (its fields 2 to 14) as "ufw show added" prints it, without "ufw" and the comment (get_command in ufw's
# parser.py): "deny from 192.168.1.0/24 to any port 822", "deny 822/tcp", "reject in on eth0 to any port
# 822 proto tcp". A rule for one IP version prints like a rule for both, as there. With "half" after the
# fields, the source stays in the words even when it is any, "from 0.0.0.0/0" or "from ::/0", as in the words
# that add the rule for that IP version alone (ufw_half_spec): ufw_tuple_named.
ufw_tuple_command() {
    local act="$1" route="$2" log="$3" proto="$4" dport="$5" dst="$6" sport="$7" src="$8" dir="$9"
    local fin="${10}" fout="${11}" dapp="${12}" sapp="${13}" half="${14:-}" r="" d loc port app
    [[ $route == route ]] && r="route "
    r+="$act"
    [[ $log == - ]] && log=""
    [[ $dapp == - ]] && dapp=""
    [[ $sapp == - ]] && sapp=""
    if [[ -z $half && ($dst == 0.0.0.0/0 || $dst == ::/0) && ($src == 0.0.0.0/0 || $src == ::/0) && $sport == any &&
        -z $sapp && $fin == - && $fout == - && $dport != any ]]; then
        [[ $dir == out ]] && r+=" out"
        [[ -n $log ]] && r+=" $log"
        if [[ $dapp == *' '* ]]; then
            r+=" '$dapp'"
        elif [[ -n $dapp ]]; then
            r+=" $dapp"
        else
            r+=" $dport"; [[ $proto == any ]] || r+="/$proto"
        fi
    else
        [[ $fin == - ]] || r+=" in on $fin"
        if [[ $fout != - ]]; then r+=" out on $fout"; elif [[ $dir == out ]]; then r+=" out"; fi
        [[ -n $log ]] && r+=" $log"
        for d in from to; do
            if [[ $d == from ]]; then loc="$src"; port="$sport"; app="$sapp"; else loc="$dst"; port="$dport"; app="$dapp"; fi
            if [[ $d != from || -z $half ]]; then
                [[ $loc == 0.0.0.0/0 || $loc == ::/0 ]] && loc=any
                [[ $loc != any || $port != any || -n $app ]] || continue
            fi
            r+=" $d $loc"
            if [[ $app == *' '* ]]; then
                r+=" app '$app'"
            elif [[ -n $app ]]; then
                r+=" app $app"
            elif [[ $port != any ]]; then
                r+=" port $port"
            fi
        done
        [[ $r == *' to '* || $r == *' from '* || $fin != - || $fout != - ]] || r+=" to any"
        [[ $proto == any || -n $dapp || -n $sapp ]] || r+=" proto $proto"
    fi
    printf '%s\n' "$r"
}

# ufw_tuple_named VERSION ACTION ROUTE LOG PROTO DPORT DST SPORT SRC DIR IN OUT DAPP SAPP: a rule of
# ufw_tuples (its fields 1 to 14) as ufw_tuple_command prints it, for the messages. But a rule from any
# source to any destination in that IP version's file alone, while ufw applies IPv6 rules (the other file
# has no rule with these fields), in the words that add it for that IP version alone ("deny from ::/0 to
# any port 822", as ufw_half_spec and ufw_keep_held name such a rule): "ufw show added" prints it like a
# rule for both ("deny 822"), and a "sudo ufw delete deny 822" would also ask for a rule of the other IP
# version that is not there. Reads UFW_TUPLES (ufw_tuples_now).
ufw_tuple_named() {
    local v="$1" any=0.0.0.0/0 oany=::/0 o=6 ver act route log proto dport dst sport src dir fin fout dapp sapp
    shift
    [[ $v == 6 ]] && { any=::/0; oany=0.0.0.0/0; o=4; }
    if [[ $UFW_V6 -eq 1 && $6 == "$any" && $8 == "$any" ]]; then
        while IFS=$'\t' read -r ver act route log proto dport dst sport src dir fin fout dapp sapp _; do
            [[ $ver == "$o" && $act == "$1" && $route == "$2" && $log == "$3" && $proto == "$4" && $dport == "$5" &&
                $dst == "$oany" && $sport == "$7" && $src == "$oany" && $dir == "$9" && $fin == "${10}" &&
                $fout == "${11}" && $dapp == "${12}" && $sapp == "${13}" ]] || continue
            ufw_tuple_command "$@"   # a rule for both IP versions
            return 0
        done <<<"$UFW_TUPLES"
        ufw_tuple_command "$@" half
        return 0
    fi
    ufw_tuple_command "$@"
}

# ufw_shadowed: the wanted SSH rules (UFW_WANT, ufw_ssh_opening: comments ssh* and server-prep-temp*, and
# the rule that took the place of a temporary one) that a deny or reject rule the firewall step does not
# manage (ufw_fw_owned) refuses before them. ufw checks a packet against the rules of its IP version in
# file order, applies the first one that matches, and appends a new rule after every rule that is there.
# So the operator's "deny from 192.168.1.0/24 to any port 822", added after server-prep's old SSH rule,
# refuses the admin 192.168.1.50 once that rule is deleted, though it has another key than the new rule
# (ufw_held_rules sees the same key only). In each IP version the wanted rule applies to (ufw_want_vers),
# the rules are read in order up to the rule with the wanted key in that version's file (ufw_want_tkey;
# to the end when there is none yet: the add appends it). Only incoming rules count ("in", not a route
# rule: SSH goes to the server itself), with protocol tcp or any, and destination port any or a port,
# range or list that holds the SSH port.
#   - An allow or limit rule that lets every wanted source in first (ufw_want_src: the tailnet's range
#     for the tailnet rule), from any source port, to any destination, with no interface or one that
#     holds the wanted rule's (ufw_iface_holds), ends the search: the packet is in before any later deny.
#     Except a rule of earlier answers (a rule the step manages that no wanted rule shares a key with):
#     the cleanup deletes it.
#   - A deny or reject rule refuses the wanted rule when its source holds every wanted source
#     (ufw_net_holds): any, or a network that holds the address or network. A network inside the wanted
#     source (a deny of a guest network where SSH is open to everyone, rate-limited) only narrows the
#     wanted rule, as the operator meant (but see ufw_exceptions). Its source port can be a client's
#     (ufw_sport_meets), its destination is any or one of the server's own addresses (ufw_dst_counts),
#     and its interface one an admin can come in on (ufw_iface_meets).
#   - So do two or more such rules whose networks inside the wanted source refuse every wanted source
#     together ("deny from 192.168.1.0/25" and "deny from 192.168.1.128/25" where ADMIN_IPS=192.168.1.0/24):
#     each address meets one of them first, not an allow or limit rule that lets a part in (with the
#     conditions above: ufw_parts_refuse). Then the first of them counts: it refuses a part, and the SSH
#     rule put above it comes before all of them. Also when a deny of every wanted source comes after them:
#     an SSH rule put above that one would still come after them.
#   - When the operator's rule with the wanted key is a deny or reject in that IP version, ufw_keep_held
#     and ufw_held_refuses report it already: nothing here. One with another action that lets SSH in (an
#     allow where the answers ask for limit, or the reverse: ufw_keep_held's to-do replaces it where it
#     stands) still comes after such a rule, which refuses SSH first: it counts, and the to-do moves that
#     rule of the operator's above it as it is.
# Prints "WANT_SPEC<tab>WANT_COMMENT<tab>VERSION<tab>NUMBER<tab>RULE<tab>COMMENT" for the first such rule
# in each IP version, RULE as "ufw show added" prints it, or in the words that add it for that IP version
# alone when it covers that one only (ufw_tuple_named), NUMBER its number in "ufw status numbered"
# (ufw_numbered). Reads UFW_TUPLES (ufw_tuples_now): nothing when the files could not be
# read (a dry run without root, whose "ufw show added" fails too).
ufw_shadowed() {
    local w spec wc wport wproto win fsrc v any tk wsrc numbered cmd first firstc nd stop part rel cmpok
    local num ver act route log proto dport dst sport src dir fin fout dapp sapp c
    local -a vers=() parts=() firstf=()
    [[ $UFW_TUPLES_OK -eq 1 ]] || return 0
    ufw_read_own_addrs
    numbered="$(ufw_numbered)"
    for w in "${UFW_WANT[@]}"; do
        spec="${w%%$'\t'*}"; wc="${w#*$'\t'}"
        ufw_ssh_opening "$spec" "$wc" && ufw_spec_fields "$spec" && [[ $UFW_F_ROUTE == - ]] && ufw_want_vers "$UFW_F_SRC" || continue
        wport="$UFW_F_PORT"; wproto="$UFW_F_PROTO"; win="$UFW_F_IN"; fsrc="$UFW_F_SRC"
        vers=("${UFW_WV[@]}")
        for v in "${vers[@]}"; do
            any=0.0.0.0/0; [[ $v == 6 ]] && any=::/0
            ufw_want_tkey "$v"; tk="$UFW_WTK"   # UFW_F_* stay SPEC's: ufw_key_rule below reads SPEC again
            wsrc="$any"; [[ $fsrc == - ]] || wsrc="$fsrc"
            wsrc="$(ufw_want_src "$wsrc" "$win" "$v")"
            parts=(); nd=0; stop=0; cmpok=0
            if ufw_net_bits "$wsrc"; then
                UFW_CMP_V="$UFW_NB_V"; UFW_CMP_BITS="$UFW_NB_BITS"; UFW_CMP_LEN="$UFW_NB_LEN"; cmpok=1
            fi
            while IFS=$'\t' read -r num ver act route log proto dport dst sport src dir fin fout dapp sapp c; do
                [[ $ver == "$v" && $dir == in && $route == - && $fout == - ]] || continue
                # the rule with the wanted key: the rules after it come too late
                ufw_is_tkey "$tk" "$route" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp" && break
                [[ $proto == any || $proto == "$wproto" ]] && ufw_port_holds "$dport" "$wport" || continue
                if [[ $act == allow || $act == limit ]]; then
                    [[ $sport == any && $dst == "$any" ]] && ufw_iface_holds "$fin" "$win" || continue
                else
                    ufw_sport_meets "$sport" && ufw_iface_meets "$fin" "$win" && ufw_dst_counts "$dst" || continue
                fi
                # 0: the source holds every wanted source, 2: it lies inside them (a part), 1: neither
                rel=3
                [[ $cmpok -eq 0 ]] || { ufw_net_cmp "$src" && rel=0 || rel=$?; }
                [[ $rel -ne 3 ]] || { ufw_net_holds "$src" "$wsrc" && rel=0 || rel=1; }
                [[ $rel -ne 1 ]] || continue
                part="$UFW_NB_BITS $UFW_NB_LEN"
                if [[ -n $c ]]; then   # without a comment, no rule the step manages (ufw_fw_comment)
                    cmd="$(ufw_tuple_command "$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp")"
                    if [[ $act == allow || $act == limit ]]; then
                        ufw_fw_owned "$cmd" "$c" && ! ufw_wanted_key "$cmd" && continue   # a rule of earlier answers
                    else
                        ufw_fw_owned "$cmd" "$c" && continue
                    fi
                fi
                if [[ $act == allow || $act == limit ]]; then
                    [[ $rel -ne 0 ]] || break   # every wanted source is in
                    parts+=("A $part")
                    continue
                fi
                if [[ $rel -eq 0 ]]; then
                    # denies of parts before it that already refuse every wanted source together: the first
                    # of them stays the rule to name (an SSH rule put above this one would still come after them)
                    [[ $nd -ge 2 ]] && ufw_parts_refuse "${UFW_CMP_BITS:0:UFW_CMP_LEN}" "$UFW_CMP_LEN" "${parts[@]}" && break
                    stop=1
                else
                    parts+=("D $part"); nd=$((nd + 1))
                    [[ $nd -eq 1 ]] || continue
                fi
                first="$num"; firstc="$c"
                firstf=("$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp")
                [[ $stop -eq 0 ]] || break
            done <<<"$numbered"
            if [[ $stop -eq 0 ]]; then
                [[ $nd -ge 2 ]] && ufw_net_bits "$wsrc" && ufw_parts_refuse "${UFW_NB_BITS:0:UFW_NB_LEN}" "$UFW_NB_LEN" "${parts[@]}" || continue
            fi
            # the operator's deny or reject rule with the wanted key: ufw_keep_held and ufw_held_refuses say so
            ufw_key_rule "$spec" "$v" && [[ $UFW_K_OWNED -eq 0 && ( $UFW_K_ACT == deny || $UFW_K_ACT == reject ) ]] && continue
            cmd="$(ufw_tuple_named "$v" "${firstf[@]}")"
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$spec" "$wc" "$v" "$first" "$cmd" "$firstc"
        done
    done
    return 0
}

UFW_CMP_V=""; UFW_CMP_BITS=""; UFW_CMP_LEN=0   # ufw_net_cmp

# ufw_net_cmp NET: NET, an address or network as ufw writes it in its files, against the network in
# UFW_CMP_V, UFW_CMP_BITS and UFW_CMP_LEN (ufw_net_bits' fields of the wanted sources, set once for many
# rules): 0 when NET holds it, 2 when NET lies inside it (UFW_NB_* then hold NET's fields), 1 when they have
# no address in common (or are of two IP versions), 3 when ufw_net_bits cannot read NET (the caller then
# asks ufw_net_holds). Bash alone: one read of NET for each rule of a block list.
ufw_net_cmp() {
    ufw_net_bits "$1" || return 3
    [[ $UFW_NB_V == "$UFW_CMP_V" ]] || return 1
    if (( UFW_NB_LEN <= UFW_CMP_LEN )); then
        [[ ${UFW_NB_BITS:0:UFW_NB_LEN} == "${UFW_CMP_BITS:0:UFW_NB_LEN}" ]] && return 0
    elif [[ ${UFW_NB_BITS:0:UFW_CMP_LEN} == "${UFW_CMP_BITS:0:UFW_CMP_LEN}" ]]; then
        return 2
    fi
    return 1
}

# ufw_parts_refuse BITS LEN PART...: every address of the network whose first LEN bits are BITS (as
# ufw_net_bits writes them) meets a deny or reject rule first. PARTS are rules before the wanted SSH rule,
# in file order, each "A BITS LEN" (an allow or limit rule that lets that network in) or "D BITS LEN" (a
# deny or reject rule that refuses it), each network inside the one checked or that one. The first part
# that meets the network decides when it holds it; one inside it splits it in two halves, which the parts
# that meet the network decide the same way, in their order. No part meets it: false (the wanted rule,
# after them, lets it in). Bash alone, like ufw_net_bits.
ufw_parts_refuse() {
    local b="$1" n="$2" p t pb pn hit=0
    local -a sub=()
    shift 2
    for p in "$@"; do
        t="${p%% *}"; pb="${p#* }"; pn="${pb#* }"; pb="${pb%% *}"
        if (( pn <= n )); then
            [[ ${pb:0:pn} == "${b:0:pn}" ]] || continue
            [[ $hit -eq 1 ]] || { [[ $t == D ]]; return; }
        else
            [[ ${pb:0:n} == "$b" ]] || continue
        fi
        hit=1; sub+=("$p")
    done
    # the first part that meets the network lies inside it (pn > n): its halves have n + 1 bits
    [[ $hit -eq 1 ]] || return 1
    ufw_parts_refuse "${b}0" $((n + 1)) "${sub[@]}" && ufw_parts_refuse "${b}1" $((n + 1)) "${sub[@]}"
}

UFW_STAYS_OFF=0   # 1 when step_firewall leaves UFW off (a rule of ufw_shadowed or ufw_held_refuses would refuse SSH logins)

# ufw_number_where NUMBER [todo]: where the operator finds the number of a rule, for the warnings, and with
# "todo" for the to-dos: "ufw status numbered" (after the firewall step: later steps can add rules). Or,
# when the step leaves UFW off (UFW_STAYS_OFF), the rule files: "ufw status numbered" then prints "Status:
# inactive" alone (get_status in ufw's backend_iptables.py), while "ufw insert" and "ufw delete" still work.
# Each rule there takes several lines, its "### tuple ###" line first: the grep that prints those lines
# numbers the rules as ufw does, but for an app rule with several tuples, which counts once (ufw_numbered).
ufw_number_where() {
    if [[ $UFW_STAYS_OFF -eq 1 ]]; then
        printf "number %s among the rules of %s, then of %s, in file order: sudo ufw status numbered lists none while UFW is off, and sudo grep -h '^### tuple ###' %s %s | cat -n numbers them (the lines of one app rule count as one)\n" \
            "$1" "$UFW_DIR/user.rules" "$UFW_DIR/user6.rules" "$UFW_DIR/user.rules" "$UFW_DIR/user6.rules"
    elif [[ ${2:-} == todo ]]; then
        printf 'number %s in sudo ufw status numbered after the firewall step: check it there\n' "$1"
    else
        printf 'number %s in sudo ufw status numbered\n' "$1"
    fi
}

UFW_INS=$'\x1f'     # around the number of a "sudo ufw insert" in a to-do queued by ufw_queue_insert_todo
UFW_ORDER=$'\x1e'   # where such a to-do says in which order to run the inserts (ufw_flush_insert_todos)
UFW_IT_TEXT=()      # the queued to-dos
UFW_IT_MAX=()       # for each, the highest number one of its inserts goes to

# ufw_quote TEXT: TEXT in single quotes for a command of a to-do, each ' in it written '\'' (a comment of
# the operator's can hold one: "bob's laptop")
ufw_quote() { local q="'\\''"; printf "'%s'\n" "${1//\'/$q}"; }

# ufw_mark_inserts COMMANDS: COMMANDS ("sudo ufw ..." or ufw's words without "sudo ufw", "; " or ", then "
# between them) with the number of each insert written between two UFW_INS, for ufw_queue_insert_todo
ufw_mark_inserts() {
    local s="$1" out="" re='(^|; sudo ufw |, then sudo ufw |^sudo ufw )insert ([0-9]+) '
    while [[ $s =~ $re ]]; do
        out+="${s%%"${BASH_REMATCH[0]}"*}${BASH_REMATCH[1]}insert ${UFW_INS}${BASH_REMATCH[2]}${UFW_INS} "
        s="${s#*"${BASH_REMATCH[0]}"}"
    done
    printf '%s\n' "${out}${s}"
}

# ufw_queue_insert_todo TEXT: a to-do of ufw_warn_shadowed, ufw_warn_exceptions or ufw_warn_iface_losses,
# kept until ufw_flush_insert_todos gives them all in one order. Each "sudo ufw insert" number in TEXT is
# written between two UFW_INS (ufw_mark_inserts): the number of the rule the insert goes above, as
# "ufw status numbered" shows it before any insert. UFW_ORDER marks where the to-do says in which order to
# run them.
ufw_queue_insert_todo() {
    local t="$1" max=0 re="${UFW_INS}([0-9]+)${UFW_INS}"
    while [[ $t =~ $re ]]; do
        (( BASH_REMATCH[1] > max )) && max="${BASH_REMATCH[1]}"
        t="${t#*"${BASH_REMATCH[0]}"}"
    done
    UFW_IT_TEXT+=("$1"); UFW_IT_MAX+=("$max")
}

# ufw_flush_insert_todos: the to-dos queued by ufw_queue_insert_todo (todo), from the highest insert number
# down, and empties the queue. An insert moves the rules from its number on down by one, and ufw numbers the
# IPv6 rules after the IPv4 ones: the SSH rule of a to-do of ufw_warn_shadowed (insert N, N its deny's
# number), run before the insert of a to-do of ufw_warn_exceptions at a higher number M, would leave M one
# too high, and that insert would land below the operator's deny just above M (a ban of one address
# there, which it then lets in). Each function alone gave its to-dos from the highest number down; the
# queue gives those of one run in one order, so it holds when one run gives both. Each number is the one
# the operator sees when they get there in the order given: one more for each insert before it, in that
# order, at a lower number (a to-do with inserts at several numbers can come between two others). Their
# deletes take rules after their own inserts by their words, so they move no number still to come. With
# two inserts or more, each to-do that has one says to run them in the order given.
ufw_flush_insert_todos() {
    local i j t out n k total=0 note="" re="${UFW_INS}([0-9]+)${UFW_INS}"
    local -a idx=() ran=()
    [[ ${#UFW_IT_TEXT[@]} -gt 0 ]] || return 0
    for t in "${UFW_IT_TEXT[@]}"; do
        while [[ $t =~ $re ]]; do total=$((total + 1)); t="${t#*"${BASH_REMATCH[0]}"}"; done
    done
    [[ $total -lt 2 ]] ||
        note=". Each sudo ufw insert moves the rules from its number on down by one: the to-dos give them from the highest number down, so run them in that order"
    mapfile -t idx < <(for i in "${!UFW_IT_TEXT[@]}"; do printf '%s %s\n' "${UFW_IT_MAX[i]}" "$i"; done | sort -k1,1nr -k2,2n | cut -d' ' -f2)
    for i in "${idx[@]}"; do
        t="${UFW_IT_TEXT[i]}"; out=""
        while [[ $t =~ $re ]]; do
            n="${BASH_REMATCH[1]}"; k=0
            for j in "${ran[@]}"; do (( j < n )) && k=$((k + 1)); done
            out+="${t%%"${BASH_REMATCH[0]}"*}$((n + k))"
            t="${t#*"${BASH_REMATCH[0]}"}"
            ran+=("$n")
        done
        out+="$t"
        if [[ $out == *"sudo ufw insert "* ]]; then out="${out//$UFW_ORDER/$note}"; else out="${out//$UFW_ORDER/}"; fi
        todo "$out"
    done
    UFW_IT_TEXT=(); UFW_IT_MAX=()
}

# ufw_warn_shadowed LINES: the lines of ufw_shadowed, for the operator: those answers are not applied in
# that IP version. A note for each, then for each rule that refuses them, a warning and a to-do with the
# commands that put the SSH rules above it, each for that IP version alone when it applies to both
# (ufw_half_spec), so they leave the other one as it is. One to-do per rule, so its number is named once:
# the rules they delete come after it, in the same IP version, so it keeps that number until the first
# insert, and each insert at that number puts one more SSH rule above it. When the rule with the wanted
# key in that IP version is the operator's (ufw_held_rules: the same action, or another one that lets SSH
# in), the commands move that rule as it is, its comment included (ufw_quote), so it stays theirs. But an
# insert moves every rule from its number on down by one, and ufw numbers the IPv6 rules after the IPv4
# ones: with two such rules in one IP version, the insert above the first one would leave the second one a
# number too high, and the SSH rule inserted there would land below it, past a deny of the operator's
# between them that narrows that SSH rule. So the to-dos are queued (ufw_queue_insert_todo), and
# ufw_flush_insert_todos gives them with those of ufw_warn_exceptions from the highest number down.
# server-prep never moves or changes these rules: they may be there on purpose.
ufw_warn_shadowed() {
    local line want wc v n rule c fix fc g whose
    local -a order=()
    local -A wants=() fixes=() count=() head=()
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        IFS=$'\t' read -r want wc v n rule c <<<"$line"
        g="$v $n"
        if [[ -z ${head[$g]:-} ]]; then
            order+=("$g"); head[$g]="${rule}${c:+ # $c}"$'\t'"$(ufw_whose "$c")"
        fi
        fix="$want"; fc="$wc"
        if ufw_key_rule "$want" "$v" && [[ $UFW_K_OWNED -eq 0 ]]; then
            fix="$UFW_K_RULE"; fc="$UFW_K_COMMENT"
        fi
        if [[ $UFW_V6 -eq 1 ]] && ufw_spec_fields "$fix" && [[ $UFW_F_SRC == - ]]; then
            fix="$(ufw_half_spec "$fix" "$v")" || fix="$want"
        fi
        IFS=$'\t' read -r rule whose <<<"${head[$g]}"
        note "not applied for IPv${v}: ${want} (${whose} comes first and refuses it: ${rule})"
        wants[$g]+="${wants[$g]:+ and }'${want}'"
        fixes[$g]+="${fixes[$g]:+; }sudo ufw delete ${fix}, then sudo ufw insert ${UFW_INS}${n}${UFW_INS} ${fix}${fc:+ comment $(ufw_quote "$fc")}"
        count[$g]=$(( ${count[$g]:-0} + 1 ))
    done <<<"$1"
    [[ ${#order[@]} -gt 0 ]] || return 0
    mapfile -t order < <(printf '%s\n' "${order[@]}" | sort -k2,2nr)
    for g in "${order[@]}"; do
        v="${g%% *}"; n="${g#* }"
        IFS=$'\t' read -r rule whose <<<"${head[$g]}"
        if [[ ${count[$g]} -eq 1 ]]; then
            warn "the answers ask for ${wants[$g]}, but ${whose} comes first for IPv${v} and refuses it: ${rule} ($(ufw_number_where "$n"))"
            ufw_queue_insert_todo "UFW: the answers ask for ${wants[$g]}, but ${whose} comes first for IPv${v} and refuses it: ${rule}. ufw applies the first rule that matches and adds new rules at the end, and server-prep never changes your rules or their order${UFW_ORDER}. To apply the answers, delete or change that rule ($(ufw_number_where "$n" todo)), or put the SSH rule above it: ${fixes[$g]}"
        else
            warn "the answers ask for ${wants[$g]}, but ${whose} comes first for IPv${v} and refuses them: ${rule} ($(ufw_number_where "$n"))"
            ufw_queue_insert_todo "UFW: the answers ask for ${wants[$g]}, but ${whose} comes first for IPv${v} and refuses them: ${rule}. ufw applies the first rule that matches and adds new rules at the end, and server-prep never changes your rules or their order${UFW_ORDER}. To apply the answers, delete or change that rule ($(ufw_number_where "$n" todo)), or put the SSH rules above it: ${fixes[$g]}"
        fi
    done
}

declare -gA UFW_DEC=()                         # ufw_dec_add: the parts one search of ufw_exceptions has decided
UFW_DEC_LENS=" "; UFW_DEC_ALL=(); UFW_DEC_SLOW=0

# ufw_dec_reset, ufw_dec_add NET, ufw_dec_holds NET: the parts one search of ufw_exceptions has decided (an
# allow lets them in first, or a deny refuses them first), and whether one of them holds NET. Each part
# ufw_net_bits reads is a key of UFW_DEC (its IP version and the bits of its prefix), so the check looks up
# NET's prefix at each length the parts have (UFW_DEC_LENS) instead of comparing NET with every part: a
# block list of thousands of denies stays one pass (a comparison with each part made 3000 denies take over
# 15 minutes). A form ufw_net_bits does not read goes to ufw_net_holds, part by part (UFW_DEC_ALL).
ufw_dec_reset() { UFW_DEC=(); UFW_DEC_LENS=" "; UFW_DEC_ALL=(); UFW_DEC_SLOW=0; }
ufw_dec_add() {
    UFW_DEC_ALL+=("$1")
    if ufw_net_bits "$1"; then
        UFW_DEC["$UFW_NB_V:${UFW_NB_BITS:0:UFW_NB_LEN}"]=1
        [[ $UFW_DEC_LENS == *" $UFW_NB_LEN "* ]] || UFW_DEC_LENS+="$UFW_NB_LEN "
    else
        UFW_DEC_SLOW=1
    fi
}
ufw_dec_holds() {
    local l
    if ufw_net_bits "$1"; then
        for l in $UFW_DEC_LENS; do
            (( l <= UFW_NB_LEN )) && [[ -n ${UFW_DEC["$UFW_NB_V:${UFW_NB_BITS:0:l}"]:-} ]] && return 0
        done
        [[ $UFW_DEC_SLOW -eq 1 ]] || return 1
    fi
    for l in "${UFW_DEC_ALL[@]}"; do ufw_net_holds "$l" "$1" && return 0; done
    return 1
}

# ufw_exceptions STALE: the rules of earlier answers (STALE: "SPEC<tab>COMMENT" lines of ufw_stale_rules)
# whose delete would refuse SSH sources the answers let in. A deny or reject rule the firewall step does
# not manage can refuse a part of what a wanted SSH rule lets in, and come before it: ufw_shadowed takes
# that as a narrowing the operator meant. But when a rule of earlier answers that lets the SSH port in comes
# before that deny, it is the deny's exception: the operator's "deny from 192.168.1.0/24 to any port 822"
# after server-prep's old "allow from 192.168.1.50 to any port 822 proto tcp", with answers that open SSH to
# everyone, refuses 192.168.1.50 once the old rule is gone. The same for an old EXTRA_PORTS rule whose port
# or range holds the SSH port ("allow 822/tcp", comment extra), with an admin network one part of which the
# deny refuses. In each IP version, for each incoming allow or limit rule of earlier answers (S) and each
# wanted SSH rule (W, ufw_ssh_opening) whose port S's port, range or list holds (ufw_port_holds), with W's
# protocol or any, the sources both let in (ufw_net_meet of what each lets in, ufw_want_src: the tailnet's
# range for a tailnet rule; on the interface of either) are followed through the rules in order, the rules
# of earlier answers left out, up to W's own rule (ufw_want_tkey):
#   - an allow or limit rule that lets them all in ends the search (they get in with S or without it),
#     one that lets a part in counts for that part (from any source port, to any destination, on an
#     interface that holds theirs: ufw_iface_holds);
#   - before S, a deny or reject rule that refuses them all ends it too (refused with S or without it),
#     one that refuses a part counts for that part (the same conditions);
#   - after S, each deny or reject rule (as in ufw_shadowed: source port, destination, interface, not the
#     step's) that refuses a part not counted yet is an exception of S's, and that part then counts: so one
#     run names every such rule, each for the part it refuses first. One that refuses every source W lets
#     in is ufw_shadowed's instead, and ends the search.
# The parts that count are kept by ufw_dec_add, so a block list of thousands of denies is read once.
# Prints, once for each refused part and rule,
# "STALE_SPEC<tab>STALE_COMMENT<tab>WANT_SPEC<tab>VERSION<tab>NUMBER<tab>ADDRS<tab>PORT<tab>KEEP<tab>RULE<tab>COMMENT":
# NUMBER is RULE's number in "ufw status numbered", ADDRS the part it refuses, KEEP the ufw command (without
# "sudo ufw") that keeps ADDRS in with a rule of the operator above RULE: an insert at S's number of "allow
# from ADDRS to any port PORT proto PROTO" (on S's or W's interface when one has one: "allow in on IFACE
# from ..."). ufw keeps one rule per key in each IP version and skips an insert whose key it has ("Skipping
# inserting existing rule"), so when a rule of that IP version has the key of that allow, KEEP is:
#   - RULE itself ("deny from ADDRS to any port PORT proto tcp": it refuses ADDRS alone, on that port and
#     protocol): that allow alone, which ufw puts in RULE's place (ufw_keep_replaces) and which lets ADDRS
#     in where RULE refused them, as the insert would;
#   - a rule of earlier answers before RULE (S itself, when its words are that allow): that allow with a
#     comment without the tag, "kept: ssh admin": ufw keeps the rule in its place and changes its comment
#     (the same comment on "allow 822/tcp" or "allow 800:900/tcp" would keep the whole port open, so those
#     get the insert);
#   - a rule of earlier answers after RULE (an admin rule a deny made an exception of in an earlier run): its
#     delete, then the insert;
#   - a rule that is not one of earlier answers, after RULE: its delete, then the insert of that rule as it
#     is, its comment included (ufw_quote), when it is an allow or limit (it then lets ADDRS in above RULE,
#     and stays the operator's), or of that allow in its place when it is a deny or reject.
# Reads UFW_TUPLES (ufw_tuples_now): nothing when the files could not be read.
# With "iface", the losses the cleanup does not wait for: above, the tailnet rule (in on tailscale0, from
# any) as S lets in the tailnet's range alone (ufw_want_src), so a deny of another network after it never
# holds the cleanup back, and never fails every re-run. Yet it lets in whatever comes in on tailscale0 from any
# address: a device behind a Tailscale subnet router that keeps its own LAN address (no SNAT), or a
# site-to-site link. So for such an S (one ufw_want_src narrows), the same search with all S lets in, and
# a part outside the tailnet's range (a part inside it is the exception above) prints the same fields,
# NUMBER the rule's number once the cleanup has deleted the rules of earlier answers, KEEP "insert NUMBER
# allow in on IFACE from ADDRS to any port PORT proto PROTO" (it keeps them in above that rule), or the
# forms above when a rule has that rule's key (a rule of earlier answers with it is gone by then: the
# insert). A deny of one address there bans that one device, as the operator meant: no loss to report.
# The run that deletes S warns of them once (ufw_warn_iface_losses), and the plan names them. Only an S
# that ufw_want_src narrows counts there: with none, nothing is read.
ufw_exceptions() {
    local stale="$1" mode="${2:-}" numbered w spec wc wport wproto win fsrc any tk wsrc xin xsrc a keep seen at
    local snum sver sact sroute slog sproto sdport sdst ssport ssrc sdir sfin sfout sdapp ssapp sc scmd tnet n2 g
    local num ver act route log proto dport dst sport src dir fin fout dapp sapp c cmd narrowed=0 k knum kact klog kc kcmd
    local -a delnums=()
    local -A old=() oldc=() said=() keyed=()
    [[ $UFW_TUPLES_OK -eq 1 && -n $stale ]] || return 0
    while IFS=$'\t' read -r spec c; do
        [[ -n $spec ]] || continue
        old["${spec}"$'\t'"${c}"]=1; oldc["$c"]=1
        # iface: a tailnet rule (in on tailscale0, from any), which ufw_want_src narrows
        [[ " $spec " == *' in on tailscale0 '* && " $spec " != *' from '* ]] && narrowed=1
    done <<<"$stale"
    [[ $mode != iface || $narrowed -eq 1 ]] || return 0
    ufw_read_own_addrs
    numbered="$(ufw_numbered)"
    # the rules of the shape of the allow that keeps sources in, "[in on IFACE ]from ADDR to any port PORT proto
    # PROTO", by their key (one per key in each IP version); with iface, the numbers of the rules the cleanup
    # deletes
    while IFS=$'\t' read -r num ver act route log proto dport dst sport src dir fin fout dapp sapp c; do
        [[ -n $num ]] || continue
        if [[ $route == - && $dir == in && $fout == - && $dapp == - && $sapp == - && $sport == any && ( $dst == 0.0.0.0/0 || $dst == ::/0 ) ]]; then
            keyed["$ver $fin $src $dport $proto"]="$num"$'\t'"$act"$'\t'"$log"$'\t'"$c"
        fi
        [[ $mode == iface && -n $c && -n ${oldc["$c"]:-} ]] || continue   # a comment of a rule of earlier answers
        cmd="$(ufw_tuple_command "$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp")"
        [[ -n ${old["${cmd}"$'\t'"${c}"]:-} && " ${delnums[*]} " != *" $num "* ]] && delnums+=("$num")
    done <<<"$numbered"
    while IFS=$'\t' read -r snum sver sact sroute slog sproto sdport sdst ssport ssrc sdir sfin sfout sdapp ssapp sc; do
        [[ -n $snum && $sdir == in && $sroute == - && $sfout == - && $sdapp == - && $ssapp == - ]] || continue
        [[ $sact == allow || $sact == limit ]] || continue
        [[ -n $sc && -n ${oldc["$sc"]:-} ]] || continue
        scmd="$(ufw_tuple_command "$sact" "$sroute" "$slog" "$sproto" "$sdport" "$sdst" "$ssport" "$ssrc" "$sdir" "$sfin" "$sfout" "$sdapp" "$ssapp")"
        [[ -n ${old["${scmd}"$'\t'"${sc}"]:-} ]] || continue
        for w in "${UFW_WANT[@]}"; do
            spec="${w%%$'\t'*}"; wc="${w#*$'\t'}"
            ufw_ssh_opening "$spec" "$wc" && ufw_spec_fields "$spec" && [[ $UFW_F_ROUTE == - ]] || continue
            wport="$UFW_F_PORT"; wproto="$UFW_F_PROTO"; win="$UFW_F_IN"; fsrc="$UFW_F_SRC"
            ufw_port_holds "$sdport" "$wport" && [[ $sproto == "$wproto" || $sproto == any ]] || continue
            ufw_want_vers "$fsrc" && [[ " ${UFW_WV[*]} " == *" $sver "* ]] || continue
            [[ $sfin == - || $win == - || $sfin == "$win" ]] || continue
            xin="$sfin"; [[ $xin == - ]] && xin="$win"
            any=0.0.0.0/0; [[ $sver == 6 ]] && any=::/0
            ufw_want_tkey "$sver"; tk="$UFW_WTK"
            wsrc="$any"; [[ $fsrc == - ]] || wsrc="$fsrc"
            wsrc="$(ufw_want_src "$wsrc" "$win" "$sver")"
            tnet="$(ufw_want_src "$ssrc" "$sfin" "$sver")"
            if [[ $mode == iface ]]; then
                # an S that ufw_want_src narrows, with all it lets in; tnet: the part the exceptions cover
                [[ $tnet != "$ssrc" ]] || continue
                if ufw_net_meet "$tnet" "$wsrc"; then tnet="$UFW_MEET"; else tnet=""; fi
                ufw_net_meet "$ssrc" "$wsrc" || continue
            else
                ufw_net_meet "$tnet" "$wsrc" || continue
            fi
            xsrc="$UFW_MEET"
            seen=0; ufw_dec_reset
            while IFS=$'\t' read -r num ver act route log proto dport dst sport src dir fin fout dapp sapp c; do
                [[ $ver == "$sver" ]] || continue
                [[ $num == "$snum" ]] && { seen=1; continue; }
                [[ $dir == in && $route == - && $fout == - ]] || continue
                # W's own rule lets them all in
                ufw_is_tkey "$tk" "$route" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp" && break
                [[ $proto == any || $proto == "$wproto" ]] && ufw_port_holds "$dport" "$wport" || continue
                # a rule's words only when its comment is one of the step's (ufw_fw_comment): a rule of earlier
                # answers or one the step manages (ufw_fw_owned) has one, and a block list thousands of rules
                cmd=""
                if [[ $act == allow || $act == limit ]]; then
                    [[ $sport == any && $dst == "$any" ]] && ufw_iface_holds "$fin" "$xin" && ufw_net_meet "$src" "$xsrc" || continue
                    if [[ -n $c && -n ${oldc["$c"]:-} ]]; then
                        cmd="$(ufw_tuple_command "$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp")"
                        [[ -n ${old["${cmd}"$'\t'"${c}"]:-} ]] && continue   # the cleanup deletes it too
                    fi
                    ufw_net_holds "$src" "$xsrc" && break
                    ufw_dec_add "$src"
                    continue
                fi
                ufw_sport_meets "$sport" && ufw_iface_meets "$fin" "$xin" && ufw_dst_counts "$dst" && ufw_net_meet "$src" "$xsrc" || continue
                a="$UFW_MEET"
                if [[ -n $c ]] && ufw_fw_comment "${c#"$UFW_TAG"}"; then
                    cmd="$(ufw_tuple_command "$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp")"
                    ufw_fw_owned "$cmd" "$c" && continue   # a rule of earlier answers among them: the cleanup deletes it too
                fi
                if [[ $seen -eq 0 ]]; then
                    [[ $sport == any && $dst == "$any" ]] && ufw_iface_holds "$fin" "$xin" || continue
                    ufw_net_holds "$src" "$xsrc" && break
                    ufw_dec_add "$src"
                    continue
                fi
                ufw_net_holds "$src" "$wsrc" && break   # ufw_shadowed's
                ufw_dec_holds "$a" && continue
                # the part counts from here on: a later deny of it is no exception, one of another part is
                ufw_dec_add "$a"
                # iface: a part inside the tailnet's range is an exception, which holds the cleanup back; a deny
                # of one address bans that device
                if [[ $mode == iface ]]; then
                    [[ -n $tnet ]] && ufw_net_holds "$tnet" "$a" && continue
                    ufw_net_bits "$src" && (( UFW_NB_LEN == (UFW_NB_V == 4 ? 32 : 128) )) && continue
                fi
                [[ -z ${said["$sver $num $a"]:-} ]] || continue   # named for another rule of earlier answers
                said["$sver $num $a"]=1
                [[ -n $cmd ]] || cmd="$(ufw_tuple_command "$act" "$route" "$log" "$proto" "$dport" "$dst" "$sport" "$src" "$dir" "$fin" "$fout" "$dapp" "$sapp")"
                at="$snum"; n2="$num"
                if [[ $mode == iface ]]; then
                    for g in "${delnums[@]}"; do (( g < num )) && n2=$((n2 - 1)); done
                    at="$n2"
                fi
                keep="allow"
                [[ $xin == - ]] || keep+=" in on ${xin}"
                keep+=" from ${a} to any port ${wport} proto ${wproto}"
                k="${keyed["$sver $xin $a $wport $wproto"]:-}"
                if [[ -z $k ]]; then
                    keep="insert ${at} ${keep}"
                else
                    IFS=$'\t' read -r knum kact klog kc <<<"$k"
                    kcmd="$(ufw_tuple_command "$kact" - "$klog" "$wproto" "$wport" "$any" any "$a" in "$xin" - - -)"
                    if [[ $knum == "$num" ]]; then
                        :   # RULE with those words (it refuses a alone): the add replaces it in its place
                    elif [[ -n $kc && -n ${old["${kcmd}"$'\t'"${kc}"]:-} ]]; then
                        if [[ $mode == iface ]]; then
                            keep="insert ${at} ${keep}"   # the cleanup deletes it first
                        elif (( knum < num )); then
                            keep+=" comment 'kept: ${kc#"$UFW_TAG"}'"
                        else
                            keep="delete ${kcmd} comment '${kc}', then sudo ufw insert ${at} ${keep}"
                        fi
                    elif [[ $kact == allow || $kact == limit ]]; then
                        keep="delete ${kcmd}, then sudo ufw insert ${at} ${kcmd}${kc:+ comment $(ufw_quote "$kc")}"
                    else
                        keep="delete ${kcmd}, then sudo ufw insert ${at} ${keep}"
                    fi
                fi
                printf '%s\t' "$scmd" "$sc" "$spec" "$sver" "$n2" "$a" "$wport" "$keep" "$cmd"
                printf '%s\n' "$c"
            done <<<"$numbered"
        done
    done <<<"$numbered"
    return 0
}

UFW_LIST_MAX=5   # the most lines of ufw_exceptions the plan, the warnings and the to-dos name one by one

# ufw_exception_text LINES: the lines of ufw_exceptions in a few words each, "; " between them, for the
# plan and the notes: the first UFW_LIST_MAX, then how many more (a block list of the operator's after an
# old SSH rule can give thousands)
ufw_exception_text() {
    local s sc w v n a p keep rule c out="" i=0
    while IFS=$'\t' read -r s sc w v n a p keep rule c; do
        [[ -n $s ]] || continue
        i=$((i + 1))
        [[ $i -le $UFW_LIST_MAX ]] || continue
        out+="${out:+; }deleting ${s} would refuse new SSH logins from ${a} (IPv${v}), which the answers let in: ${rule}${c:+ # $c} comes next"
    done <<<"$1"
    [[ $i -le $UFW_LIST_MAX ]] || out+="; and $((i - UFW_LIST_MAX)) more like these"
    printf '%s\n' "$out"
}

# ufw_keep_replaces KEEP: KEEP, a command of ufw_exceptions that keeps sources in, is a rule with the key
# of the deny or reject rule that refuses them, which ufw puts in that rule's place: neither an insert, a
# delete (of a rule with the key of the insert after it) nor a rule of earlier answers with a new comment
ufw_keep_replaces() { [[ $1 != insert* && $1 != delete* && $1 != *" comment '"* ]]; }

# ufw_keep_words GROUP_KEEPS: how a to-do names the commands of ufw_exceptions that keep sources in above a
# deny or reject rule, or in its place (ufw_keep_replaces), "; " or ", then " between them. A delete comes
# before an insert that a rule with its key would make ufw skip: it says nothing of where the rule goes.
ufw_keep_words() {
    local k above=0 place=0 s="${1//, then sudo ufw /$'\n'sudo ufw }"
    local -a list=()
    mapfile -t list <<<"${s//; sudo ufw /$'\n'sudo ufw }"
    for k in "${list[@]}"; do
        k="${k#sudo ufw }"
        [[ $k == delete* ]] && continue
        if ufw_keep_replaces "$k"; then place=1; else above=1; fi
    done
    if [[ $place -eq 0 ]]; then
        echo "keep them in with a rule of your own above it"
    elif [[ $above -eq 0 ]]; then
        echo "keep them in with a rule of your own in its place (it refuses only them, and ufw replaces it with a rule of the same addresses, port and protocol)"
    else
        echo "keep them in with rules of your own above it and in its place"
    fi
}

# ufw_warn_exceptions LINES: the lines of ufw_exceptions, for the operator: a warning for each, and for
# each deny or reject rule they name, one to-do (its number named once) with the commands that keep
# those sources in (a rule of the operator's above it, or in its place: ufw_keep_words) or refuse them
# (delete the rules of earlier answers by hand). server-prep keeps the rules of earlier answers on the SSH
# ports meanwhile, and deletes the others (ufw_prune_rules, ufw_cleanup_split). An insert moves the rules from
# its number on down by one, and ufw numbers the IPv6 rules after the IPv4 ones: an IPv4 insert run first
# would put an IPv6 one out of IPv6's range ("Invalid position"). So the to-dos are queued
# (ufw_queue_insert_todo, from the highest number of a rule of earlier answers down: ufw_exceptions lists them
# from the lowest up), and ufw_flush_insert_todos gives them with those of ufw_warn_shadowed in one order.
# Only the first UFW_LIST_MAX deny or reject rules of that order get their warnings and a to-do; the lines of
# the rest go to the log, with one warning and one to-do that count them and give the deletes that refuse them
# all: a block list of thousands of denies after an old SSH rule would otherwise give thousands of each. A
# re-run names the next ones.
ufw_warn_exceptions() {
    local line s sc w v n a p keep rule c g whose del i nw=0 rest=0 all=""
    local -a order=() rows=()
    local -A addrs=() keeps=() dels=() head=() shown=()
    mapfile -t rows <<<"$1"
    for (( i = ${#rows[@]} - 1; i >= 0; i-- )); do
        [[ -n ${rows[i]} ]] || continue
        IFS=$'\t' read -r s sc w v n a p keep rule c <<<"${rows[i]}"
        g="$v $n"
        if [[ -z ${head[$g]:-} ]]; then
            order+=("$g"); head[$g]="${p}"$'\t'"$(ufw_whose "$c")"$'\t'"${rule}${c:+ # $c}"
            [[ ${#order[@]} -gt $UFW_LIST_MAX ]] || shown[$g]=1
        fi
        addrs[$g]+="${addrs[$g]:+, }${a}"
        keeps[$g]+="${keeps[$g]:+; }sudo ufw ${keep}"
        del="sudo ufw delete ${s} comment '${sc}'"
        [[ "; ${dels[$g]:-}; " == *"; ${del}; "* ]] || dels[$g]+="${dels[$g]:+; }${del}"
        [[ "; ${all}; " == *"; ${del}; "* ]] || all+="${all:+; }${del}"
    done
    for line in "${rows[@]}"; do
        [[ -n $line ]] || continue
        IFS=$'\t' read -r s sc w v n a p keep rule c <<<"$line"
        if [[ -z ${shown["$v $n"]:-} ]]; then
            nw=$((nw + 1))
            log "UFW: '${s}' lets ${a} in on port ${p} before ${rule}${c:+ # $c} (IPv${v}, number ${n}), which refuses them; to keep them in: sudo ufw ${keep}"
            continue
        fi
        warn "the UFW rule server-prep added for earlier answers '${s}' lets ${a} in on port ${p} before $(ufw_whose "$c"), which refuses them for IPv${v}: ${rule}${c:+ # $c} ($(ufw_number_where "$n")). The answers let them in too ('${w}'), but after that rule, so it stays: deleting it would refuse their new SSH logins"
    done
    [[ $nw -eq 0 ]] ||
        warn "and ${nw} more like these: rules of yours that refuse sources the UFW rules server-prep added for earlier answers let in first (each one in $LOG_FILE)"
    for g in "${order[@]}"; do
        if [[ -z ${shown[$g]:-} ]]; then rest=$((rest + 1)); continue; fi
        v="${g%% *}"; n="${g#* }"
        IFS=$'\t' read -r p whose rule <<<"${head[$g]}"
        ufw_queue_insert_todo "UFW: rules server-prep added for earlier answers let ${addrs[$g]} in on port ${p} before ${whose}, which refuses them for IPv${v}: ${rule}. The answers let them in too, but with a rule that comes after it, so server-prep keeps the rules of earlier answers on the SSH ports rather than refuse their new SSH logins. Re-run the firewall step after one of: $(ufw_keep_words "${keeps[$g]}"): $(ufw_mark_inserts "${keeps[$g]}"); refuse them: ${dels[$g]}; or delete or change that rule ($(ufw_number_where "$n" todo))${UFW_ORDER}"
    done
    [[ $rest -eq 0 ]] ||
        ufw_queue_insert_todo "UFW: ${rest} more rule(s) of yours refuse SSH sources that rules server-prep added for earlier answers let in before them, and that the answers let in too (each one in $LOG_FILE). A re-run of the firewall step names the next ones once the to-dos above are done. Or refuse them all: ${all}"
}

# ufw_iface_loss_text LINES: the lines of "ufw_exceptions DEL iface" in a few words each, "; " between
# them, for the plan: the first UFW_LIST_MAX, then how many more
ufw_iface_loss_text() {
    local s sc w v n a p keep rule c out="" i=0
    while IFS=$'\t' read -r s sc w v n a p keep rule c; do
        [[ -n $s ]] || continue
        i=$((i + 1))
        [[ $i -le $UFW_LIST_MAX ]] || continue
        ufw_spec_fields "$s"
        out+="${out:+; }deleting ${s} refuses new SSH logins that come in on ${UFW_F_IN} from ${a} (IPv${v}), which the answers let in: ${rule}${c:+ # $c} comes next"
    done <<<"$1"
    [[ $i -le $UFW_LIST_MAX ]] || out+="; and $((i - UFW_LIST_MAX)) more like these"
    printf '%s\n' "$out"
}

# ufw_warn_iface_losses LINES: the lines of "ufw_exceptions DEL iface" whose rule of earlier answers the
# run deletes (a dry run: would delete), for the operator, once: the next run no longer has that rule. A
# warning for each. In a real run, a to-do for each too, with the insert that keeps those sources in above
# the rule that now refuses them (or the rule that takes its place: ufw_keep_replaces), queued like those
# of ufw_warn_exceptions (ufw_queue_insert_todo: from the highest number down). The first UFW_LIST_MAX
# lines only; the rest go to the log, with one warning (and in a real run one note and one to-do) that
# count them. Nothing fails: the operator may refuse them on purpose, and most tailnets send no such address.
ufw_warn_iface_losses() {
    local line s sc w v n a p keep rule c whose i=0 rest=0 ifc=""
    local -a rows=()
    mapfile -t rows < <(grep -v '^$' <<<"$1" | sort -t $'\t' -k5,5nr)
    for line in "${rows[@]}"; do
        [[ -n $line ]] || continue
        IFS=$'\t' read -r s sc w v n a p keep rule c <<<"$line"
        ufw_spec_fields "$s"; whose="$(ufw_whose "$c")"; ifc="$UFW_F_IN"
        i=$((i + 1))
        if [[ $i -gt $UFW_LIST_MAX ]]; then
            rest=$((rest + 1))
            log "UFW: '${s}' let in what comes in on ${ifc} from ${a} (IPv${v}), which ${rule}${c:+ # $c} (number ${n}) refuses once it is gone; to keep them in: sudo ufw ${keep}"
            continue
        fi
        if [[ $DRY_RUN -eq 1 ]]; then
            warn "the real run deletes the UFW rule server-prep added for earlier answers '${s}': it lets in new SSH logins that come in on ${ifc} from any address, and then ${whose} refuses those from ${a} (IPv${v}) first: ${rule}${c:+ # $c}. The answers let them in too ('${w}'), but after that rule. Such addresses come in on ${ifc} from devices behind a subnet router that keeps their own addresses (Tailscale without SNAT) or over a site-to-site link"
            continue
        fi
        warn "deleted the UFW rule server-prep added for earlier answers '${s}': it let in new SSH logins that come in on ${ifc} from any address, and ${whose} now refuses those from ${a} (IPv${v}) first: ${rule}${c:+ # $c} ($(ufw_number_where "$n")). The answers let them in too ('${w}'), but after that rule. Such addresses come in on ${ifc} from devices behind a subnet router that keeps their own addresses (Tailscale without SNAT) or over a site-to-site link"
        note "new SSH logins that come in on ${ifc} from ${a} (IPv${v}) are refused from now on: ${rule}${c:+ # $c} comes before the rule the answers ask for"
        ufw_queue_insert_todo "UFW: the firewall step deleted the UFW rule server-prep added for earlier answers '${s}', which let in SSH logins that come in on ${ifc} from any address. Those from ${a} (IPv${v}), which the answers let in too, now meet ${whose} first, which refuses them: ${rule} ($(ufw_number_where "$n" todo)). If devices reach the server on ${ifc} with such addresses (a subnet router that keeps their own addresses, a site-to-site link), $(ufw_keep_words "sudo ufw ${keep}"): $(ufw_mark_inserts "sudo ufw ${keep}")${UFW_ORDER}"
    done
    [[ $rest -gt 0 ]] || return 0
    if [[ $DRY_RUN -eq 1 ]]; then
        warn "and ${rest} more rule(s) of yours refuse what the real run's deletes leave to them on ${ifc} (each one in $LOG_FILE)"
        return 0
    fi
    warn "and ${rest} more rule(s) of yours now refuse new SSH logins that come in on ${ifc} from networks the answers let in (each one in $LOG_FILE, with the insert that keeps them in)"
    note "${rest} more rule(s) of yours refuse new SSH logins that come in on ${ifc} from now on (see $LOG_FILE)"
    ufw_queue_insert_todo "UFW: ${rest} more rule(s) of yours now refuse new SSH logins that come in on ${ifc} from networks the answers let in, which the deleted rule let in before them. $LOG_FILE names each one, with the insert that keeps them in (its number as it was before the inserts of the to-dos above: run those first, then sudo ufw status numbered to check it)"
}

# ufw_ssh_open SHADOWED: the wanted SSH rules of SSH_PORT (comments ssh*) that let new SSH logins in once
# UFW is on, each with the IP versions where they do ("limit 822/tcp (IPv4)"), ", " between them, for the
# to-do that leaves UFW off: in such an IP version, the rule with its key in the rule files (ufw_key_rule,
# read after the adds) is an allow or limit, the step's or the operator's, and no rule of ufw_shadowed
# (SHADOWED, its lines) refuses it first. A deny or reject there (ufw_held_refuses), or no rule (an add that
# failed, or a dry run, which adds nothing), does not let them in. The rules of an old SSH port never count
# (the temporary ones, and the rule that took the place of one: ufw_ssh_opening): the SSH step of the same
# run moves SSH off that port, and while UFW is off, phase B cannot delete them (ufw status numbered lists
# no rule). Once the move is done, they open a port sshd no longer listens on, and "sudo ufw enable" would
# leave the deny on the only SSH port. Nothing when the rule files could not be read.
ufw_ssh_open() {
    local w spec wc v vs out="" s sc sv hit
    local -a vers=()
    [[ $UFW_TUPLES_OK -eq 1 ]] || return 0
    for w in "${UFW_WANT[@]}"; do
        spec="${w%%$'\t'*}"; wc="${w#*$'\t'}"
        [[ ${wc#"$UFW_TAG"} == ssh* ]] && ufw_spec_fields "$spec" && [[ $UFW_F_ROUTE == - ]] && ufw_want_vers "$UFW_F_SRC" || continue
        vers=("${UFW_WV[@]}"); vs=""
        for v in "${vers[@]}"; do
            ufw_key_rule "$spec" "$v" && [[ $UFW_K_ACT == allow || $UFW_K_ACT == limit ]] || continue
            hit=0
            while IFS=$'\t' read -r s sc sv _; do
                [[ $s == "$spec" && $sc == "$wc" && $sv == "$v" ]] && { hit=1; break; }
            done <<<"$1"
            [[ $hit -eq 1 ]] || vs+="${vs:+ }$v"
        done
        [[ -z $vs ]] || out+="${out:+, }${spec} ($(ufw_versions "$vs"))"
    done
    [[ -z $out ]] || printf '%s\n' "$out"
}

# ufw_unapplied: "ufw show added" on stdin, the wanted rules in UFW_WANT. Prints, ", " between them, the
# wanted rules that a rule the firewall step does not manage holds without the opening they ask for
# (ufw_held_state other or unseen, as ufw_keep_held returns 1): another action in either IP version, or
# rule files that do not show it; then the wanted SSH rules such a rule refuses first (ufw_shadowed, from
# the same rule files), each once. Those answers are not applied. When one leaves out an SSH opening the
# answers ask for (ufw_ssh_opening), the rules of earlier answers on the SSH ports must stay
# (ufw_cleanup_split): with the operator's "deny from ADDR to any port 822" where ADMIN_IPS asks to allow
# ADDR, or a "deny from NETWORK to any port 822" that holds ADDR and comes before the new rule, the old
# server-prep SSH rule may be the only SSH opening left. A rule with the wanted action for one IP version does
# not count: step_firewall adds the wanted rule for the other one (add), and ufw_missing_rules checks it after
# the adds. Reads the rule files (ufw_tuples_now); when they cannot be read, by the actions in "ufw show
# added" alone. A rule of earlier answers that is a deny's exception (ufw_exceptions) needs the list of those
# rules: ufw_cleanup_split takes it from its callers.
ufw_unapplied() {
    local spec c hspec hc out="" held
    held="$(ufw_held_rules)"
    ufw_tuples_now
    while IFS=$'\t' read -r spec c hspec hc; do
        [[ -n $spec ]] || continue
        case "$(ufw_held_state "$spec" "$hspec" "$c")" in
            other*|unseen) out+="${out:+, }${spec}" ;;
        esac
    done <<<"$held"
    while IFS=$'\t' read -r spec _; do
        [[ -n $spec && ", $out, " != *", $spec, "* ]] && out+="${out:+, }${spec}"
    done <<<"$(ufw_shadowed)"
    [[ -z $out ]] || printf '%s\n' "$out"
}

step_firewall() {
    pkg_install ufw || return 1
    local before="" was_on=0 spec c hspec hc w e v shadowed refused="" pruned=0 open missing=""
    local -a words=() extra=() vers=()
    local -A held=() unapplied=()
    before="$(ufw_state)"
    ufw_status 2>/dev/null | grep -q "Status: active" && was_on=1
    # rollback.sh copies them back when UFW was on before (see below), the default policies too: with the
    # rules of before the run and this run's "deny incoming", SSH could be closed
    backup_file /etc/ufw/user.rules
    backup_file /etc/ufw/user6.rules
    backup_file /etc/default/ufw
    # 'ufw default' reloads the whole firewall even when the policy does not change, and a reload
    # drops CrowdSec from DOCKER-USER: set the policies only when they differ.
    if [[ "$(ufw_status verbose 2>/dev/null)" != *"Default: deny (incoming), allow (outgoing)"* ]]; then
        run ufw default deny incoming
        run ufw default allow outgoing
    fi
    ufw_wanted_rules
    for w in "${UFW_WANT[@]}"; do
        [[ ${w%%$'\t'*} == "limit ${SSH_PORT}/tcp" ]] &&
            warn "no SSH source restriction given: allowing port ${SSH_PORT} from anywhere (rate-limited)"
    done
    # A rule of the operator, a panel or another step with the key of a wanted rule stays as it is
    # (ufw_held_rules); ufw_keep_held says when the answer is then not applied. The rule files say whether
    # that rule covers both IP versions (ufw_held_state). A deny or reject rule there, for a wanted SSH
    # rule, keeps UFW off as one that comes first does (ufw_held_refuses, see below).
    ufw_tuples_now
    while IFS=$'\t' read -r spec c hspec hc; do
        [[ -n $spec ]] || continue
        held["$spec"]="$(ufw_held_state "$spec" "$hspec" "$c")"
        ufw_keep_held "$spec" "$c" "$hspec" "$hc" "${held[$spec]}" || unapplied["$(ufw_rule_key "$spec")"]=1
        ufw_held_refuses "$spec" "$c" "$hspec" "${held[$spec]}" && refused+="${refused:+, }${spec}"
    done <<<"$(ufw_added 2>/dev/null | ufw_held_rules)"
    # Add every wanted rule first, then delete the rules of earlier answers: SSH is never closed.
    for w in "${UFW_WANT[@]}"; do
        spec="${w%%$'\t'*}"
        case ${held[$spec]:-} in
            "")
                read -ra words <<<"$spec"   # split with read: no pathname expansion of an EXTRA_PORTS entry
                run ufw "${words[@]}" comment "${w#*$'\t'}" ;;
            add*|*' add '*)
                # the held rule covers one IP version: the wanted rule for the other one alone, so ufw
                # leaves the held rule (and its comment) as it is, and replaces a rule of the step's there
                # with another action or comment. Also when the held rule has another action: the other IP
                # version still gets the opening the answers ask for.
                read -ra vers <<<"${held[$spec]##*add }"
                for v in "${vers[@]}"; do
                    read -ra words <<<"$(ufw_half_spec "$spec" "$v")"
                    run ufw "${words[@]}" comment "${w#*$'\t'}"
                done ;;
        esac
    done
    # A deny or reject rule the step does not manage that refuses a wanted SSH rule first stays where it is
    # (ufw_shadowed); ufw_warn_shadowed says so, after ufw_prune_rules. That answer is not applied
    # (ufw_unapplied): ufw_prune_rules keeps the rules of earlier answers on the SSH ports and deletes the
    # others (ufw_cleanup_split).
    ufw_tuples_now
    shadowed="$(ufw_shadowed)"
    while IFS=$'\t' read -r spec _; do
        [[ -n $spec ]] && unapplied["$(ufw_rule_key "$spec")"]=1
    done <<<"$shadowed"
    # With UFW off, such a rule (or a deny in the place of a wanted SSH rule) keeps it off (see below), and
    # "ufw status numbered" then lists no rule: the warnings and to-dos name the rule files instead
    # (ufw_number_where)
    UFW_STAYS_OFF=0
    if [[ -n $shadowed$refused ]] && ! ufw_status 2>/dev/null | grep -q "Status: active"; then UFW_STAYS_OFF=1; fi
    if yes_ "$EXPOSE_WEB" && [[ -z ${unapplied[80/tcp]:-}${unapplied[443/tcp]:-}${unapplied[443/udp]:-} ]]; then
        note "80/443 open"
    fi
    read -rd '' -a extra <<<"${EXTRA_PORTS//,/ }"
    for e in "${extra[@]}"; do
        [[ "$e" == */* ]] || e="$e/tcp"
        [[ -n ${unapplied[$e]:-} ]] || note "extra port $e"
    done
    ufw_prune_rules || pruned=1
    # Read again once ufw_prune_rules has deleted rules of earlier answers (on other ports than SSH's, or
    # all of them), so the numbers in the warnings and to-dos are the ones "ufw status numbered" shows after
    # the firewall step (later steps of the run can move them: the to-do says to check them there). Those
    # deletes can move the deny up, never change what it refuses: ufw_shadowed leaves the rules of earlier
    # answers out. A dry run deletes nothing: it reads the rule files as the deletes of the run leave them
    # (ufw_tuples_without UFW_DEL), so it names the same numbers, but for an IPv6 rule, which each IPv4
    # rule the run adds moves down one ("ufw status numbered" lists every IPv4 rule first). When the files
    # cannot be read again, the first result stays: it decides whether UFW is turned on below.
    if [[ -n $shadowed ]] && ufw_tuples_now; then
        [[ $DRY_RUN -eq 1 ]] && ufw_tuples_without "$UFW_DEL"
        shadowed="$(ufw_shadowed)"
        [[ $DRY_RUN -eq 1 ]] && ufw_tuples_now
    fi
    [[ -z $shadowed ]] || ufw_warn_shadowed "$shadowed"
    # the to-dos with inserts of ufw_warn_shadowed and of ufw_prune_rules (ufw_warn_exceptions,
    # ufw_warn_iface_losses), in one order
    ufw_flush_insert_todos
    # UFW was on, so the backups hold the rules that let SSH in before the run: rollback.sh copies them
    # back (write_rollback), with the rules deleted above.
    [[ $DRY_RUN -eq 0 && $was_on -eq 1 ]] && UFW_RULES_RESTORE=1
    # A rule or policy counts as a change only if the rule files differ. A dry run executes
    # nothing, so it keeps showing what it would do.
    if [[ $DRY_RUN -eq 1 || "$(ufw_state)" != "$before" ]]; then changed; fi

    if ! ufw_status 2>/dev/null | grep -q "Status: active"; then
        # UFW is off, so a rule that refuses a wanted SSH rule refuses no one yet: one that comes first
        # (ufw_shadowed), or a deny or reject rule in its place, with its key (ufw_held_refuses). Turning UFW
        # on would refuse those new SSH logins, which come in now: on a first run, every SSH login the
        # answers let in when that rule is "deny 822/tcp" where they ask for "limit 822/tcp". It stays off
        # until the to-do's commands put the SSH rules above that rule or replace it. But that rule may refuse
        # those logins on purpose ("deny from ::/0 to any port 822": no SSH over IPv6), and no answer says so:
        # when SSH rules the answers ask for still let SSH in elsewhere (ufw_ssh_open), the to-do names them,
        # and the operator who logs in through one turns UFW on themselves. The runs after that leave UFW on
        # and warn of that rule, so UFW does not stay off for good.
        if [[ -n $shadowed || -n $refused ]]; then
            open="$(ufw_ssh_open "$shadowed")"
            warn "UFW stays off: turning it on now would refuse the new SSH logins named above, which UFW does not filter yet. Do not run sudo ufw enable before the commands of the to-do${open:+, unless that rule refuses those logins on purpose (see the to-do)}"
            note "UFW not enabled: a UFW rule the firewall step does not manage would refuse SSH rules the answers ask for"
            todo "UFW: the firewall step left UFW off: turning it on would let the rule named in the to-do above refuse new SSH logins the answers let in. Do not run sudo ufw enable before: run the commands of that to-do first, then re-run the firewall step, which turns UFW on: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --dry-run, then without --dry-run${open:+. Or, when that rule refuses those logins on purpose (no SSH over IPv6, say), and you log in through an SSH rule the answers ask for that it leaves alone, ${open}, turn UFW on yourself: sudo ufw enable. The firewall step then leaves UFW on, and warns of that rule on each run}"
            return 1
        fi
        run ufw --force enable && { changed; note "UFW enabled"; }
    elif [[ "$(ufw_state)" != "$before" ]]; then
        ufw_reload
    fi

    # Stop Docker from bypassing UFW. ufw-docker needs UFW active, so this runs after enable
    if [[ $HAS_DOCKER -eq 1 ]]; then
        if ! ufw_docker_rules; then
            # a failed download or update can leave the rules of an earlier run in place
            missing=$(ufw_docker_missing)
            if [[ -z $missing ]]; then
                note "ufw-docker could not be updated (see the log): the rules of an earlier run are still loaded"
            else
                note "ufw-docker rules not loaded for $missing: Docker ports still bypass UFW (see the log)"
            fi
            return 1
        fi
    else
        todo "Docker is not installed yet. If your panel installs it later, run: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --yes (so container ports obey UFW)"
    fi
    if [[ $DRY_RUN -eq 0 ]] && ! crowdsec_in_docker_user; then
        run systemctl restart crowdsec-firewall-bouncer \
            && { changed; note "CrowdSec bouncer restarted: its DOCKER-USER rule was missing"; }
    fi
    return "$pruned"   # 1 when rules of earlier answers are still there (ufw_prune_rules says why)
}

restart_ssh() {
    if [[ $SSH_SOCKET -eq 1 ]]; then
        run systemctl daemon-reload
        # Stop sshd first, so the socket can take the ports back. Restarting the socket while an
        # sshd still holds one fails with "Address already in use" and leaves no SSH at all.
        # Open sessions stay up (KillMode=process).
        run systemctl stop ssh.service
        run systemctl reset-failed ssh.socket
        run systemctl restart ssh.socket || return 1
        run systemctl start ssh.service || return 1
    else
        run systemctl restart ssh 2>/dev/null || run systemctl restart sshd || return 1
    fi
}

# sshd listens on every Port line it reads: they add up, unlike most settings where the first one
# wins. So only 00-server-prep.conf may set one. These helpers only read stdin or files.
# An active Port line, in any case, "Port 22", "Port=22" or "Port = 22": never a comment, GatewayPorts or Ports.
SSHD_PORT_RE='^[[:space:]]*[Pp][Oo][Rr][Tt]([[:space:]]*=|[[:space:]])'
# The ports SSH had before this run as step_ssh found them: sshd -T plus the Port lines it comments out.
# Empty until step_ssh gets there; write_rollback then falls back to CURRENT_SSH_PORTS.
SSH_OLD_PORTS=""
# sshd_ports_in: sshd config text on stdin, one port per active Port line (\2: SSHD_PORT_RE has a group).
# Digits only: "Port abc" or "Port *" would otherwise be written to 00-server-prep.conf, where sshd -t
# rejects it and the step rolls back with a confusing message.
sshd_ports_in() { sed -nE "s/${SSHD_PORT_RE}[[:space:]=]*([0-9]+)([[:space:]].*)?$/\2/p"; }
# sshd_comment_ports: the same text with each active Port line commented out. Idempotent, and
# every other byte is kept, a missing final newline too.
sshd_comment_ports() { sed -E "s/${SSHD_PORT_RE}/# server-prep: &/"; }
# uniq_ports: words on stdin, each port once in first-seen order, as "a b " (trailing space)
uniq_ports() { tr -s '[:space:]' '\n' | awk 'NF && !seen[$0]++ {printf "%s ", $0}'; }
# sshd_ports_except PORT: "sshd -T" output on stdin, the other ports once each, as "a b "
sshd_ports_except() { awk -v keep="$1" '$1=="port" && $2!=keep && !seen[$2]++ {printf "%s ", $2}'; }
# ports_except PORT: words on stdin, the ports other than PORT once each, as "a b "
ports_except() { tr -s '[:space:]' '\n' | awk -v keep="$1" 'NF && $0!=keep && !seen[$0]++ {printf "%s ", $0}'; }
# pid_listen_ports PID: "ss -Hltnp" output on stdin, the ports process PID listens on, one per line
pid_listen_ports() { awk -v pid="pid=$1," 'index($0, pid) {p=$4; sub(/.*:/, "", p); print p}'; }
# socket_listen_ports: "systemctl show -p Listen --value" output on stdin ("[::]:22 (Stream)"), one port per line
socket_listen_ports() { sed -nE 's/^(.*:)?([0-9]+) \(Stream\)$/\2/p'; }
# ssh_listen_ports: the TCP ports SSH listens on now, once each, as "a b ": those of the running sshd
# (ssh.service's main process; a Docker or other sshd does not count), plus ssh.socket's when SSH is
# socket-activated, since systemd holds them too. Read-only: ss and systemctl show.
ssh_listen_ports() {
    local pid
    pid="$(systemctl show -p MainPID --value ssh.service 2>/dev/null)"
    {
        [[ $pid =~ ^[1-9][0-9]*$ ]] && ss -Hltnp 2>/dev/null | pid_listen_ports "$pid"
        [[ $SSH_SOCKET -eq 1 ]] && systemctl show -p Listen --value ssh.socket 2>/dev/null | socket_listen_ports
    } | uniq_ports
}
# sshd_port_dropins DIR: the files of the drop-ins sshd reads (DIR/*.conf) that have an active Port
# line, each once, other than 00-server-prep.conf and the main sshd_config next to DIR (the step edits
# those two itself). A symlink gives the file it points to: sshd follows it, and write_file on the link
# would replace it with a plain file. A file it cannot read, or a dangling link, is skipped, never emptied.
sshd_port_dropins() {
    local d="$1" f t own main seen=" "
    own="$(readlink -f -- "$d")/00-server-prep.conf"
    main="$(readlink -f -- "${d%/*}/sshd_config")"
    for f in "$d"/*.conf; do
        [[ -e $f ]] && t="$(readlink -f -- "$f")" || continue
        [[ -f $t && $t != "$own" && $t != "$main" && $seen != *" $t "* ]] || continue
        seen+="$t "
        grep -qE "$SSHD_PORT_RE" "$t" 2>/dev/null && printf '%s\n' "$t"
    done
    return 0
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

# ssh_report_overrides DIR: when a line sshd reads before 00-server-prep.conf sets one of its login
# settings to another value or adds to them, or when sshd does not read 00-server-prep.conf
# (sshd_dropin_overrides), a warning, a note and a to-do that name the file and the settings, and
# status 0. Report only: server-prep's file keeps its name (issue #204). It is compared with the
# configuration the step writes, so a dry run and a first run see it too. The Port lines of the main
# file and of DIR/*.conf are left out: write_sshd_config comments them out itself (the audit counts
# them). Those of another file, one that an Include names, are reported: the step does not edit it.
# SSH_OVERRIDE_FILES gets the files it reports, named as in its sentence and joined with ", " (empty
# for none): the automatic login check of --yes reads sshd -T, which applies them too, so its to-do
# points to them when it fails (issue #65).
SSH_OVERRIDE_FILES=""
ssh_report_overrides() {
    local lines="" over panel_file="" f k v
    SSH_OVERRIDE_FILES=""
    while IFS=$'\t' read -r f k v; do
        [[ ${k,,} == port && ($f -ef ${1%/*}/sshd_config || ($f == *.conf && ${f%/*} -ef $1)) ]] ||
            lines+="${f}"$'\t'"${k}"$'\t'"${v}"$'\n'
    done < <(sshd_dropin_overrides "$1" <(sshd_prep_conf "$SSH_PORT"))
    over="$(sshd_override_text <<<"$lines")"
    [[ -n $over ]] || return 1
    SSH_OVERRIDE_FILES="$(awk -F'\t' 'NF >= 3 {
            n = $1; if (n ~ /(^|\/)sshd_config(\.d(\/\.?)*\/[^\/]+)?$/) sub(/.*\//, "", n)
            if (!(n in s)) { s[n] = 1; out = out (out == "" ? "" : ", ") n }
        }
        END { print out }' <<<"$lines")"
    warn "$over"
    note "$over"
    if [[ $over == *"no Include line"* ]]; then
        todo "SSH: ${over}. Add the line 'Include /etc/ssh/sshd_config.d/*.conf' at the top of /etc/ssh/sshd_config, then check and reload SSH: sudo sshd -t && sudo systemctl reload ssh"
    else
        [[ ${PANEL,,} == dokploy ]] && panel_file=" (Dokploy's server Security dialog writes 00-dokploy.conf)"
        todo "SSH: ${over}. If you did not choose them, remove them from that file, or delete the file if a panel wrote it${panel_file}, then check and reload SSH: sudo sshd -t && sudo systemctl reload ssh"
    fi
    return 0
}

# sshd_prep_conf "PORTS": the text of 00-server-prep.conf for these ports. Reads only.
sshd_prep_conf() {
    local p allow="AllowUsers ${ADMIN_USER}" src
    if [[ -n "$PANEL_PUBKEY" || -s /root/.ssh/authorized_keys ]]; then
        for src in "${ROOT_SOURCES[@]}"; do allow+=" root@${src}"; done
    fi
    echo "# Managed by server-prep.sh"
    # Each port once: on a host prepared by an older version, phase A can get "822 22 822".
    for p in $(uniq_ports <<<"$1"); do echo "Port $p"; done
    cat <<EOF
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitEmptyPasswords no
AuthenticationMethods publickey
UsePAM yes
GSSAPIAuthentication no
HostbasedAuthentication no
IgnoreRhosts yes
X11Forwarding no
AllowAgentForwarding no
PermitTunnel no
PermitUserEnvironment no
MaxAuthTries 3
MaxStartups 10:30:60
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
LogLevel VERBOSE
${allow}
EOF
}

write_sshd_config() {   # write_sshd_config "PORTS"
    sshd_prep_conf "$1" | write_file /etc/ssh/sshd_config.d/00-server-prep.conf 644

    # Root (the panel) allowed with a key, only from trusted sources. Match blocks
    # must be at the end of the main file. Its Port lines are commented out: sshd would listen there too.
    local cur match=""
    cur="$(sed '/^# BEGIN server-prep root access/,/^# END server-prep root access/d' /etc/ssh/sshd_config | sshd_comment_ports)"
    if [[ ${#ROOT_SOURCES[@]} -gt 0 ]]; then
        match="# BEGIN server-prep root access
Match Address $(IFS=,; echo "${ROOT_SOURCES[*]}")
    PermitRootLogin prohibit-password
# END server-prep root access"
        printf '%s\n\n%s\n' "$cur" "$match" | write_file /etc/ssh/sshd_config 644
    else
        printf '%s\n' "$cur" | write_file /etc/ssh/sshd_config 644
    fi

    # The Port lines of the other drop-ins (a provider image can ship one), in the file a symlinked
    # drop-in points to. Only the files that have one are rewritten, so a second call changes nothing.
    local f
    while IFS= read -r f; do
        sshd_comment_ports < "$f" | write_file "$f" "$(stat -c %a "$f")"
    done < <(sshd_port_dropins /etc/ssh/sshd_config.d)
}

# Tells the user how to test SSH from a second terminal, with an address the firewall
# allows (see ufw_allow_ssh). Each label comes before its command, so copying a line to
# its end pastes a valid command. Read-only: safe while the rollback timer runs.
ssh_test_hint() {
    local lan="ssh -p ${SSH_PORT} ${ADMIN_USER}@${LOCAL_IP:-<server-ip>}" ts_ip="" from=""
    [[ "$PANEL_ACCESS" == *tailscale* ]] && ts_ip="$(tailscale_ipv4)"
    [[ -n "${ADMIN_IPS//[,[:space:]]/}" ]] && from=" from an ADMIN_IPS address"
    if [[ -z "$ts_ip" ]]; then
        echo "  Open a NEW terminal and test:  ${lan}"
        if [[ -z "$from" ]] && ufw_status 2>/dev/null | grep -q "Status: active"; then
            # With no ADMIN_IPS, ufw_allow_ssh allows SSH from anywhere only when no panel IP,
            # Tailscale or tunnel restricts it. Otherwise the local IP is blocked from your machine.
            if [[ "$PANEL_ACCESS" == *tailscale* ]]; then
                # Tailscale-only access, but tailscale gave no IP (logged out, daemon stopped).
                echo "  No Tailscale IP found and ADMIN_IPS is empty, so the firewall may block this test."
                echo "  Check 'tailscale status' first. If this test fails, answer n."
            else
                local only="" instead=""
                if [[ "$PANEL_ACCESS" == *public* && -n "$PANEL_IP" ]]; then
                    # The panel's host holds the panel key for root (Match Address), not the admin user's key.
                    only="from the panel's IP (${PANEL_IP})"
                    instead="from the panel's host as root with the panel key (ssh -p ${SSH_PORT} root@<server public IP>)"
                fi
                if [[ "$PANEL_ACCESS" == *cloudflared* ]]; then
                    # Plain ssh does not go through the tunnel, and on a first run the cloudflared step comes later.
                    only="${only:+$only and }through the Cloudflare tunnel"
                    instead="${instead:+$instead, }through the tunnel (cloudflared access ssh, once the tunnel hostname exists)"
                fi
                if [[ -n "$only" ]]; then
                    echo "  ADMIN_IPS is empty, so the firewall allows SSH only ${only} and blocks this test from your machine."
                    echo "  Test ${instead}, or add your IP to ADMIN_IPS and re-run the firewall step. If this test fails, answer n."
                fi
            fi
        fi
    elif [[ -z "$from" ]] && ufw_status 2>/dev/null | grep -q "Status: active"; then
        # No command for the local IP: with no ADMIN_IPS, ufw_allow_ssh never allows it.
        echo "  Open a NEW terminal and test over Tailscale:  ssh -p ${SSH_PORT} ${ADMIN_USER}@${ts_ip}"
        echo "  ADMIN_IPS is empty, so the firewall blocks SSH to the local IP from your machine. If this test fails, answer n."
    else
        # ADMIN_IPS set, or the firewall is off (--skip firewall, --only ssh on a fresh server).
        echo "  Open a NEW terminal and test${from}:  ${lan}"
        echo "  or test over Tailscale:  ssh -p ${SSH_PORT} ${ADMIN_USER}@${ts_ip}"
    fi
    echo "  Keep this terminal open: answer here once the test is done."
}

# The SSH step again, as a todo gives it: a dry run first, and interactive (no --yes), so it asks for a
# login test from a second terminal, which the automatic check of --yes cannot replace.
SSH_AGAIN="sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ssh,endlessh"

# --- The automatic login check of a run with --yes (issue #65) -------------------------------------
# With --yes nobody tests a login from a second terminal, so before phase B closes the old port the
# step checks on the server itself that the admin could log in on the new port (ssh_login_check).
# It sees UFW, but not a firewall outside the server (a cloud security group) or the key on the
# operator's computer: an interactive run stays the real test. The helpers below only read stdin and their arguments.

# ssh_glob STRING PATTERN: OpenSSH's match_pattern: * and ? are wildcards, every other character is literal
ssh_glob() {
    local p="${2//\\/\\\\}"
    p="${p//\[/\\[}"; p="${p//\]/\\]}"
    # shellcheck disable=SC2254   # PATTERN is a pattern on purpose
    case $1 in $p) return 0 ;; esac
    return 1
}
# ipv4_int ADDR: the IPv4 address as one number; status 1 and nothing printed when ADDR is not one
ipv4_int() {
    local IFS=. a b c d
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    read -r a b c d <<<"$1"
    (( 10#$a < 256 && 10#$b < 256 && 10#$c < 256 && 10#$d < 256 )) || return 1
    echo $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
}
# ssh_addr_match ADDR ENTRY: ENTRY (without its "!") is an IPv4 address/CIDR that holds ADDR, or a
# wildcard that matches it, as OpenSSH's addr_match_list reads one entry
ssh_addr_match() {
    local a n bits mask net
    if [[ $2 =~ ^([0-9.]+)/([0-9]{1,2})$ ]]; then
        net="${BASH_REMATCH[1]}"; bits=$((10#${BASH_REMATCH[2]}))
        a="$(ipv4_int "$1")" && n="$(ipv4_int "$net")" && (( bits <= 32 )) || return 1
        mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
        (( (a & mask) == (n & mask) ))
        return
    fi
    ssh_glob "$1" "$2"
}
# ssh_host_match HOST ADDR LIST: OpenSSH's match_host_and_ip: an entry of the comma LIST (host wildcard,
# address or CIDR) matches HOST or ADDR, and no "!" entry does. Host names compare in lowercase.
ssh_host_match() {
    local host="${1,,}" addr="$2" e neg hit=1
    local -a list=()
    IFS=, read -ra list <<<"$3"
    for e in "${list[@]}"; do
        neg=0
        [[ $e == '!'* ]] && { neg=1; e="${e:1}"; }
        if ssh_addr_match "$addr" "$e" || ssh_glob "$host" "${e,,}"; then
            [[ $neg -eq 1 ]] && return 1
            hit=0
        fi
    done
    return "$hit"
}
# ssh_user_match USER HOST ADDR PATTERN: OpenSSH's match_user: PATTERN is USER or USER@HOSTS, split at the last @
ssh_user_match() {
    if [[ $4 == *@* ]]; then
        ssh_glob "$1" "${4%@*}" && ssh_host_match "$2" "$3" "${4##*@}"
    else
        ssh_glob "$1" "$4"
    fi
}
# sshd_login_refused USER "GROUPS" HOST ADDR: "sshd -T -C user=USER,..." output on stdin. Prints why sshd
# would refuse a key login of USER from HOST/ADDR, nothing when it allows one: DenyUsers, AllowUsers,
# DenyGroups and AllowGroups in the order sshd checks them, then PubkeyAuthentication and
# AuthenticationMethods (a Match block for USER is already applied by -C).
sshd_login_refused() {
    local user="$1" host="$3" addr="$4" k v g p hit pubkey=yes methods=any
    local -a groups=() allow_u=() deny_u=() allow_g=() deny_g=() lists=()
    read -ra groups <<<"$2"
    while read -r k v; do
        case $k in
            allowusers) allow_u+=("$v") ;;
            denyusers) deny_u+=("$v") ;;
            allowgroups) allow_g+=("$v") ;;
            denygroups) deny_g+=("$v") ;;
            pubkeyauthentication) pubkey="$v" ;;
            authenticationmethods) methods="$v" ;;
        esac
    done
    for p in "${deny_u[@]}"; do
        ssh_user_match "$user" "$host" "$addr" "$p" && { echo "DenyUsers has ${p}"; return 0; }
    done
    if [[ ${#allow_u[@]} -gt 0 ]]; then
        hit=0
        for p in "${allow_u[@]}"; do ssh_user_match "$user" "$host" "$addr" "$p" && hit=1; done
        [[ $hit -eq 1 ]] || { echo "AllowUsers does not list ${user} for ${addr}"; return 0; }
    fi
    for p in "${deny_g[@]}"; do
        for g in "${groups[@]}"; do ssh_glob "$g" "$p" && { echo "DenyGroups has ${p} (group ${g})"; return 0; }; done
    done
    if [[ ${#allow_g[@]} -gt 0 ]]; then
        hit=0
        for p in "${allow_g[@]}"; do for g in "${groups[@]}"; do ssh_glob "$g" "$p" && hit=1; done; done
        [[ $hit -eq 1 ]] || { echo "AllowGroups lists no group of ${user}"; return 0; }
    fi
    [[ $pubkey == yes ]] || { echo "PubkeyAuthentication is ${pubkey}"; return 0; }
    if [[ $methods != any ]]; then
        # a key alone is enough only when one of the lists is just "publickey"
        read -ra lists <<<"$methods"
        hit=0
        for p in "${lists[@]}"; do [[ $p == publickey ]] && hit=1; done
        [[ $hit -eq 1 ]] || { echo "AuthenticationMethods ${methods} asks for more than a key"; return 0; }
    fi
    return 0
}
# authorized_keys_paths USER HOME UID: "sshd -T -C user=USER,..." output on stdin. The files of
# AuthorizedKeysFile, one per line, with %h, %u, %U and %% expanded and a relative path under HOME.
authorized_keys_paths() {
    local k v f pct=%
    local -a files=()
    while read -r k v; do
        [[ $k == authorizedkeysfile ]] && read -ra files <<<"$v"
    done
    for f in "${files[@]}"; do
        [[ $f == none ]] && continue
        # quoted replacements: a & in them stays a & (bash 5.2 patsub_replacement)
        f="${f//"${pct}${pct}"/$'\001'}"; f="${f//"${pct}h"/"$2"}"; f="${f//"${pct}u"/"$1"}"; f="${f//"${pct}U"/"$3"}"
        f="${f//$'\001'/"$pct"}"
        [[ $f == /* ]] || f="$2/$f"
        printf '%s\n' "$f"
    done
}

# ufw_allows_port PORT: `ufw status verbose` on stdin has a rule that lets PORT/tcp in: ALLOW or LIMIT,
# incoming (not an OUT or FWD rule), for PORT, PORT/tcp, a profile on PORT/tcp (22/tcp (OpenSSH)) or
# every port (Anywhere), from any source, on any interface, IPv4 or IPv6. A port list or range does not
# count: the check then fails, the safe way, and the firewall step never writes one for SSH. UFW applies
# the first rule that matches, in the order it prints them: a DENY or REJECT from any source for the
# port (or every port) printed before that ALLOW or LIMIT blocks it, and the check fails, even when the
# two rules are on other interfaces or the IPv6 list still lets the port in (the safe way again). A DENY
# or REJECT from one source (a ban) is skipped: it blocks only that source.
ufw_allows_port() {
    local label=' \([A-Za-z0-9][A-Za-z0-9 _.+-]*( \(v6\))?\)' first
    local to="^(([^[:space:]#]+ )?${1}(/tcp)?(${label})?|Anywhere)( \(v6\))?( on [^[:space:]()]+)?[[:space:]]+"
    first="$(grep -Ev '[[:space:]](ALLOW|LIMIT|DENY|REJECT)[[:space:]]+(OUT|FWD)([[:space:]]|$)' |
        grep -E "${to}((ALLOW|LIMIT)([[:space:]]+IN)?[[:space:]]|(DENY|REJECT)([[:space:]]+IN)?[[:space:]]+Anywhere)" |
        sed -n 1p)"
    [[ $first =~ ${to}(ALLOW|LIMIT) ]]
}

# ufw_ssh_refused: the wanted SSH rules of SSH_PORT (comments ssh*) that a rule the firewall step does not
# manage refuses once UFW applies it: a deny or reject that comes first (ufw_shadowed), or one with their key
# (ufw_held_refuses). Each as "'WANT' for IPvV (RULE)", or "'WANT' (RULE)" for a rule with its key that
# covers both IP versions (one for a single version is named in the words that add it for that one alone,
# with "for IPvV", as ufw_keep_held names it), ", " between them. ufw_allows_port reads "ufw status verbose",
# where it skips a deny of one source or network (a ban looks the same): so it passed with the operator's
# "deny from 192.168.1.0/24" before "allow from 192.168.1.50 to any port 822 proto tcp", and phase B then
# deleted the temporary rule of the old port, the admin's only SSH opening. Reads the rule files
# (ufw_tuples_now): nothing from ufw_shadowed when they cannot be read. Read-only.
ufw_ssh_refused() {
    local spec c hspec hc v n rule st out=""
    ufw_wanted_rules
    ufw_tuples_now
    while IFS=$'\t' read -r spec c hspec hc; do
        [[ -n $spec && ${c#"$UFW_TAG"} == ssh* ]] || continue
        st="$(ufw_held_state "$spec" "$hspec" "$c")"
        ufw_held_refuses "$spec" "$c" "$hspec" "$st" || continue
        # a rule for one IP version, in the words that add it for that one alone, as ufw_keep_held names it
        v=""; [[ $st != 'other '* ]] || { v="${st#other }"; v="${v%% *}"; }
        if [[ -n $v ]] && rule="$(ufw_half_spec "$hspec" "$v")"; then
            out+="${out:+, }'${spec}' for IPv${v} (${rule})"
        else
            out+="${out:+, }'${spec}' (${hspec})"
        fi
    done <<<"$(ufw_added 2>/dev/null | ufw_held_rules)"
    while IFS=$'\t' read -r spec c v n rule _; do
        [[ -n $spec && ${c#"$UFW_TAG"} == ssh* ]] || continue
        out+="${out:+, }'${spec}' for IPv${v} (${rule})"
    done <<<"$(ufw_shadowed)"
    [[ -z $out ]] || printf '%s\n' "$out"
}

# ssh_login_check [nokey]: run with --yes once SSH has restarted on its phase A ports, in place of the
# operator's test. Each check is logged: sshd listens on SSH_PORT; sshd -T for the admin from 127.0.0.1
# allows a key login (AllowUsers, DenyUsers, the groups, Match); the admin has a key in an
# AuthorizedKeysFile; when UFW is active and filters incoming traffic, a rule lets SSH_PORT in (none
# is needed when ufw_allow_ssh adds none: SSH only through the Cloudflare tunnel, on loopback) and, when
# phase B closes an old port (SSH_OLD_PORTS), no rule the firewall step does not manage refuses an SSH
# rule of the answers there (ufw_ssh_refused: the safe way, whichever source the admin comes from); an SSH
# handshake (banner and key exchange, no key needed) works on 127.0.0.1:SSH_PORT, which UFW always
# lets in. Status 1 when one fails, with SSH_CHECK_FAILED saying which. "nokey": --yes --force went
# past the no-key guard, so the key check is skipped (as the "s" answer skips the operator's test) and
# SSH_CHECK_SKIPPED says so; the other checks still run. Read-only: safe while the rollback timer runs.
SSH_CHECK_FAILED=""
SSH_CHECK_PASSED=""
SSH_CHECK_SKIPPED=""
ssh_login_check() {
    local live cfg kcfg kfrom="" akc home uid groups why f n=0 keys ufw_out refused failed=() passed=() skipped=()
    live="$(ssh_listen_ports)"
    if [[ " $live " == *" $SSH_PORT "* ]]; then
        passed+=("sshd listens on ${SSH_PORT}")
    else
        live="${live% }"
        failed+=("sshd does not listen on ${SSH_PORT} (it listens on: ${live:-nothing})")
    fi
    home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    uid="$(id -u "$ADMIN_USER" 2>/dev/null)"
    groups="$(id -Gn "$ADMIN_USER" 2>/dev/null)"
    cfg="$(sshd -T -C "user=${ADMIN_USER},host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=${SSH_PORT}" 2>>"$LOG_FILE")"
    kcfg="$cfg"
    if ! grep -q '^port ' <<<"$cfg"; then
        failed+=("sshd -T could not read the configuration for ${ADMIN_USER}")
        # the keys are still counted, in OpenSSH's default AuthorizedKeysFile, so that this check does
        # not report a missing key on top of the sshd -T failure
        kcfg='authorizedkeysfile .ssh/authorized_keys .ssh/authorized_keys2'
        kfrom=" (OpenSSH's default AuthorizedKeysFile, as sshd -T failed)"
    else
        why="$(sshd_login_refused "$ADMIN_USER" "$groups" localhost 127.0.0.1 <<<"$cfg")"
        if [[ -z $why ]]; then
            passed+=("sshd allows a key login of ${ADMIN_USER}")
        else
            failed+=("sshd refuses a key login of ${ADMIN_USER}: ${why}")
        fi
    fi
    if [[ ${1:-} == nokey ]]; then
        skipped+=("key check skipped (--force): ${ADMIN_USER} has no SSH key and can log in only on the console")
    else
        if [[ -n $home ]]; then
            while IFS= read -r f; do
                [[ -f $f ]] || continue
                keys="$(ssh-keygen -l -f "$f" 2>/dev/null | grep -c .)"
                n=$((n + keys))
            done < <(authorized_keys_paths "$ADMIN_USER" "$home" "$uid" <<<"$kcfg")
        fi
        # the check reads only the AuthorizedKeysFile files: it never runs an AuthorizedKeysCommand
        akc="$(awk '$1 == "authorizedkeyscommand" { print $2; exit }' <<<"$cfg")"
        if [[ $n -gt 0 ]]; then
            passed+=("${ADMIN_USER} has ${n} SSH key(s)${kfrom}")
        elif [[ -n $akc && $akc != none ]]; then
            failed+=("${ADMIN_USER} has no SSH key in its AuthorizedKeysFile (keys from AuthorizedKeysCommand are not checked)")
        else
            failed+=("${ADMIN_USER} has no SSH key in its authorized_keys${kfrom}")
        fi
    fi
    # The handshake below goes to 127.0.0.1, which UFW always lets in, so it says nothing about the
    # firewall: a --only ssh run after the port changed, with no firewall step, would close the old
    # port behind a UFW that filters the new one.
    ufw_out="$(ufw_status verbose 2>/dev/null)"
    if [[ $ufw_out == *"Status: active"* && $ufw_out != *"Default: allow (incoming)"* ]]; then
        if [[ -z "$(ufw_allow_ssh "$SSH_PORT" check echo)" ]]; then
            passed+=("UFW needs no rule for ${SSH_PORT}: SSH comes only through the Cloudflare tunnel, on loopback")
        elif ! ufw_allows_port "$SSH_PORT" <<<"$ufw_out"; then
            failed+=("UFW is active and no ALLOW or LIMIT rule lets port ${SSH_PORT} in, or a DENY or REJECT rule for it comes first (the firewall step adds the ALLOW or LIMIT rule)")
        elif [[ -n $(ports_except "$SSH_PORT" <<<"$SSH_OLD_PORTS") ]] && refused="$(ufw_ssh_refused)" && [[ -n $refused ]]; then
            failed+=("UFW lets port ${SSH_PORT} in, but a UFW rule the firewall step does not manage refuses SSH rules the answers ask for there: ${refused} (the firewall step names it and gives the commands that apply the SSH rule: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --dry-run. When that rule is there on purpose, such as no SSH over IPv6, finish the move with an interactive run of the SSH step instead: it asks you to test a login from a second terminal)")
        else
            passed+=("UFW lets port ${SSH_PORT} in")
        fi
    fi
    if ! have ssh-keyscan; then
        failed+=("ssh-keyscan is missing (openssh-client), no SSH handshake test")
    elif timeout 30 ssh-keyscan -T 10 -p "$SSH_PORT" 127.0.0.1 2>/dev/null | grep -q '^[^#]'; then
        passed+=("SSH handshake on 127.0.0.1:${SSH_PORT}")
    else
        # sshd -T lists every ListenAddress (IPv6 sockets are IPv6 only): without 0.0.0.0 or
        # 127.0.0.1, sshd never answers here, so say why instead of a bare failure
        why=""
        if grep -q '^listenaddress ' <<<"$cfg" && ! grep -Eq '^listenaddress (0\.0\.0\.0|127\.0\.0\.1):' <<<"$cfg"; then
            why=" (sshd's ListenAddress leaves out 127.0.0.1, so this check cannot reach it: run the SSH step without --yes)"
        fi
        failed+=("no SSH handshake on 127.0.0.1:${SSH_PORT}${why}")
    fi
    for f in "${passed[@]}"; do ok "login check: ${f}"; done
    for f in "${skipped[@]}"; do warn "login check: ${f}"; done
    for f in "${failed[@]}"; do warn "login check: ${f}"; done
    SSH_CHECK_PASSED="$(IFS=';'; echo "${passed[*]}")"; SSH_CHECK_PASSED="${SSH_CHECK_PASSED//;/; }"
    SSH_CHECK_SKIPPED="$(IFS=';'; echo "${skipped[*]}")"; SSH_CHECK_SKIPPED="${SSH_CHECK_SKIPPED//;/; }"
    SSH_CHECK_FAILED="$(IFS=';'; echo "${failed[*]}")"; SSH_CHECK_FAILED="${SSH_CHECK_FAILED//;/; }"
    [[ ${#failed[@]} -eq 0 ]]
}

# ssh_close_old_ports: the end of a move to SSH_PORT, once SSH has restarted. sshd must be set to
# SSH_PORT only (sshd -T) and listen there only: a Port line in a file the step does not edit (an
# Include outside sshd_config.d) or a ListenStream in an ssh.socket override keeps an old port. Then
# it deletes the temporary UFW rules (server-prep-temp) of the old port(s). Otherwise it keeps them,
# adds a todo and returns 1: once the cause is gone, a re-run finishes the move (ssh_finish_move).
ssh_close_old_ports() {
    local now left nums n
    now="$(sshd -T 2>/dev/null)"
    if ! grep -q '^port ' <<<"$now"; then
        note "could not read the SSH ports back (sshd -T failed); the temporary UFW rules for the old port(s) are kept"
        todo "Check that SSH is set to port ${SSH_PORT} only (sudo sshd -T | grep ^port), then run: ${SSH_AGAIN} --dry-run, then the same without --dry-run (it deletes the temporary UFW rules of the old port)"
        return 1
    fi
    left="$( { sshd_ports_except "$SSH_PORT" <<<"$now"; ssh_listen_ports; } | ports_except "$SSH_PORT")"
    if [[ -n $left ]]; then
        note "SSH still listens on old port(s) ${left}(set outside the files this step edits); their temporary UFW rules are kept"
        todo "SSH still listens on port(s) ${left% }: find what sets it (a Port line or an Include, symlinks followed: sudo grep -RniE '^[[:space:]]*(port|include)[[:space:]=]' /etc/ssh; a ListenStream: sudo systemctl cat ssh.socket), remove it, then run: ${SSH_AGAIN} --dry-run, then the same without --dry-run (it restarts SSH and deletes the temporary UFW rules)"
        return 1
    fi
    nums=$(ufw_status numbered 2>/dev/null | grep 'server-prep-temp' | sed -E 's/^\[ *([0-9]+)\].*/\1/' | sort -rn)
    for n in $nums; do run ufw --force delete "$n"; done
    return 0
}

# ssh_finish_move RB: called when the SSH files already hold the final configuration (SSH_PORT only,
# nothing to write). A move an earlier run could not finish can still be left: its phase B failed
# because a line it does not edit kept an old port, and the operator has removed that line since.
# sshd listens on the old port until a restart, and the old port's temporary UFW rules are still there.
# Finish as phase B does: restart SSH without a login test (SSH_PORT already serves logins), check it
# listens on SSH_PORT (else run RB, the rollback script), then ssh_close_old_ports. A dry run only says
# what it would do.
ssh_finish_move() {
    local rb="$1" live stale temp=0 what=""
    live="$(ssh_listen_ports)"
    stale="$(ports_except "$SSH_PORT" <<<"$live")"
    ufw_status numbered 2>/dev/null | grep -q 'server-prep-temp' && temp=1
    if [[ -z $stale && $temp -eq 0 ]]; then
        [[ $DRY_RUN -eq 1 ]] || note "SSH already secured"
        return 0
    fi
    [[ -n $stale ]] && what="SSH restarted, old port(s) ${stale}closed"
    [[ $temp -eq 1 ]] && what+="${what:+; }temporary UFW rules of the old port(s) deleted"
    changed
    if [[ $DRY_RUN -eq 1 ]]; then note "would finish an earlier move to ${SSH_PORT}: ${what}"; return 0; fi
    if [[ -n $stale ]]; then
        if [[ " $live " != *" $SSH_PORT "* ]]; then
            # SSH_PORT was never live: a restart would move SSH without the login test
            note "sshd still runs with port(s) ${stale}and not with ${SSH_PORT}, the only port of its configuration: not restarted"
            local again="sudo systemctl restart ssh"
            [[ $SSH_SOCKET -eq 1 ]] && again="sudo systemctl daemon-reload && sudo systemctl stop ssh.service && sudo systemctl restart ssh.socket && sudo systemctl start ssh.service"
            todo "SSH runs on port(s) ${stale}but its configuration sets only ${SSH_PORT} (sudo sshd -T | grep ^port). From the console, not over SSH, restart it (${again}) and test ssh -p ${SSH_PORT} from a second terminal, then run: ${SSH_AGAIN} --dry-run, then the same without --dry-run"
            return 1
        fi
        restart_ssh || { bash "$rb"; note "ssh restart failed, rolled back"; return 1; }
        sleep 2
        if ! ss -ltn "sport = :$SSH_PORT" | grep -q LISTEN; then
            err "sshd is not listening on ${SSH_PORT} - rolling back"
            bash "$rb"; note "sshd did not listen on ${SSH_PORT} after the restart, rolled back"; return 1
        fi
    fi
    ssh_close_old_ports || return 1
    note "earlier move to ${SSH_PORT} finished: ${what}"
    note "SSH on ${SSH_PORT}, key-only, AllowUsers set"
    return 0
}

step_ssh() {
    compute_root_sources
    local home nkeys=0 nokey="" over=0
    # sshd keeps the first value it reads: a file read before 00-server-prep.conf can win (issue #204).
    # Reported before the no-key guard, so a step that stops there (the default of --yes) still names it.
    ssh_report_overrides /etc/ssh/sshd_config.d && over=1
    home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    [[ -s "$home/.ssh/authorized_keys" ]] && nkeys=$(grep -cE '^[^#[:space:]]' "$home/.ssh/authorized_keys")
    if [[ $nkeys -eq 0 && $DRY_RUN -eq 0 ]]; then
        warn "${ADMIN_USER} has NO SSH key: after this step ${ADMIN_USER} can only log in on the console."
        # --yes keeps the default (no); only --yes --force goes on
        if ! confirm "Continue anyway (I have console/physical access)?" no; then
            note "aborted: no SSH key for ${ADMIN_USER}"; return $SKIP_RC
        fi
        note "WARNING: ${ADMIN_USER} has no SSH key"
        # --yes --force answered yes: the automatic login check skips its key check, as the "s" answer of
        # an interactive run skips the test, and runs the three others
        [[ $ASSUME_YES -eq 1 && $FORCE -eq 1 ]] && nokey=nokey
    fi
    local others=() f
    for f in /etc/ssh/sshd_config.d/*; do
        [[ -e $f && ${f##*/} != 00-server-prep.conf ]] && others+=("${f##*/}")
    done
    if [[ ${#others[@]} -gt 0 && $over -eq 1 ]]; then
        note "other drop-ins present (${others[*]}); their Port lines are commented out (sshd listens on every Port line)"
    elif [[ ${#others[@]} -gt 0 ]]; then
        note "other drop-ins present (${others[*]}) - none read before 00-server-prep.conf changes its login settings; their Port lines are commented out (sshd listens on every Port line)"
    fi

    # The ports SSH has now: what sshd -T reported, plus those of the Port lines about to be commented
    # out. Phase A keeps them all, even when preflight could not run sshd -T and assumed 22.
    local drops=() old_ports need_two=0 p
    mapfile -t drops < <(sshd_port_dropins /etc/ssh/sshd_config.d)
    old_ports="$({ printf '%s\n' "$CURRENT_SSH_PORTS"; cat /etc/ssh/sshd_config "${drops[@]}" 2>/dev/null | sshd_ports_in; } | uniq_ports)"
    SSH_OLD_PORTS="$old_ports"   # rollback.sh restores these files, so write_rollback allows these ports
    for p in $old_ports; do [[ "$p" != "$SSH_PORT" ]] && need_two=1; done

    # rollback script for the safety timer
    local rb="$BACKUP_DIR/rollback-ssh.sh" restore=""
    if [[ $DRY_RUN -eq 0 ]]; then
        backup_file /etc/ssh/sshd_config
        backup_file /etc/ssh/sshd_config.d/00-server-prep.conf
        # the drop-ins (or the files their links point to) whose Port lines get commented out: without
        # them, sshd would come back without its old port
        for f in "${drops[@]}"; do
            backup_file "$f"
            restore+="if [ -f $(printf '%q' "$BACKUP_DIR$f") ]; then cp -a $(printf '%q' "$BACKUP_DIR$f") $(printf '%q' "$f"); fi"$'\n'
        done
        cat > "$rb" <<EOF
#!/bin/bash
# Restores the SSH configuration from before server-prep ($TS)
if [ -f "$BACKUP_DIR/etc/ssh/sshd_config" ]; then cp -a "$BACKUP_DIR/etc/ssh/sshd_config" /etc/ssh/sshd_config; fi
if [ -f "$BACKUP_DIR/etc/ssh/sshd_config.d/00-server-prep.conf" ]; then
    cp -a "$BACKUP_DIR/etc/ssh/sshd_config.d/00-server-prep.conf" /etc/ssh/sshd_config.d/00-server-prep.conf
else
    rm -f /etc/ssh/sshd_config.d/00-server-prep.conf
fi
${restore}systemctl daemon-reload
if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
    systemctl stop ssh.service; systemctl reset-failed ssh.socket; systemctl restart ssh.socket; systemctl start ssh.service
else
    systemctl restart ssh 2>/dev/null || systemctl restart sshd
fi
logger -t server-prep "SSH configuration rolled back"
EOF
        chmod 700 "$rb"
    fi

    # Phase A: new secure config, old port(s) still open
    local phase_ports="$SSH_PORT"
    [[ $need_two -eq 1 ]] && phase_ports="$old_ports $SSH_PORT"
    write_sshd_config "$phase_ports"
    # Nothing to write and no old port: what is left of an earlier move, if anything, is finished by
    # ssh_finish_move. With an old port, phase A's files may already be in place (a run stopped
    # between the phases): go on with the restart, the login test and phase B.
    local final=0
    [[ $STEP_CHANGED -eq 0 && $need_two -eq 0 ]] && final=1
    if [[ $DRY_RUN -eq 1 ]]; then
        [[ $final -eq 1 ]] && ssh_finish_move "$rb"
        note "would set port ${SSH_PORT}, keys only, root via Match"
        [[ $final -eq 1 || $INTERACTIVE -eq 1 ]] || note "with --yes, an automatic login check before the old port closes"
        return 0
    fi
    if ! sshd -t 2>>"$LOG_FILE"; then
        err "sshd -t rejected the new configuration - restoring"
        bash "$rb" >/dev/null 2>&1
        note "invalid sshd configuration, rolled back (see $LOG_FILE)"; return 1
    fi
    if [[ $final -eq 1 ]]; then ssh_finish_move "$rb"; return; fi

    # A timer left by an earlier run would restore that run's old config over this one.
    run systemctl stop 'server-prep-ssh-rollback-*.timer'
    run systemd-run --on-active=600 --unit="server-prep-ssh-rollback-$TS" /bin/bash "$rb"
    restart_ssh || { bash "$rb"; run systemctl stop "server-prep-ssh-rollback-$TS.timer"; note "ssh restart failed, rolled back"; return 1; }
    sleep 2
    if ! ss -ltn "sport = :$SSH_PORT" | grep -q LISTEN; then
        err "sshd is not listening on ${SSH_PORT} - rolling back"
        bash "$rb"; run systemctl stop "server-prep-ssh-rollback-$TS.timer"
        note "sshd did not listen on ${SSH_PORT}, rolled back"; return 1
    fi

    # Verify the effective root policy
    local ext lo
    ext=$(sshd -T -C user=root,host=x,addr=198.51.100.7 2>/dev/null | awk '$1=="permitrootlogin"{print $2}')
    lo=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null | awk '$1=="permitrootlogin"{print $2}')
    note "root login: internet=${ext}, localhost=${lo}"

    # Confirmation from a second terminal. With --yes nobody answers: the automatic login check decides
    # (issue #65). When it fails, phase B does not run: the old port(s) and their temporary UFW rules
    # stay, and the rollback timer stays armed, so the SSH configuration from before this run comes back.
    local answer="y"
    if [[ $INTERACTIVE -eq 1 ]]; then
        echo
        echo "${C_Y}${C_BOLD}  SSH SAFETY CHECK${C_0} - an automatic rollback runs in 10 minutes unless you confirm."
        ssh_test_hint
        echo "  y = it works   n = roll back now   s = skip test (I have console access)"
        while true; do
            read -r -p "  Result [y/n/s]: " answer < /dev/tty || answer=s
            case "${answer,,}" in y|n|s) break ;; esac
        done
    elif ssh_login_check "$nokey"; then
        note "automatic login check passed (${SSH_CHECK_PASSED})${SSH_CHECK_SKIPPED:+; ${SSH_CHECK_SKIPPED}}"
        [[ -n $SSH_CHECK_SKIPPED ]] && todo "SSH: ${ADMIN_USER} has no SSH key (--force skipped the key check of the automatic login check), so it can log in only on the console. Add your public key: set ADMIN_PUBKEY in /etc/server-prep/server-prep.conf, run sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only users --dry-run, then the same without --dry-run, and test ssh -p ${SSH_PORT} ${ADMIN_USER}@<server> from a second terminal"
    else
        local kept=""
        for p in $old_ports; do [[ $p == "$SSH_PORT" ]] || kept+="$p "; done
        note "automatic login check failed (${SSH_CHECK_FAILED})${SSH_CHECK_SKIPPED:+; ${SSH_CHECK_SKIPPED}}${kept:+: old SSH port(s) ${kept}and their temporary UFW rules kept}; the rollback timer puts back the SSH configuration from before this run in 10 minutes"
        todo "SSH: the automatic login check of this non-interactive run failed (${SSH_CHECK_FAILED}). In about 10 minutes the rollback timer (server-prep-ssh-rollback-${TS}.timer) puts back the SSH configuration from before this run${kept:+, with port(s) ${kept% }}.${SSH_OVERRIDE_FILES:+ The check reads sshd -T, so it sees what the other SSH to-do reports about ${SSH_OVERRIDE_FILES}: that can be the cause.} Fix the cause, then run the SSH step interactively and test a login from a second terminal when it asks: ${SSH_AGAIN} --dry-run, then the same without --dry-run"
        return 1
    fi
    if [[ "${answer,,}" == "n" ]]; then
        bash "$rb"; run systemctl stop "server-prep-ssh-rollback-$TS.timer"
        note "user reported failure - SSH configuration rolled back"; return 1
    fi
    run systemctl stop "server-prep-ssh-rollback-$TS.timer"

    # Phase B: only the new port
    if [[ $need_two -eq 1 ]]; then
        write_sshd_config "$SSH_PORT"
        sshd -t 2>>"$LOG_FILE" || { bash "$rb"; note "phase B config invalid, rolled back"; return 1; }
        # The rollback timer is already stopped: a failed restart here would leave no sshd at all.
        restart_ssh || { bash "$rb"; note "phase B restart failed, rolled back"; return 1; }
        # sshd must now have only the new port, else the old port's temporary UFW rules stay. The new
        # port is confirmed and the timer stopped, so no rollback and no restart here.
        ssh_close_old_ports || return 1
        local closed=""
        for p in $old_ports; do [[ $p == "$SSH_PORT" ]] || closed+="$p "; done
        note "old SSH port(s) ${closed}closed"
    fi
    note "SSH on ${SSH_PORT}, key-only, AllowUsers set"
    return 0
}

# f2b_prep_local "ADDRESSES": the text of /etc/fail2ban/jail.d/zz-server-prep.local, server-prep's own
# file in jail.d. fail2ban reads jail.conf, jail.d/*.conf, jail.local, then jail.d/*.local in name
# order, and the last value of a setting wins. So a panel's file there can replace what jail.local
# sets: Dokploy's dokploy.local sets its own [DEFAULT] ignoreip, without the tailnet, PANEL_IP or
# ADMIN_IPS (issue #204). "zz-" sorts after such files, and %(known/ignoreip)s keeps the list they set
# and adds server-prep's addresses. It must be in [sshd], not [DEFAULT]: fail2ban keeps no earlier
# [DEFAULT] value, so there it points back to itself and fail2ban does not start ("Recursion limit
# exceeded"). In a jail, it is the value an earlier file gave that jail, else the [DEFAULT] one, which
# jail.local always sets. With neither, fail2ban rejects its whole configuration ("Bad value
# substitution ... 'known/ignoreip'") and no jail runs: the file must go with jail.local, which its
# header says, and the audit's ips.f2b_ignoreip warns when it is left alone. Settings that must win
# over other fail2ban files can go here too (#119).
f2b_prep_local() {
    local ips=()
    IFS=$' \t\n,' read -r -d '' -a ips <<<"$1"
    cat <<EOF
# Managed by server-prep.sh. Read after jail.local and the other jail.d/*.local files (zz-), so its
# settings win over theirs.
# Another file can set its own [DEFAULT] ignoreip (Dokploy: dokploy.local) and drop the addresses of
# jail.local. %(known/ignoreip)s keeps that list, and server-prep's addresses are added back. It is
# set per jail: in [DEFAULT], %(known/ignoreip)s cannot reach the value it replaces.
# It needs the [DEFAULT] ignoreip of server-prep's jail.local (or of another file): without one,
# fail2ban rejects its whole configuration and does not start. Delete this file with jail.local.
[sshd]
ignoreip = %(known/ignoreip)s ${ips[*]}
EOF
}

# ips_whitelist: the addresses the ips step whitelists in fail2ban (ignoreip of jail.local and
# zz-server-prep.local) and CrowdSec, separated by spaces: the loopback, the tailnet's ranges
# (TAILNET_RANGES) when PANEL_ACCESS has tailscale, PANEL_IP and ADMIN_IPS. The audit's
# ips.f2b_ignoreip looks for all but the loopback (f2b_wanted in server-audit.sh).
ips_whitelist() {
    local ignore="127.0.0.1/8 ::1"
    [[ "$PANEL_ACCESS" == *tailscale* ]] && ignore+=" ${TAILNET_RANGES[*]}"
    [[ -n "$PANEL_IP" ]] && ignore+=" $PANEL_IP"
    ignore+=" ${ADMIN_IPS//,/ }"
    printf '%s\n' "$ignore"
}

step_ips() {
    local did=0 ignore
    ignore="$(ips_whitelist)"

    if yes_ "$INSTALL_FAIL2BAN"; then
        did=1
        pkg_install fail2ban python3-systemd || { note "fail2ban install failed"; return 1; }
        write_file /etc/fail2ban/jail.local 644 <<EOF
# Managed by server-prep.sh
[DEFAULT]
bantime = 1h
bantime.increment = true
bantime.maxtime = 1w
findtime = 10m
maxretry = 5
backend = systemd
banaction = nftables-multiport
banaction_allports = nftables-allports
ignoreip = ${ignore}

[sshd]
enabled = true
port = ${SSH_PORT}
mode = aggressive
EOF
        # keeps the whitelist when a later jail.d file sets its own (f2b_prep_local)
        f2b_prep_local "$ignore" | write_file /etc/fail2ban/jail.d/zz-server-prep.local 644
        run systemctl enable fail2ban
        run systemctl restart fail2ban || { note "fail2ban failed to start (journalctl -u fail2ban)"; return 1; }
        note "fail2ban sshd jail on port ${SSH_PORT}"
    fi

    if yes_ "$INSTALL_CROWDSEC"; then
        did=1
        # Prefer CrowdSec's own repository: Ubuntu Pro (ESM, priority 510) ships an outdated crowdsec
        write_file /etc/apt/preferences.d/crowdsec 644 <<'EOF'
Package: crowdsec*
Pin: origin packagecloud.io
Pin-Priority: 900
EOF
        local cs_ver="" cs_left="CrowdSec not installed" cs_key=/etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.gpg
        if pkg_installed crowdsec; then
            cs_ver="$(dpkg-query -W -f='${Version}' crowdsec 2>/dev/null)"; cs_left="crowdsec ${cs_ver} left as it is"
        fi
        # CrowdSec's packagecloud repository, added here instead of running its remote install script as root, and
        # checked on every run, also when that script or an older server-prep added it: the key against its
        # published fingerprint, and no second source for it (removed only once the key has passed). The file names
        # are the ones that script uses.
        pkg_install curl gnupg ca-certificates || { note "cannot install curl/gnupg - ${cs_left}"; return 1; }
        apt_repo_key CrowdSec https://packagecloud.io/crowdsec/crowdsec/gpgkey 6A89E3C2303A901A889971D3376ED5326E93CD0C "$cs_key" \
            || { note "${cs_left} - fix the cause, then re-run with --only ips"; return 1; }
        drop_other_sources packagecloud.io/crowdsec/crowdsec/ crowdsec_crowdsec.list || { note "$cs_left"; return 1; }
        write_file /etc/apt/sources.list.d/crowdsec_crowdsec.list 644 <<EOF
deb [signed-by=${cs_key}] https://packagecloud.io/crowdsec/crowdsec/any/ any main
EOF
        # The installed crowdsec is kept only when packagecloud offers that version. A missing one, or a distro or ESM
        # build (1.4.x, whatever its version string says), gets the official release.
        if ! pkg_from crowdsec packagecloud.io/crowdsec/crowdsec/; then
            [[ -n "$cs_ver" ]] && info "replacing crowdsec ${cs_ver} (not from packagecloud.io) with the official release"
            apt_update \
                || { note "apt-get update failed - ${cs_left} (re-run with --only ips)"; return 1; }
            # apt-get update can succeed while a repository did not download: then apt would pick the old
            # distro/ESM crowdsec, which is what this step must never install
            if [[ $DRY_RUN -eq 0 ]] && ! apt-cache madison crowdsec 2>/dev/null | grep -q 'packagecloud\.io/crowdsec/crowdsec'; then
                note "packagecloud.io offers no crowdsec package - not installing the distro one (re-run with --only ips)"; return 1
            fi
            # may report an error if 8080 is taken - fixed just below
            local cs_before
            cs_before="$(dpkg-query -W -f='${Status} ${Version}' crowdsec 2>/dev/null)"
            run apt-get install "${APT_OPTS[@]}" crowdsec || warn "crowdsec install reported an error, fixing the LAPI port and retrying"
            # CHANGED only when apt did something: when packagecloud no longer lists the installed version and
            # offers no newer one, apt-get install leaves crowdsec as it is, and a re-run must not say CHANGED
            if [[ $DRY_RUN -eq 1 || "$(dpkg-query -W -f='${Status} ${Version}' crowdsec 2>/dev/null)" != "$cs_before" ]]; then
                changed
            fi
        fi
        # Move the local API away from 8080 (Traefik dashboards use it)
        if [[ -f /etc/crowdsec/config.yaml ]] && grep -q '127.0.0.1:8080' /etc/crowdsec/config.yaml; then
            sed "s/127.0.0.1:8080/127.0.0.1:${CROWDSEC_LAPI_PORT}/" /etc/crowdsec/config.yaml | write_file /etc/crowdsec/config.yaml 644
            note "CrowdSec LAPI moved to 127.0.0.1:${CROWDSEC_LAPI_PORT}"
        fi
        if [[ -f /etc/crowdsec/local_api_credentials.yaml ]] && grep -q '127.0.0.1:8080' /etc/crowdsec/local_api_credentials.yaml; then
            sed "s/127.0.0.1:8080/127.0.0.1:${CROWDSEC_LAPI_PORT}/" /etc/crowdsec/local_api_credentials.yaml | write_file /etc/crowdsec/local_api_credentials.yaml 600
        fi
        if [[ $DRY_RUN -eq 0 ]] && ! pkg_installed crowdsec; then dpkg --configure -a >> "$LOG_FILE" 2>&1; fi
        pkg_installed crowdsec || [[ $DRY_RUN -eq 1 ]] || { note "CrowdSec install failed (see $LOG_FILE)"; return 1; }

        local wl_ip="" wl_cidr="" ip
        for ip in $ignore; do
            if [[ "$ip" == */* ]]; then wl_cidr+="    - \"$ip\""$'\n'; else wl_ip+="    - \"$ip\""$'\n'; fi
        done
        {
            echo 'name: server-prep/whitelist'
            echo 'description: "Admin, panel and local addresses (server-prep)"'
            echo 'whitelist:'
            echo '  reason: "trusted source"'
            echo '  ip:'; printf '%s' "$wl_ip"
            echo '  cidr:'; printf '%s' "$wl_cidr"
        } | write_file /etc/crowdsec/parsers/s02-enrich/zz-server-prep-whitelist.yaml 644
        if [[ $DRY_RUN -eq 0 ]]; then
            cscli collections install crowdsecurity/linux crowdsecurity/sshd >> "$LOG_FILE" 2>&1 || true
            systemctl enable crowdsec >> "$LOG_FILE" 2>&1
            systemctl restart crowdsec >> "$LOG_FILE" 2>&1 || { note "crowdsec failed to start (journalctl -u crowdsec)"; return 1; }
        fi

        if ! pkg_installed crowdsec-firewall-bouncer-iptables && ! pkg_installed crowdsec-firewall-bouncer; then
            local bpkg=crowdsec-firewall-bouncer-iptables
            pkg_available "$bpkg" || bpkg=crowdsec-firewall-bouncer
            run apt-get install "${APT_OPTS[@]}" "$bpkg" || warn "bouncer install reported an error, fixing its config"
            changed
        fi
        local bc=/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml
        if [[ -f "$bc" ]]; then
            local new; new="$(sed -E "s#(api_url:.*127\.0\.0\.1:)8080#\1${CROWDSEC_LAPI_PORT}#" "$bc")"
            [[ $HAS_DOCKER -eq 1 ]] && new="$(sed -E 's/^#([[:space:]]*- DOCKER-USER)/\1/' <<<"$new")"
            printf '%s\n' "$new" | write_file "$bc" 600
            [[ $DRY_RUN -eq 0 ]] && dpkg --configure -a >> "$LOG_FILE" 2>&1
            run systemctl enable crowdsec-firewall-bouncer
            run systemctl restart crowdsec-firewall-bouncer || { note "firewall bouncer failed to start"; return 1; }
        elif [[ $DRY_RUN -eq 0 ]]; then
            note "firewall bouncer not installed"; return 1
        fi
        if [[ -n "$CROWDSEC_ENROLL_KEY" && $DRY_RUN -eq 0 ]]; then
            cscli console enroll -e context "$CROWDSEC_ENROLL_KEY" >> "$LOG_FILE" 2>&1 \
                && todo "Accept the enrollment of ${HOST_SHORT} in https://app.crowdsec.net" \
                || note "CrowdSec console enroll failed"
        fi
        note "CrowdSec + firewall bouncer$([[ $HAS_DOCKER -eq 1 ]] && echo ' (INPUT + DOCKER-USER)')"
    fi
    [[ $did -eq 1 ]] || return $SKIP_RC
    return 0
}

step_unattended() {
    pkg_install unattended-upgrades apt-listchanges || return 1
    write_file /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    # Third-party repositories (origin and label of their Release files). The list is added to the
    # distro's own origins; only installed packages are upgraded, and the third-party repos' pins (900) still apply.
    local -a origins=()
    yes_ "$DOCKER_AUTO_UPDATE" && origins+=('"origin=Docker,label=Docker CE";')
    if yes_ "$THIRD_PARTY_AUTO_UPDATE"; then
        origins+=('"origin=packagecloud.io/crowdsec/crowdsec,label=crowdsec";' '"origin=cloudflared,label=cloudflared";'
                  '"origin=InfluxDB,label=InfluxDB";' '"origin=Tailscale,label=Tailscale";')
    fi
    {
        echo "// Managed by server-prep.sh"
        if (( ${#origins[@]} )); then
            echo "Unattended-Upgrade::Origins-Pattern { ${origins[*]} };"
        fi
        echo 'Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";'
        echo 'Unattended-Upgrade::Remove-Unused-Dependencies "true";'
        if yes_ "$AUTO_REBOOT"; then
            echo 'Unattended-Upgrade::Automatic-Reboot "true";'
            echo "Unattended-Upgrade::Automatic-Reboot-Time \"${AUTO_REBOOT_TIME}\";"
        else
            echo 'Unattended-Upgrade::Automatic-Reboot "false";'
        fi
    } | write_file /etc/apt/apt.conf.d/52server-prep-unattended 644
    run systemctl enable --now unattended-upgrades
    note "security updates daily$(yes_ "$DOCKER_AUTO_UPDATE" && echo ', Docker CE included')$(yes_ "$THIRD_PARTY_AUTO_UPDATE" && echo ', CrowdSec/cloudflared/Telegraf/Tailscale included')$(yes_ "$AUTO_REBOOT" && echo ", auto-reboot ${AUTO_REBOOT_TIME}")"
    return 0
}

# step_sysctl: the kernel settings of ANSSI BP-028 R9, R11, R12, R13 (IPv6 kept, so secured) and R14, as far as
# a Docker and Tailscale host allows. Left out on purpose (docs/anssi-bp028.md says why): net.ipv4.ip_forward=0
# (Docker routes to its containers), rp_filter=1 with Docker or Tailscale (2, loose: Tailscale's subnet routes and
# exit nodes), arp_filter=1 there too (0: the same reverse-path test for ARP answers, so with policy routing, such as
# an exit node, the server could stop answering its gateway's ARP), arp_ignore=2 (a VPS with a /32 address answers no ARP from its gateway and loses its network),
# drop_gratuitous_arp=1 (a provider's gateway failover), kernel.pid_max=65536 (many containers),
# kernel.panic_on_oops=1 (one driver oops stops every app until someone restarts the server) and
# kernel.modules_disabled=1 (Docker loads modules on demand). server-audit.sh checks these values: kern.sysctl
# and kern.sysctl_anssi.
step_sysctl() {
    local rp=1 arp=1
    if [[ $HAS_TAILSCALE -eq 1 || $HAS_DOCKER -eq 1 ]]; then
        rp=2; arp=0   # loose mode: tailscale/docker friendly; arp_filter follows strict rp_filter only
    fi
    write_file /etc/sysctl.d/99-server-prep.conf 644 <<EOF
# Managed by server-prep.sh - ANSSI BP-028 R9, R11, R12, R13 and R14 (docs/anssi-bp028.md)
# --- network ---
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.conf.all.rp_filter = ${rp}
net.ipv4.conf.default.rp_filter = ${rp}
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.conf.all.accept_local = 0
net.ipv4.conf.all.shared_media = 0
net.ipv4.conf.default.shared_media = 0
net.ipv4.conf.all.route_localnet = 0
net.ipv4.conf.all.arp_filter = ${arp}
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.ip_local_port_range = 32768 65535
# Docker needs forwarding
net.ipv4.ip_forward = 1
# --- kernel ---
kernel.randomize_va_space = 2
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = ${PTRACE_SCOPE}
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
kernel.perf_event_paranoid = 3
kernel.perf_cpu_time_max_percent = 1
kernel.perf_event_max_sample_rate = 1
kernel.sysrq = 0
# --- filesystem ---
fs.suid_dumpable = 0
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
EOF
    write_file /etc/modprobe.d/server-prep-blacklist.conf 644 <<'EOF'
# Managed by server-prep.sh - rarely used network protocols
install dccp /bin/false
install sctp /bin/false
install rds /bin/false
install tipc /bin/false
EOF
    # UFW re-applies its own sysctl file when it starts and turns log_martians back off
    if [[ -r /etc/ufw/sysctl.conf ]] && grep -q 'log_martians=0' /etc/ufw/sysctl.conf; then
        sed 's/log_martians=0/log_martians=1/' /etc/ufw/sysctl.conf | write_file /etc/ufw/sysctl.conf 644
    fi
    run sysctl --system
    note "kernel/network security settings applied (rp_filter=${rp}, ptrace_scope=${PTRACE_SCOPE})"
    return 0
}

step_auth() {
    # sudo log file - must be in /etc/sudoers itself, validated with visudo
    if [[ ! -r /etc/sudoers ]]; then note "cannot read /etc/sudoers (dry-run without root)"; return $SKIP_RC; fi
    local sudo_rs=0
    if sudo --version 2>/dev/null | head -1 | grep -qi 'sudo-rs'; then
        sudo_rs=1
        note "sudo-rs detected: no log file option, every command is logged to the journal (journalctl _COMM=sudo)"
    fi
    if [[ $sudo_rs -eq 0 ]] && ! grep -qE '^[[:space:]]*Defaults.*logfile' /etc/sudoers; then
        local tmp; tmp="$(mktemp)"
        cp /etc/sudoers "$tmp"
        if grep -q '^@includedir' "$tmp"; then
            sed -i '/^@includedir/i Defaults\tlogfile="/var/log/sudo.log"\n' "$tmp"
        else
            printf 'Defaults\tlogfile="/var/log/sudo.log"\n' >> "$tmp"
        fi
        if visudo -cf "$tmp" >> "$LOG_FILE" 2>&1; then
            write_file /etc/sudoers 440 < "$tmp"
            note "sudo commands logged to /var/log/sudo.log"
        else
            note "visudo rejected the change - /etc/sudoers untouched"; rm -f "$tmp"; return 1
        fi
        rm -f "$tmp"
    fi
    [[ $sudo_rs -eq 1 ]] || write_file /etc/logrotate.d/sudo-log 644 <<'EOF'
/var/log/sudo.log {
    weekly
    rotate 12
    compress
    missingok
    notifempty
    create 0600 root root
}
EOF
    pkg_install libpam-pwquality cracklib-runtime || return 1
    local f=/etc/security/pwquality.conf
    set_kv "$f" minlen 12
    set_kv "$f" dcredit -1
    set_kv "$f" ucredit -1
    set_kv "$f" lcredit -1
    set_kv "$f" ocredit -1
    set_kv "$f" maxrepeat 3
    set_kv "$f" difok 4
    set_kv "$f" usercheck 1
    note "password policy: 12+ chars, upper/lower/digit/symbol"
    # The dictionary check needs a built cracklib dictionary, otherwise every password
    # change fails with "BAD PASSWORD: ... error loading dictionary"
    local dict=/var/cache/cracklib/cracklib_dict.pwd
    if [[ ! -f $dict ]]; then
        run update-cracklib
        [[ -f $dict || $DRY_RUN -eq 1 ]] || run apt-get install "${APT_OPTS[@]}" --reinstall cracklib-runtime
        if [[ -f $dict || $DRY_RUN -eq 1 ]]; then
            changed; note "password dictionary built (update-cracklib)"
        else
            set_kv "$f" dictcheck 0
            note "password dictionary missing: dictionary check turned off so passwords can still be changed"
            todo "Build the password dictionary: sudo apt install --reinstall cracklib-runtime && sudo update-cracklib, then remove 'dictcheck = 0' from $f"
        fi
    fi
    session_timeout || return 1
    return 0
}

# session_timeout: ANSSI BP-028 R32, a local session left idle is closed. Writes SESSION_TIMEOUT_FILE, which sets
# bash's TMOUT in every interactive login shell (console and SSH): an idle prompt exits after SESSION_TIMEOUT seconds.
# A running command is never stopped. A shell that is not interactive (ssh HOST CMD, bash -lc, scripts) gets no TMOUT,
# and TMOUT is not exported: in a script, bash takes it as the timeout of every read, server-prep's questions
# included. A TMOUT made readonly before (another hardening tool) is kept, without an error at each login.
# SESSION_TIMEOUT=0 removes the file (backed up, so rollback.sh puts it back). server-audit.sh checks it
# (acc.session_timeout, session_timeout_seconds).
SESSION_TIMEOUT_FILE=/etc/profile.d/server-prep-timeout.sh
session_timeout() {
    local f=$SESSION_TIMEOUT_FILE
    if ! [[ $SESSION_TIMEOUT =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
        note "SESSION_TIMEOUT is not a number of seconds: idle shells left as they are"
        todo "Set SESSION_TIMEOUT to a number of seconds (900) or 0 in /etc/server-prep/server-prep.conf, then run: sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only auth"
        return 1
    fi
    if [[ $SESSION_TIMEOUT != 0 ]]; then
        write_file "$f" 644 <<EOF
# Managed by server-prep.sh - ANSSI BP-028 R32: an idle bash prompt closes after ${SESSION_TIMEOUT} seconds.
# Interactive shells only, and not exported, so scripts keep their own read timeouts.
# Change it with SESSION_TIMEOUT in /etc/server-prep/server-prep.conf (0 = off), then re-run the auth step.
case \$- in
    *i*)
        if [ -n "\${BASH_VERSION:-}" ] && (TMOUT=${SESSION_TIMEOUT}) 2>/dev/null; then
            TMOUT=${SESSION_TIMEOUT}
        fi
        ;;
esac
EOF
        note "idle shells close after ${SESSION_TIMEOUT} s (TMOUT in ${f})"
    elif [[ -e $f ]]; then
        backup_file "$f"
        run rm -f "$f" || { note "cannot remove ${f}"; return 1; }
        # listed with the changed files, so rollback.sh copies the backup back and the report lists it
        [[ $DRY_RUN -eq 1 ]] || CHANGED_FILES+=("$f")
        changed
        note "idle shells stay open (SESSION_TIMEOUT=0): ${f} removed"
    else
        note "idle shells stay open (SESSION_TIMEOUT=0)"
    fi
    return 0
}

step_services() {
    local before after
    before=$(systemctl list-units --type=service --state=running --no-legend | wc -l)
    local s
    for s in $DISABLE_SERVICES; do
        [[ ${s,,} == none ]] && continue   # none = disable nothing
        case "$s" in
            avahi-daemon) svc_disable avahi-daemon.socket avahi-daemon.service ;;
            cups) svc_disable cups.path cups.socket cups.service ;;
            apport) svc_disable apport.service; run sysctl -q -w fs.suid_dumpable=0 ;;
            *) svc_disable "$s.service" ;;
        esac
    done
    if [[ "$(systemctl is-enabled ctrl-alt-del.target 2>/dev/null)" != "masked" ]]; then
        run systemctl mask ctrl-alt-del.target && changed
    fi
    if yes_ "$HEADLESS" && [[ "$(systemctl get-default)" != "multi-user.target" ]]; then
        run systemctl set-default multi-user.target && { changed; todo "Reboot to switch to headless mode (graphical desktop off). Undo: sudo systemctl set-default graphical.target"; }
    fi
    after=$(systemctl list-units --type=service --state=running --no-legend | wc -l)
    note "disabled: ${DISABLE_SERVICES:-none}; running services ${before} -> ${after}"
    return 0
}

step_laptop() {
    [[ $IS_LAPTOP -eq 1 ]] || return $SKIP_RC
    write_file /etc/systemd/logind.conf.d/50-server-prep-lid.conf 644 <<'EOF'
# Managed by server-prep.sh - keep serving with the lid closed
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
IdleAction=ignore
EOF
    local t
    for t in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
        [[ "$(systemctl is-enabled "$t" 2>/dev/null)" == "masked" ]] || { run systemctl mask "$t" && changed; }
    done
    todo "Lid-close setting applies after the next reboot (restarting logind would close the desktop session)"
    note "lid close ignored, sleep/suspend/hibernate masked"
    return 0
}

swapfile_enable() {   # /swapfile exists: make it a swap area and turn it on
    run chmod 600 /swapfile && run mkswap /swapfile && run swapon /swapfile
}

step_logging() {
    write_file /etc/systemd/journald.conf.d/50-server-prep.conf 644 <<'EOF'
# Managed by server-prep.sh
[Journal]
Storage=persistent
SystemMaxUse=1G
MaxRetentionSec=3month
EOF
    run mkdir -p /var/log/journal
    run systemctl restart systemd-journald
    if [[ -z "$(swapon --show --noheadings 2>/dev/null)" && -n "$SWAP_SIZE" && "$SWAP_SIZE" != "0" ]]; then
        info "creating ${SWAP_SIZE} swap file"
        if ! run fallocate -l "$SWAP_SIZE" /swapfile; then
            run rm -f /swapfile
            grep -q '^/swapfile' /etc/fstab && todo "Remove the /swapfile line from /etc/fstab: there is no working swap file"
            note "swap ${SWAP_SIZE} not created: fallocate failed (full disk?), see ${LOG_FILE}"
            return 1
        fi
        if ! swapfile_enable; then
            warn "swapon refused the fallocate swap file, trying again with a file written by dd"
            local bytes mib
            bytes=$(numfmt --from=iec -- "${SWAP_SIZE^^}" 2>/dev/null)
            [[ $bytes =~ ^[0-9]+$ ]] || bytes=0
            mib=$(( bytes / 1048576 ))
            run rm -f /swapfile
            if (( mib < 1 )); then
                grep -q '^/swapfile' /etc/fstab && todo "Remove the /swapfile line from /etc/fstab: there is no working swap file"
                note "swap ${SWAP_SIZE} not created: size not understood, use a value like 2G or 512M"
                return 1
            fi
            if ! run dd if=/dev/zero of=/swapfile bs=1M count="$mib" || ! swapfile_enable; then
                run rm -f /swapfile
                grep -q '^/swapfile' /etc/fstab && todo "Remove the /swapfile line from /etc/fstab: there is no working swap file"
                note "swap ${SWAP_SIZE} not created: mkswap/swapon failed, see ${LOG_FILE} (set SWAP_SIZE=0 to skip)"
                return 1
            fi
        fi
        grep -q '^/swapfile' /etc/fstab || { { cat /etc/fstab; echo '/swapfile none swap sw 0 0'; } | write_file /etc/fstab 644; }
        changed; note "swap ${SWAP_SIZE} created"
    fi
    note "journald persistent, 1G max"
    return 0
}

# Openship (#54, moves into the panel profile with #46): the folders where the Openship API keeps
# SSH private keys. It reads the keys it logs in to servers with from the first two and keeps its host
# executor key in host-ssh, so they exist only on the server that runs the Openship API, not on the
# servers it manages. step_aide keeps them checked (OPENSHIP_AIDE_EXCLUDES) and step_auditd watches
# them; server-audit.sh has the same list (mon.auditd_panel).
OPENSHIP_KEY_DIRS=(/etc/openship/ssh-keys /var/lib/openship/ssh-keys /var/lib/openship/host-ssh)

# openship_key_dirs: prints the OPENSHIP_KEY_DIRS that exist on this server, one per line.
# auditd refuses a watch whose parent folder is missing (ENOENT). augenrules (auditctl -R) then stops
# at that line and loads none of the rules after it, and step_auditd ignores augenrules' exit code,
# so a watch is written only for a folder that exists, after the other rules.
openship_key_dirs() {
    local dir
    for dir in "${OPENSHIP_KEY_DIRS[@]}"; do
        [[ ! -e $dir ]] || printf '%s\n' "$dir"
    done
    return 0
}

step_auditd() {
    yes_ "$INSTALL_AUDITD" || return $SKIP_RC
    pkg_install auditd audispd-plugins 2>/dev/null || pkg_install auditd || return 1
    local panel_rules="" dir
    if [[ ${PANEL,,} == openship ]]; then
        while IFS= read -r dir; do
            panel_rules+="-w $dir -p wa -k panel"$'\n'
        done < <(openship_key_dirs)
        # No to-do: a server Openship manages never gets these folders, so it could never be cleared.
        [[ -n $panel_rules ]] ||
            note "no auditd watch for Openship: none of its SSH key folders (${OPENSHIP_KEY_DIRS[*]}) is here. Only the server that runs the Openship API has them: there, re-run --only auditd once Openship has created one"
    fi
    {
        cat <<'EOF'
## Managed by server-prep.sh
-w /etc/passwd -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/gshadow -p wa -k identity
-w /etc/sudoers -p wa -k sudoers
-w /etc/sudoers.d/ -p wa -k sudoers
-w /etc/ssh/sshd_config -p wa -k sshd
-w /etc/ssh/sshd_config.d/ -p wa -k sshd
-w /root/.ssh/ -p wa -k root_ssh
-w /etc/docker/ -p wa -k docker_cfg
-w /usr/bin/docker -p x -k docker_cli
-w /etc/crontab -p wa -k cron
-w /etc/cron.d/ -p wa -k cron
-w /var/spool/cron/ -p wa -k cron
-w /etc/hosts -p wa -k hosts
-w /etc/systemd/system/ -p wa -k systemd
-w /etc/ufw/ -p wa -k firewall
-w /sbin/insmod -p x -k modules
-w /sbin/modprobe -p x -k modules
-w /usr/bin/kmod -p x -k modules
-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules
-a always,exit -F arch=b64 -S execve,execveat -F euid=0 -F auid>=1000 -F auid!=unset -k admin_root_cmd
EOF
        # ANSSI BP-028 R33: a 32-bit x86 program run as root by an admin, or loading a module, is logged too. Only on
        # x86_64, the one supported machine whose kernel runs them (auditctl may refuse b32 on another machine, and
        # augenrules then loads no rule after that line). The panel watches stay last, for the same reason.
        if [[ $(uname -m) == x86_64 ]]; then
            cat <<'EOF'
-a always,exit -F arch=b32 -S init_module,finit_module,delete_module -k modules
-a always,exit -F arch=b32 -S execve,execveat -F euid=0 -F auid>=1000 -F auid!=unset -k admin_root_cmd
EOF
        fi
        printf '%s' "$panel_rules"
    } | write_file /etc/audit/rules.d/50-server-prep.rules 640
    run systemctl enable --now auditd
    run augenrules --load
    note "auditd rules: identity, sudoers, ssh, docker, cron, firewall, kernel modules, admin root commands${panel_rules:+, Openship SSH keys (panel)} (ausearch -k <key>)"
    return 0
}

# The cron daemons that run /etc/cron.daily (anacron from its own timer). rkhunter's package starts its
# daily scan only from /etc/cron.daily/rkhunter and has no systemd timer, and the Debian 12 and 13 cloud
# images have no cron (issue #256): without one of these, step_rkhunter adds server-prep-rkhunter.timer,
# which runs that same script. server-audit.sh (mon.rkhunter) has the same list.
# Limit: a daemon counts when its binary is there (apt remove deletes it), not when its unit is enabled: a
# disabled or masked cron gets no timer, and systemd-cron (no /usr/sbin/cron, runs /etc/cron.daily from its
# own timers) would get a second daily scan. Neither case is on the supported cloud images.
CRON_DAEMONS=(/usr/sbin/cron /usr/sbin/anacron)

cron_daemon() {   # cron_daemon: true when a cron daemon of CRON_DAEMONS is installed
    local daemon
    for daemon in "${CRON_DAEMONS[@]}"; do
        [[ -x $daemon ]] && return 0
    done
    return 1
}

# rkhunter_ssh_root_user [SSHD_CONFIG]: the ALLOW_SSH_ROOT_USER value for rkhunter.conf.local. rkhunter 1.4.6
# reads PermitRootLogin only from the main sshd_config, never from sshd_config.d/, and warns on every scan when
# its last line there differs from ALLOW_SSH_ROOT_USER, or when there is none and the value is not "unset".
# So the value is the one of that last line, read as rkhunter reads it (issue #257): prohibit-password with
# the panel's root access block (write_sshd_config puts it at the end of the file), the image's or the
# operator's own value without it (a stock "PermitRootLogin no"), "unset" when there is no line. A "yes"
# line, or a value sshd does not take, gives "unset" too, so rkhunter keeps warning about it (the audit's fix
# hint says to comment it out). It reads the file, not ROOT_SOURCES: the ssh step may be skipped, and
# --only rkhunter does not call compute_root_sources. server-audit.sh (mon.rkhunter_config) checks what
# rkhunter will see.
rkhunter_ssh_root_user() {
    local v
    v=$(grep -is '^[[:space:]]*PermitRootLogin[[:space:]=]' "${1:-/etc/ssh/sshd_config}" | tail -n 1 |
        sed -E 's/^[[:space:]]*[^[:space:]=]*[[:space:]]*=*[[:space:]]*([^[:space:]#]*).*$/\1/' |
        tr '[:upper:]' '[:lower:]')
    case $v in
        no | prohibit-password | without-password | forced-commands-only) ;;
        *) v='unset' ;;
    esac
    printf '%s\n' "$v"
}

step_rkhunter() {
    yes_ "$INSTALL_RKHUNTER" || return $SKIP_RC
    pkg_install rkhunter || return 1
    local f=/etc/default/rkhunter root_user
    set_kv "$f" CRON_DAILY_RUN '"true"' '='
    set_kv "$f" CRON_DB_UPDATE '"false"' '='
    set_kv "$f" APT_AUTOGEN '"true"' '='
    # Read from the file as it is now: in a --dry-run of a first run, the ssh step has not written the panel's
    # block yet, so the preview can show "unset" where the real run writes prohibit-password.
    root_user="$(rkhunter_ssh_root_user /etc/ssh/sshd_config)"
    # ALLOWHIDDENFILE: systemd's stamp file (systemd-update-done.service) and the copy of resolv.conf that
    # systemd-resolved keeps, on the Debian and Ubuntu images. rkhunter takes a path that does not exist.
    write_file /etc/rkhunter.conf.local 644 <<EOF
# Managed by server-prep.sh
UPDATE_MIRRORS=0
MIRRORS_MODE=1
WEB_CMD=""
ALLOW_SSH_ROOT_USER=${root_user}
ALLOWHIDDENFILE=/etc/.updated
ALLOWHIDDENFILE=/etc/.resolv.conf.systemd-resolved.bak
PKGMGR=DPKG
EOF
    run rkhunter --propupd --nocolors
    if cron_daemon; then
        note "rkhunter baseline created, daily scan via cron (/var/log/rkhunter.log)"
        return 0
    fi
    # No cron: a timer runs the package's daily script, which reads /etc/default/rkhunter as under cron.
    # Its service is skipped once cron or anacron is installed, so the scan never runs twice a day.
    local conditions="" daemon timer=server-prep-rkhunter.timer
    for daemon in "${CRON_DAEMONS[@]}"; do
        conditions+="ConditionPathExists=!${daemon}"$'\n'
    done
    write_file /etc/systemd/system/server-prep-rkhunter.service 644 <<EOF
[Unit]
Description=server-prep daily rkhunter scan (rkhunter's cron job, on a server without cron)
# cron and anacron run /etc/cron.daily/rkhunter themselves
${conditions}[Service]
Type=oneshot
ExecStart=/etc/cron.daily/rkhunter
EOF
    write_file "/etc/systemd/system/${timer}" 644 <<'EOF'
[Unit]
Description=server-prep daily rkhunter scan
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
    run systemctl daemon-reload
    { systemctl is-enabled --quiet "$timer" && systemctl is-active --quiet "$timer"; } 2>/dev/null || changed
    run systemctl enable --now "$timer" || { note "${timer} did not start: no daily rkhunter scan"; return 1; }
    note "rkhunter baseline created, daily scan via ${timer}: this server has no cron (/var/log/rkhunter.log)"
    return 0
}

# AIDE's database, built by aideinit: present once this server has a baseline
aide_baseline_exists() { [[ -e /var/lib/aide/aide.db ]]; }

# Openship (#54, moves into the panel profile with #46): AIDE excludes for what it rewrites on every
# deploy. AIDE (0.17 and later) reads each path as a PCRE regex anchored at the start only, so a plain
# prefix also leaves out everything below it and every name that starts the same way: `(/|$)` makes a
# line match a whole folder name only.
# - /var/lib/openship minus the key folders of OPENSHIP_KEY_DIRS (the lookahead), which stay checked;
# - of /etc/letsencrypt, only the folders certbot rewrites when it issues or renews a certificate.
#   renewal/ (its confs can name hooks), renewal-hooks/ and cli.ini, which certbot runs or reads as
#   root, stay checked: a renewal rewrites one renewal/ conf per domain, a small churn;
# - the /etc/letsencrypt folder entry itself (the last line, not an exclude) stays checked without its
#   timestamps, as aide-common does for /etc (`/etc$ d VarDir`): every certbot run creates and deletes
#   /etc/letsencrypt/.certbot.lock, which changes the folder's mtime and ctime;
# - never all of /etc/openship: /etc/openship/ssh-keys stays checked.
# server-audit.sh (mon.aide_panel) looks for the /var/lib/openship line.
OPENSHIP_AIDE_EXCLUDES='!/var/lib/openship/(?!(ssh-keys|host-ssh)(/|$))
!/etc/openship/modules(/|$)
!/etc/openresty(/|$)
!/usr/local/openresty/nginx/conf(/|$)
!/etc/letsencrypt/(live|archive|csr|keys)(/|$)
/etc/letsencrypt$ d VarDir'

# aide_has_openship_excludes FILE: true when FILE already has every line of OPENSHIP_AIDE_EXCLUDES
aide_has_openship_excludes() {
    local line
    while IFS= read -r line; do
        grep -qxF -- "$line" "$1" 2>/dev/null || return 1
    done <<<"$OPENSHIP_AIDE_EXCLUDES"
}

step_aide() {
    yes_ "$INSTALL_AIDE" || return $SKIP_RC
    pkg_install aide aide-common || return 1
    local conf=/etc/aide/aide.conf.d/99_server-prep
    # New excludes don't drop the old entries from an existing baseline: its checks may list them as
    # removed until it is rebuilt. Rebuilding here would accept unreviewed changes, so ask the user.
    if [[ ${PANEL,,} == openship ]] && aide_baseline_exists && ! aide_has_openship_excludes "$conf"; then
        todo "AIDE now leaves out Openship's deploy files, but the existing baseline still lists them, so its next check may list them as removed. Review that check, then rebuild the baseline: sudo aideinit -y -f"
    fi
    {
        cat <<'EOF'
# Managed by server-prep.sh - exclude fast-changing container/app data
!/var/lib/docker
!/var/lib/containerd
!/data/coolify
!/etc/dokploy
!/var/lib/crowdsec
!/var/log
!/home
!/snap
!/var/snap
!/var/lib/snapd
!/swapfile
EOF
        if [[ ${PANEL,,} == openship ]]; then
            echo "# Openship rewrites these on every deploy; its SSH key folders, certbot's renewal settings and hooks stay checked,"
            echo "# and /etc/letsencrypt itself without its timestamps (certbot's lock file changes them on every run)"
            printf '%s\n' "$OPENSHIP_AIDE_EXCLUDES"
        fi
    } | write_file "$conf" 644
    if ! aide_baseline_exists && [[ $DRY_RUN -eq 0 ]]; then
        info "building the AIDE baseline in the background (takes a few minutes)"
        (umask 077; : > "$LOG_DIR/aideinit.log")   # 600 like the other logs (aideinit keeps its own umask)
        chmod 600 "$LOG_DIR/aideinit.log"
        nohup aideinit -y -f >> "$LOG_DIR/aideinit.log" 2>&1 &
        note "AIDE baseline started in background ($LOG_DIR/aideinit.log)"
        changed
    fi
    note "daily integrity check by aide-common"
    return 0
}

step_endlessh() {
    yes_ "$INSTALL_ENDLESSH" || return $SKIP_RC
    if [[ "$SSH_PORT" == "22" ]]; then note "SSH still uses 22"; return $SKIP_RC; fi
    if ss -Hltn "sport = :22" 2>/dev/null | grep -q .; then
        systemctl is-active --quiet endlessh 2>/dev/null && { note "endlessh already running"; return 0; }
        note "port 22 is still in use (SSH not moved yet?) - not installing"; return $SKIP_RC
    fi
    pkg_available endlessh || { note "endlessh package not available on this release"; return $SKIP_RC; }
    pkg_install endlessh || return 1
    write_file /etc/endlessh/config 644 <<'EOF'
Port 22
Delay 10000
MaxLineLength 32
MaxClients 4096
LogLevel 1
BindFamily 0
EOF
    # The packaged unit hides /run, which systemd 255 (Ubuntu 24.04) can't set up: endlessh then
    # exits at once with 226/NAMESPACE. Keep /var hidden and make the rest read-only instead.
    write_file /etc/systemd/system/endlessh.service.d/server-prep.conf 644 <<'EOF'
[Service]
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
PrivateUsers=false
InaccessiblePaths=
InaccessiblePaths=/var
ProtectSystem=strict
ProtectHome=yes
EOF
    run systemctl daemon-reload
    run systemctl enable endlessh
    run systemctl restart endlessh || { note "endlessh failed to start"; return 1; }
    # systemctl returns as soon as the process starts: check it really holds the port
    if [[ $DRY_RUN -eq 0 ]]; then
        local i
        for i in 1 2 3 4 5; do ss -Hltn "sport = :22" 2>/dev/null | grep -q . && break; sleep 1; done
        ss -Hltn "sport = :22" 2>/dev/null | grep -q . \
            || { note "endlessh does not listen on 22 (journalctl -u endlessh)"; return 1; }
    fi
    # Tagged as server-prep's, but only this step manages it: the firewall step never deletes it.
    run ufw allow 22/tcp comment "${UFW_TAG}endlessh tarpit"
    note "tarpit on port 22 (journalctl -u endlessh)"
    return 0
}

step_telegraf() {
    yes_ "$INSTALL_TELEGRAF" || return $SKIP_RC
    pkg_install curl gnupg || return 1
    # official repository, key checked against InfluxData's published fingerprint (on every run)
    local key=/etc/apt/keyrings/influxdata-archive.gpg
    apt_repo_key InfluxData https://repos.influxdata.com/influxdata-archive.key 24C975CBA61A024EE1B631787C3D57159FC2F927 \
        "$key" || return 1
    write_file /etc/apt/sources.list.d/influxdata.list 644 <<EOF
deb [signed-by=${key}] https://repos.influxdata.com/debian stable main
EOF
    # Ubuntu/ESM may ship an older telegraf: prefer the official one
    write_file /etc/apt/preferences.d/influxdata 644 <<'EOF'
Package: telegraf
Pin: origin repos.influxdata.com
Pin-Priority: 900
EOF
    if ! pkg_installed telegraf; then
        apt_update || { note "apt-get update failed"; return 1; }
        pkg_install telegraf || return 1
        # the package starts it with a sample config pointing to localhost:8086 - keep it off until configured
        run systemctl disable --now telegraf
        note "telegraf $(dpkg-query -W -f='${Version}' telegraf 2>/dev/null) installed, service left stopped"
        todo "Telegraf: configure it from telegraf.conf.example (in the release files, or extras/telegraf/ in the repo) and put its secrets in /etc/default/telegraf. The template reads Docker: run 'sudo usermod -aG docker telegraf' (root-equivalent access), or delete [[inputs.docker]] on a server without Docker, otherwise Telegraf does not start. Guide: ${PROJECT_URL}/blob/main/docs/monitoring.md. Test with: sudo -u telegraf bash -c \"set -a; . /etc/default/telegraf; telegraf --config /etc/telegraf/telegraf.conf --config-directory /etc/telegraf/telegraf.d --once --debug\" and look for 'Wrote batch' (the secrets are only loaded by the service, so a plain telegraf command would run with an empty token). Behind Cloudflare Access, 'Wrote batch' alone proves nothing: pass the guide's 204 test first, then check the data in the bucket. Then: sudo systemctl enable --now telegraf"
    else
        note "telegraf $(dpkg-query -W -f='${Version}' telegraf) already installed ($(systemctl is-active telegraf 2>/dev/null)) - configuration untouched"
    fi
    return 0
}

step_telegram() {
    yes_ "$TELEGRAM_ENABLE" || return $SKIP_RC
    # The answers file never holds the token: a re-run without one (--config /etc/server-prep/server-prep.conf
    # --yes) keeps the token already installed (#74). It is read here, never printed or logged: only
    # telegram.env and curl's stdin (server-prep-notify) get it.
    if [[ -z "$TELEGRAM_BOT_TOKEN" && -f "$CONF_DIR/telegram.env" ]]; then
        TELEGRAM_BOT_TOKEN="$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$CONF_DIR/telegram.env" 2>/dev/null | tail -n 1)"
        # a hand-edited telegram.env may quote it, which the scripts that source it accept
        [[ $TELEGRAM_BOT_TOKEN =~ ^\"(.*)\"$ || $TELEGRAM_BOT_TOKEN =~ ^\'(.*)\'$ ]] && TELEGRAM_BOT_TOKEN="${BASH_REMATCH[1]}"
        [[ -n "$TELEGRAM_BOT_TOKEN" ]] && note "bot token kept from $CONF_DIR/telegram.env"
    fi
    [[ -n "$TELEGRAM_BOT_TOKEN" ]] || { note "bot token missing: type it at the prompt (it is not saved in the answers) or set TELEGRAM_BOT_TOKEN"; return 1; }
    [[ -n "$TELEGRAM_CHAT_ID" ]] || { note "chat id missing: set TELEGRAM_CHAT_ID"; return 1; }
    # the token goes into a curl config line (url = "..."), whose errors are silenced: catch a bad paste here
    [[ $TELEGRAM_BOT_TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || { note "the bot token does not look like 123456:ABC-..."; return 1; }
    write_file "$CONF_DIR/telegram.env" 600 <<EOF
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}
TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID}
TELEGRAM_IGNORE_USERS="${TELEGRAM_IGNORE_USERS}"
EOF
    write_file /usr/local/sbin/server-prep-notify 755 <<'EOF'
#!/bin/bash
# Send a Telegram message: server-prep-notify "text"
# The bot URL holds the token: curl reads it on stdin (-K -), so it never shows in ps.
. /etc/server-prep/telegram.env || exit 0
printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TELEGRAM_BOT_TOKEN" |
    curl -fsS -m 10 -K - --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=$1" >/dev/null 2>&1
EOF
    write_file /usr/local/sbin/server-prep-ssh-alert 755 <<'EOF'
#!/bin/bash
# Called by pam_exec on SSH session open
[ "$PAM_TYPE" = "open_session" ] || exit 0
. /etc/server-prep/telegram.env 2>/dev/null || exit 0
for u in $TELEGRAM_IGNORE_USERS; do [ "$PAM_USER" = "$u" ] && exit 0; done
/usr/local/sbin/server-prep-notify "🔐 SSH login on $(hostname): ${PAM_USER} from ${PAM_RHOST:-?} at $(date '+%F %T %Z')" </dev/null >/dev/null 2>&1 &
exit 0
EOF
    if ! grep -q 'server-prep-ssh-alert' /etc/pam.d/sshd; then
        { cat /etc/pam.d/sshd; echo 'session optional pam_exec.so quiet /usr/local/sbin/server-prep-ssh-alert'; } | write_file /etc/pam.d/sshd 644
    fi
    write_file /usr/local/sbin/server-prep-daily-report 755 <<'EOF'
#!/bin/bash
# Daily security summary sent to Telegram
h=$(hostname)
up=$(uptime -p)
disk=$(df -h / | awk 'NR==2{print $5" used ("$4" free)"}')
mem=$(LC_ALL=C free -h | awk '/^Mem:/{print $7" available of "$2}')   # free translates "Mem:"
upd=$(apt-get -s dist-upgrade 2>/dev/null | grep -c '^Inst ')
reboot=$([ -f /var/run/reboot-required ] && echo "YES" || echo "no")
f2b=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Total banned/{gsub(/ /,"",$2);print $2}')
cs=$(cscli decisions list -o raw 2>/dev/null | tail -n +2 | wc -l)
failed=$(systemctl --failed --no-legend | awk '{print $2}' | tr '\n' ' ')
# rkhunter's cron job appends to its log (--appendlog) until the weekly logrotate: count the last scan only
rk=$([ -r /var/log/rkhunter.log ] && awk '/Info: Start date is/ {n = 0} /Warning:/ {n++} END {print n + 0}' /var/log/rkhunter.log)
aide=$(journalctl -u dailyaidecheck --since "24 hours ago" 2>/dev/null | grep -oE '(added|removed|changed) entries: [0-9]+' | tr '\n' ' ')
logins=$(journalctl --since "24 hours ago" SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sshd-session 2>/dev/null | grep -c 'Accepted publickey')
ctr=$(docker ps -q 2>/dev/null | wc -l)
/usr/local/sbin/server-prep-notify "📊 Daily report - ${h}
uptime: ${up}
disk: ${disk} | mem: ${mem}
updates pending: ${upd} | reboot needed: ${reboot}
SSH logins (24h): ${logins}
fail2ban total bans: ${f2b:--} | CrowdSec decisions: ${cs}
rkhunter warnings: ${rk:--} | AIDE: ${aide:-no report}
containers running: ${ctr}
failed units: ${failed:-none}"
EOF
    write_file /etc/systemd/system/server-prep-daily-report.service 644 <<'EOF'
[Unit]
Description=server-prep daily Telegram report
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/server-prep-daily-report
EOF
    write_file /etc/systemd/system/server-prep-daily-report.timer 644 <<'EOF'
[Unit]
Description=server-prep daily Telegram report
[Timer]
OnCalendar=*-*-* 09:00:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
    run systemctl daemon-reload
    run systemctl enable --now server-prep-daily-report.timer
    local sent="test message sent"
    if [[ $DRY_RUN -eq 0 ]] && ! /usr/local/sbin/server-prep-notify "✅ server-prep: Telegram alerts enabled on $(hostname)"; then
        sent="test message failed: check the bot token and the chat id"
    fi
    note "SSH login alerts (ignored users: ${TELEGRAM_IGNORE_USERS}) + daily report 09:00 - ${sent}"
    return 0
}

# cloudflared_repo: Cloudflare's official apt repository on a checked key, pinned at 900
cloudflared_repo() {
    pkg_install curl gnupg ca-certificates || return 1
    # key checked against Cloudflare's fingerprint ("CloudFlare Software Packaging 2025", the key served at
    # pkg.cloudflare.com/cloudflare-public-v2.gpg)
    apt_repo_key Cloudflare https://pkg.cloudflare.com/cloudflare-public-v2.gpg CC94B39C77AE7342A68B89628A682D308D4E5E73 \
        /etc/apt/keyrings/cloudflare-public-v2.gpg || return 1
    # another source for the same repository with another key would break every apt command. Removed only once the
    # key has passed: a failed download or check leaves the operator's working source in place.
    drop_other_sources pkg.cloudflare.com/cloudflared cloudflared.list || return 1
    write_file /etc/apt/sources.list.d/cloudflared.list 644 <<'EOF'
deb [signed-by=/etc/apt/keyrings/cloudflare-public-v2.gpg] https://pkg.cloudflare.com/cloudflared any main
EOF
    # Ubuntu/ESM may ship an older cloudflared: prefer the official one
    write_file /etc/apt/preferences.d/cloudflared 644 <<'EOF'
Package: cloudflared
Pin: origin pkg.cloudflare.com
Pin-Priority: 900
EOF
}

step_cloudflared() {
    [[ "$PANEL_ACCESS" == *cloudflared* ]] || return $SKIP_RC
    # cloudflared from Cloudflare's repository (an earlier run, which kept the key in /usr/share/keyrings, or
    # Cloudflare's guide): its key is checked and the repository pinned, as on a new install
    if pkg_from cloudflared pkg.cloudflare.com/cloudflared; then
        cloudflared_repo || { note "cloudflared left as it is - fix the cause, then re-run with --only cloudflared"; return 1; }
    fi
    if systemctl is-active --quiet cloudflared 2>/dev/null; then
        note "cloudflared tunnel service already running"
    elif [[ -z "$CLOUDFLARED_TOKEN" ]]; then
        todo "Install the Cloudflare Tunnel: create a tunnel in Zero Trust and run 'sudo cloudflared service install <TOKEN>'"
        note "no tunnel token given"; return $SKIP_RC
    else
        if ! have cloudflared; then
            cloudflared_repo || { note "cloudflared not installed: ${PANEL_LABEL} cannot use the tunnel yet"; return 1; }
            apt_update || warn "apt-get update failed, installing from the lists already on the server"
            pkg_install cloudflared || return 1
        fi
        run_secret "$CLOUDFLARED_TOKEN" cloudflared service install "$CLOUDFLARED_TOKEN" || { note "cloudflared service install failed"; return 1; }
        changed; note "cloudflared tunnel service installed"
    fi
    todo "Cloudflare Zero Trust -> your tunnel -> Public hostnames: ssh-${HOST_SHORT}.<domain> -> ssh://localhost:${SSH_PORT}; app hostnames -> http://localhost:80"
    todo "In ${PANEL_LABEL}: add this server with the tunnel SSH hostname (Coolify: server Configuration -> Cloudflare Tunnel)"
    return 0
}

SUID_LIST=""
step_suid() {
    local f owner lines=""
    while read -r f; do
        [[ -z "$f" ]] && continue
        owner="$(dpkg -S "$f" 2>/dev/null | cut -d: -f1 | head -1)"
        lines+="| \`$f\` | ${owner:-**not owned by any package - verify**} |"$'\n'
    done < <(find / -xdev \( -path /var/lib/docker -o -path /var/lib/containerd \) -prune -o -type f -perm -4000 -print 2>/dev/null | grep -vE '^/usr/bin/|^/bin/|^/sbin/|^/usr/sbin/|^/usr/lib|^/usr/libexec')
    SUID_LIST="$lines"
    note "listed in the report (review only, nothing changed)"
    return 0
}

# ----------------------------------------------------------------------------
# Rollback script & report
# ----------------------------------------------------------------------------
# Helpers for rollback.sh: they only print lines of the script, they run nothing.
rollback_cmd() {   # rollback_cmd CMD ARGS...: one indented command, each argument shell-quoted
    printf '   '
    printf ' %q' "$@"
    printf '\n'
}
rollback_say() {   # rollback_say TEXT: an echo of TEXT, single-quoted (TEXT can hold a quote)
    local q="'\\''"
    printf "echo '%s'\n" "${1//\'/$q}"
}
# rollback_step NAME [TEXT|ran]: step NAME changed something in this run, or failed part way,
# with TEXT in its notes when given. With "ran", it only has to have run without being skipped.
rollback_step() {
    local i res
    for i in "${!STEP_IDS[@]}"; do
        [[ ${STEP_IDS[$i]} == "$1" ]] || continue
        res="${STEP_RESULTS[$i]}"
        [[ ${2:-} == ran ]] && { [[ $res != SKIPPED ]]; return; }
        [[ ($res == CHANGED || $res == FAILED) && ${STEP_DETAILS[$i]} == *"${2:-}"* ]]
        return
    done
    return 1
}

write_rollback() {
    [[ $DRY_RUN -eq 1 ]] && return 0
    local rb="$BACKUP_DIR/rollback.sh" f p r ssh_files=0 f2b_files=0 endlessh=0 port22=0 drop_tarpit=0 allow="" old_ports=() ufw_files=()
    for f in "${CHANGED_FILES[@]}" "${NEW_FILES[@]}"; do
        [[ $f == /etc/ssh/sshd_config || $f == /etc/ssh/sshd_config.d/* ]] && ssh_files=1
        [[ $f == /etc/fail2ban/* ]] && f2b_files=1
    done
    # The UFW rules and default policies of before the run, when UFW was on then (step_firewall): what
    # the firewall step added and deleted, Endlessh's rule and phase B's deletes are all undone by the copy.
    if [[ $UFW_RULES_RESTORE -eq 1 ]]; then
        for f in /etc/ufw/user.rules /etc/ufw/user6.rules /etc/default/ufw; do
            [[ -f $BACKUP_DIR$f ]] && ! cmp -s "$BACKUP_DIR$f" "$f" && ufw_files+=("$f")
        done
    fi
    [[ " ${NEW_FILES[*]} " == *" /etc/systemd/system/endlessh.service.d/server-prep.conf "* ]] && endlessh=1
    # The restored SSH files are this run's backups, so sshd goes back to the ports it had before
    # the run. UFW, which this run left on, no longer allows them: phase B of the SSH step deleted
    # their temporary rules. Rebuild those rules (same sources, same comment) before SSH restarts.
    # step_ssh's list also has the ports of the Port lines it commented out, which the restored files
    # bring back even when preflight could not run sshd -T (CURRENT_SSH_PORTS is then 22).
    if [[ $ssh_files -eq 1 ]]; then
        for p in ${SSH_OLD_PORTS:-$CURRENT_SSH_PORTS}; do
            [[ $p == "$SSH_PORT" ]] && continue
            old_ports+=("$p")
            [[ $p == 22 ]] && port22=1
            r="$(ufw_allow_ssh "$p" server-prep-temp rollback_cmd)"
            [[ -n $r ]] && allow+="$r"$'\n'
        done
    fi
    # The Endlessh rule allows port 22 from anywhere: once Endlessh stops, it would let anyone reach
    # the old SSH on 22 and make the rules above useless. Delete it when they replace it.
    [[ $port22 -eq 1 && -n $allow ]] && drop_tarpit=1
    {
        echo "#!/bin/bash"
        echo "# Restore files changed by server-prep run ${TS}. Review before running!"
        # Printed before set -x and before any change, so the trace does not hide it.
        rollback_say "=== server-prep rollback of run ${TS} ==="
        rollback_say "Run this from the console (the provider web console, IPMI/KVM or a screen), not over SSH: SSH restarts with its old settings and an SSH session can drop or lock you out."
        rollback_say "It puts back the files this run changed and deletes the files it created."
        [[ ${#ufw_files[@]} -gt 0 ]] && rollback_say "UFW gets back the rules it had before this run: the rules the run added go, and the ones it deleted for earlier answers come back."
        if [[ ${#old_ports[@]} -gt 0 ]]; then
            rollback_say "SSH goes back to port(s) ${old_ports[*]}."
            if [[ $endlessh -eq 1 ]]; then
                rollback_say "Endlessh stops first: this run put it on port 22."
            elif [[ $port22 -eq 1 ]]; then
                rollback_say "If Endlessh is on (another run put it on port 22), it stops first."
            fi
            if [[ $drop_tarpit -eq 1 ]]; then
                rollback_say "UFW allows it first, from the same addresses as the run's SSH rule, and deletes the Endlessh rule (endlessh tarpit), which allowed port 22 from anywhere."
            elif [[ -n $allow ]]; then
                rollback_say "UFW allows it first, from the same addresses as the run's SSH rule."
            else
                rollback_say "UFW gets no rule for it: the run's SSH rule allowed only the Cloudflare Tunnel."
                [[ $port22 -eq 1 ]] && rollback_say "If UFW has the Endlessh rule (endlessh tarpit), port 22 stays open to everyone: delete it once you have another way in (sudo ufw status numbered, then sudo ufw delete <number>)."
            fi
            [[ $PANEL_ACCESS == *cloudflared* ]] && rollback_say "A Cloudflare Tunnel SSH hostname still sends SSH to port ${SSH_PORT}: point it to port ${old_ports[0]} in Zero Trust."
        fi
        if [[ $ssh_files -eq 1 && -n $PANEL && ${PANEL,,} != none ]]; then
            rollback_say "${PANEL_LABEL} loses its SSH access to this server: its port, root login and key go back to the old ones."
        fi
        # What this run may have changed outside the files it tracked, step by step
        rollback_say "It does NOT undo:"
        rollback_say "  - installed packages, and services it turned on or off"
        [[ ${#ufw_files[@]} -eq 0 ]] && rollback_say "  - UFW stays on, with every rule this run added (sudo ufw status numbered)"
        rollback_say "  - the ufw-docker rules in /etc/ufw/after.rules and after6.rules"
        [[ $endlessh -eq 1 && $drop_tarpit -eq 0 && $port22 -eq 0 && ${#ufw_files[@]} -eq 0 ]] &&
            rollback_say "  - the Endlessh rule that allows port 22 from anywhere"
        # "ufw status numbered" lists no rule while UFW is off, so the delete below finds nothing then.
        [[ $drop_tarpit -eq 1 ]] && rollback_say "  - the Endlessh rule (endlessh tarpit) if UFW is off now: it allows port 22 from anywhere again once UFW is on (sudo ufw show added)"
        rollback_step users && rollback_say "  - users it created or added to the sudo group"
        rollback_step update 'timezone ' && rollback_say "  - the timezone"
        rollback_step services && rollback_say "  - Ctrl-Alt-Del turned off"
        [[ " ${MANUAL_TODO[*]} " == *"switch to headless mode"* ]] &&
            rollback_say "  - the boot without the desktop (sudo systemctl set-default graphical.target)"
        rollback_step laptop && rollback_say "  - sleep, suspend and hibernate turned off"
        [[ " ${CHANGED_FILES[*]} ${NEW_FILES[*]} " == *" /etc/fstab "* ]] &&
            rollback_say "  - the swap file /swapfile: it stays on until the next reboot (then sudo rm /swapfile)"
        rollback_step sysctl && rollback_say "  - kernel settings (sysctl): the ones only this run set stay until the next reboot"
        rollback_step auditd && rollback_say "  - the auditd rules: they stay loaded until the next reboot"
        { rollback_step aide || rollback_step rkhunter; } && rollback_say "  - the AIDE and rkhunter baselines (their databases)"
        [[ -n ${CROWDSEC_ENROLL_KEY:-} ]] && rollback_step ips ran && rollback_say "  - the CrowdSec console enrollment (app.crowdsec.net)"
        rollback_step cloudflared && rollback_say "  - the cloudflared tunnel service it installed"
        # Waits only on a terminal: a run from a script or a unit never blocks here.
        echo "if [ -t 0 ]; then read -r -p 'Press Enter to roll back, or Ctrl-C to stop: ' _; fi"
        echo "set -x"
        # the UFW files before the ufw commands below, which add to them
        for f in "${CHANGED_FILES[@]}" "${ufw_files[@]}"; do echo "cp -a '$BACKUP_DIR$f' '$f'"; done
        for f in "${NEW_FILES[@]}"; do echo "rm -f '$f'"; done
        echo "systemctl daemon-reload"
        # SSH goes back to its old port, often 22, where Endlessh may be: this run's (its config is
        # deleted above, so it would fall back to its own default port), or another run's.
        if [[ $endlessh -eq 1 ]]; then
            echo "systemctl disable --now endlessh 2>/dev/null"
        elif [[ $port22 -eq 1 ]]; then
            echo "if systemctl is-active --quiet endlessh 2>/dev/null || systemctl is-enabled --quiet endlessh 2>/dev/null; then systemctl disable --now endlessh; fi"
        fi
        echo "sysctl --system >/dev/null"
        # fail2ban reads its files only when it starts: without a restart, it keeps this run's jail.local
        # and zz-server-prep.local (whitelist, port) until the next one. Before sshd -t, which can stop the script.
        [[ $f2b_files -eq 1 ]] && echo "systemctl try-restart fail2ban 2>/dev/null"
        if [[ -n $allow ]]; then
            echo "if command -v ufw >/dev/null 2>&1; then"
            printf '%s' "$allow"
            # highest number first, as phase B of the SSH step does: a delete renumbers the rules after it
            [[ $drop_tarpit -eq 1 ]] && cat <<'EOF'
    for n in $(ufw status numbered 2>/dev/null | grep 'endlessh tarpit' | sed -E 's/^\[ *([0-9]+)\].*/\1/' | sort -rn); do ufw --force delete "$n"; done
EOF
            echo "fi"
        fi
        # A failed restart would leave no sshd at all: check the restored files first, as the SSH step
        # does. sshd -t needs /run/sshd, which a socket-started sshd may not have made yet.
        echo "mkdir -p -m 0755 /run/sshd"
        echo "sshd -t || { echo 'SSH is not restarted: sshd -t rejects the restored SSH configuration, so SSH keeps running as it is. Fix /etc/ssh until sudo sshd -t passes, then restart SSH.' >&2; exit 1; }"
        echo "if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then systemctl stop ssh.service; systemctl reset-failed ssh.socket; systemctl restart ssh.socket; systemctl start ssh.service; else systemctl restart ssh 2>/dev/null || systemctl restart sshd; fi"
        echo "ufw reload 2>/dev/null"
        echo "systemctl try-restart crowdsec-firewall-bouncer 2>/dev/null   # a UFW reload drops its DOCKER-USER rule"
        echo "set +x"
        rollback_say "Rollback done. Test a new SSH login before you leave the console."
    } > "$rb"
    chmod 700 "$rb"
}

# Written by the sudo user, never root, with an empty environment (no exported token).
copy_to_sudo_home() {   # copy_to_sudo_home FILE, mode 600; a failure only warns
    local d; [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]] && d="$(getent passwd "$SUDO_USER" | cut -d: -f6)" &&
        [[ -d $d ]] || return 0
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin runuser -u "$SUDO_USER" -- sh -c 'rm -f -- "$1" && umask 077 && cat > "$1"' sh "$d/${1##*/}" < "$1" ||
        warn "No copy in ~$SUDO_USER/"
}

write_report() {
    local i
    compute_root_sources   # users and ssh may not have run; the JSON report shows the same
    {
        echo "# Server preparation report - ${HOST_SHORT}"
        echo
        echo "| | |"
        echo "|---|---|"
        echo "| Date | $(date -Is) |"
        echo "| Host | $(hostname) |"
        echo "| OS | ${OS_PRETTY} (kernel $(uname -r)) |"
        echo "| Local IP | ${LOCAL_IP:-?} |"
        echo "| Mode | $([[ $DRY_RUN -eq 1 ]] && echo 'dry-run (nothing changed)' || echo applied) |"
        echo "| server-prep | v${PREP_VERSION} |"
        echo "| Log | \`${LOG_FILE}\` |"
        echo "| Backups | \`${BACKUP_DIR}\` (rollback: \`${BACKUP_DIR}/rollback.sh\`) |"
        echo
        echo "## Settings used"
        echo
        echo "| Setting | Value |"
        echo "|---|---|"
        echo "| Admin user | ${ADMIN_USER} |"
        echo "| SSH port | ${SSH_PORT} (before: ${CURRENT_SSH_PORTS}) |"
        echo "| Panel | ${PANEL:-none} - access: ${PANEL_ACCESS:-none} ${PANEL_IP:+(server ${PANEL_IP})} |"
        echo "| Root SSH allowed from | ${ROOT_SOURCES[*]:-nowhere} |"
        echo "| SSH allowed from | ${ADMIN_IPS:-tunnel/tailnet only} |"
        echo "| Web 80/443 public | ${EXPOSE_WEB} |"
        echo "| Extra ports | ${EXTRA_PORTS:-none} |"
        echo "| fail2ban / CrowdSec | ${INSTALL_FAIL2BAN} / ${INSTALL_CROWDSEC} |"
        echo "| Telegram | ${TELEGRAM_ENABLE} |"
        echo
        echo "## What was done"
        echo
        echo "| # | Step | Result | Details |"
        echo "|---|---|---|---|"
        for i in "${!STEP_NAMES[@]}"; do
            printf '| %d | %s | %s | %s |\n' "$((i+1))" "${STEP_NAMES[$i]}" "${STEP_RESULTS[$i]}" "${STEP_DETAILS[$i]//|/\\|}"
        done
        echo
        if [[ -n "$AUDIT_BEFORE" && -n "$AUDIT_AFTER" ]]; then
            echo "## Audit before / after (server-audit.sh)"
            echo
            local pb pa fb fa
            pb=$(awk -F'\t' '$2=="PASS"' "$AUDIT_BEFORE" | wc -l); pa=$(awk -F'\t' '$2=="PASS"' "$AUDIT_AFTER" | wc -l)
            fb=$(awk -F'\t' '$2=="FAIL"' "$AUDIT_BEFORE" | wc -l); fa=$(awk -F'\t' '$2=="FAIL"' "$AUDIT_AFTER" | wc -l)
            echo "PASS ${pb} -> **${pa}** · FAIL ${fb} -> **${fa}**"
            echo
            echo "| Check | Before | After | Result now |"
            echo "|---|---|---|---|"
            awk -F'\t' 'NR==FNR { b[$1]=$2; next }
                        $2 != "INFO" {
                            before = ($1 in b) ? b[$1] : "-"
                            mark = (before != $2) ? "**" $2 "**" : $2
                            gsub(/\|/, "\\|", $4)
                            printf "| %s | %s | %s | %s |\n", $3, before, mark, $4
                        }' "$AUDIT_BEFORE" "$AUDIT_AFTER"
            echo
        fi
        echo "## Firewall"
        echo
        echo '```'
        ufw_status verbose 2>/dev/null || echo "ufw status unavailable"   # English, like the audit above
        echo '```'
        echo
        echo "## Listening ports"
        echo
        echo '```'
        ss -H -ltnp 2>/dev/null | awk '{print $4, $6}' | sort -u
        echo '```'
        echo
        if [[ ${#CHANGED_FILES[@]} -gt 0 || ${#NEW_FILES[@]} -gt 0 ]]; then
            echo "## Files"
            echo
            for i in "${CHANGED_FILES[@]}"; do echo "- modified: \`$i\` (backup: \`${BACKUP_DIR}${i}\`)"; done
            for i in "${NEW_FILES[@]}"; do echo "- created: \`$i\`"; done
            echo
        fi
        if [[ -n "$SUID_LIST" ]]; then
            echo "## SUID files outside standard paths (review)"
            echo
            echo "| File | Package |"
            echo "|---|---|"
            printf '%s' "$SUID_LIST"
            echo
        fi
        echo "## Connect this server to ${PANEL_LABEL}"
        echo
        echo "1. In ${PANEL_LABEL}, add a new server$([[ ${PANEL,,} == coolify ]] && echo ' (**Servers -> + Add**)'):"
        if [[ "$PANEL_ACCESS" == *cloudflared* ]]; then
            echo "   - IP/Domain: the tunnel SSH hostname (e.g. \`ssh-${HOST_SHORT}.<your-domain>\`), then enable the panel's Cloudflare Tunnel option if it has one (Coolify: server configuration)"
        fi
        if [[ "$PANEL_ACCESS" == *tailscale* ]]; then
            echo "   - or IP: the Tailscale IP of this server ($(tailscale_ipv4)) - the panel server must be in the same tailnet"
        fi
        if [[ "$PANEL_ACCESS" == *public* ]]; then
            echo "   - IP: this server's public IP (panel server ${PANEL_IP} is the only allowed source)"
        fi
        echo "   - User: \`root\` · Port: \`${SSH_PORT}\` · Private key: the one whose public key was installed"
        echo "2. **Validate** the server in the panel: it checks Docker and installs its reverse proxy on 80/443."
        echo "3. Deploy an application; expose it through the tunnel (Cloudflare public hostname -> \`http://localhost:80\`)$([[ $EXPOSE_WEB == yes ]] && echo ' or directly on 80/443')."
        echo
        if [[ ${#MANUAL_TODO[@]} -gt 0 ]]; then
            echo "## Still to do by hand"
            echo
            for i in "${MANUAL_TODO[@]}"; do echo "- [ ] $i"; done
            echo
        fi
        echo "## Useful commands"
        echo
        echo '```'
        echo "sudo ufw status numbered                 # firewall rules"
        echo "sudo fail2ban-client status sshd         # fail2ban bans"
        echo "sudo cscli decisions list                # CrowdSec bans"
        echo "sudo cscli metrics                       # CrowdSec activity"
        echo "sudo ausearch -k sshd -i                 # audit trail (keys: identity sudoers sshd docker_cfg cron firewall)"
        echo "sudo tail -f /var/log/sudo.log           # sudo history"
        echo "sudo journalctl -u endlessh -f           # tarpit"
        echo "sudo ./server-audit.sh --md audit.md     # re-run the audit"
        echo '```'
    } > "$REPORT_FILE"
    chmod 600 "$REPORT_FILE"
    copy_to_sudo_home "$REPORT_FILE"
}

# Copied from server-audit.sh (this script stays standalone).
json_esc() {
    local s="$1"
    s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/}
    printf '%s' "$s"
}
# JSON helpers. jstr also drops the control characters json_esc leaves.
jstr() { local s; s="$(json_esc "$1")"; printf '"%s"' "${s//[[:cntrl:]]/}"; }
jlist() { local i s=""; for i in "$@"; do s+=,$(jstr "$i"); done; printf '[%s]' "${s#,}"; }
jwords() { local w; read -r -d '' -a w <<<"${1//,/ }"; jlist "${w[@]}"; }
jbool() { yes_ "$1" && printf true || printf false; }
result_id() {   # the only map from run_step results to stable values
    case "$1" in CHANGED) printf changed ;; "OK (already)") printf already_ok ;; SKIPPED) printf skipped ;;
        "WOULD CHANGE") printf would_change ;; *) printf failed ;; esac
}
audit_counts() {   # null without an audit
    [[ -s "$1" ]] || { printf null; return 0; }
    awk -F'\t' '{n[$2]++} END {printf "{\"pass\":%d,\"warn\":%d,\"fail\":%d}", n["PASS"], n["WARN"], n["FAIL"]}' "$1"
}

# The report for scripts and agents: no token, no key. A failed write only warns and leaves no partial file.
write_report_json() {
    local json="${REPORT_FILE%.md}.json" i d id b a t m p=null ports="" steps="" chk="" mod="" bak=null rb=null w
    read -r -d '' -a w <<<"${CURRENT_SSH_PORTS:-}"
    for i in "${w[@]}"; do [[ $i =~ ^[0-9]{1,5}$ ]] && ports+=",$((10#$i))"; done
    [[ $SSH_PORT =~ ^[0-9]{1,5}$ ]] && p=$((10#$SSH_PORT))
    compute_root_sources   # users and ssh may not have run
    for i in "${!STEP_NAMES[@]}"; do
        d="${STEP_DETAILS[$i]}"; [[ $d == - ]] && d=""
        steps+=",{\"name\":$(jstr "${STEP_IDS[$i]:-}"),\"title\":$(jstr "${STEP_NAMES[$i]}")"
        steps+=",\"result\":\"$(result_id "${STEP_RESULTS[$i]}")\",\"details\":$(jstr "$d")}"
    done
    # as in the Markdown; \037 is not IFS whitespace, so empty fields stay
    if [[ -s "$AUDIT_BEFORE" && -s "$AUDIT_AFTER" ]]; then
        while IFS=$'\037' read -r id b a t m; do
            [[ -n $b ]] && b="$(jstr "$b")" || b=null
            chk+=",{\"id\":$(jstr "$id"),\"title\":$(jstr "$t"),\"before\":$b,\"after\":$(jstr "$a"),\"message\":$(jstr "$m")}"
        done < <(awk -F'\t' -v OFS=$'\037' 'NR==FNR {b[$1]=$2; next} {p=($1 in b)?b[$1]:""} $2!="INFO" && p!=$2 {print $1,p,$2,$3,$4}' \
            "$AUDIT_BEFORE" "$AUDIT_AFTER")
    fi
    for i in "${CHANGED_FILES[@]}"; do mod+=",{\"path\":$(jstr "$i"),\"backup\":$(jstr "$BACKUP_DIR$i")}"; done
    [[ -d "$BACKUP_DIR" ]] && bak="$(jstr "$BACKUP_DIR")"   # none in a dry run
    [[ -f "$BACKUP_DIR/rollback.sh" ]] && rb="$(jstr "$BACKUP_DIR/rollback.sh")"
    # a link planted at the name (non-root dry run in a shared folder) is removed, and noclobber
    # makes the write fail rather than follow one put back in between
    ( umask 077; rm -f -- "$json"; set -C
      { printf '{"tool":"server-prep","schema_version":1,"version":%s,"mode":"%s","date":%s,"host":%s,"os":%s,"kernel":%s,"local_ip":%s,' \
        "$(jstr "$PREP_VERSION")" "$([[ $DRY_RUN -eq 1 ]] && echo dry-run || echo applied)" "$(jstr "$(date -Is)")" \
        "$(jstr "$(hostname)")" "$(jstr "${OS_PRETTY:-}")" "$(jstr "$(uname -r)")" "$(jstr "${LOCAL_IP:-}")"
        printf '"settings":{"admin_user":%s,"ssh_port":%s,"ssh_port_before":[%s],"panel":%s,"panel_access":%s,"panel_ip":%s,' \
        "$(jstr "$ADMIN_USER")" "$p" "${ports#,}" "$(jstr "$PANEL")" "$(jwords "$PANEL_ACCESS")" "$(jstr "$PANEL_IP")"
        printf '"root_ssh_from":%s,"admin_ips":%s,"expose_web":%s,"extra_ports":%s,"fail2ban":%s,"crowdsec":%s,"telegram":%s},' \
        "$(jlist "${ROOT_SOURCES[@]}")" "$(jwords "$ADMIN_IPS")" "$(jbool "$EXPOSE_WEB")" "$(jwords "$EXTRA_PORTS")" \
        "$(jbool "$INSTALL_FAIL2BAN")" "$(jbool "$INSTALL_CROWDSEC")" "$(jbool "$TELEGRAM_ENABLE")"
        printf '"steps":[%s],"audit":{"before":%s,"after":%s,"changed":[%s]},"files":{"modified":[%s],"created":%s},"todo":%s,' \
        "${steps#,}" "$(audit_counts "$AUDIT_BEFORE")" "$(audit_counts "$AUDIT_AFTER")" "${chk#,}" "${mod#,}" \
        "$(jlist "${NEW_FILES[@]}")" "$(jlist "${MANUAL_TODO[@]}")"
        printf '"paths":{"report":%s,"log":%s,"backups":%s,"rollback":%s}}\n' \
        "$(jstr "$REPORT_FILE")" "$(jstr "$LOG_FILE")" "$bak" "$rb"
      } > "$json" ) 2>/dev/null || { rm -f -- "$json" 2>/dev/null; warn "JSON report not written: $json"; return 0; }
    chmod 600 "$json"
    copy_to_sudo_home "$json"
    return 0
}

# ============================================================================
# Main
# ============================================================================
main() {
    preflight
    echo "${C_B}${C_BOLD}server-prep v${PREP_VERSION}${C_0} - ${HOST_SHORT} - ${OS_PRETTY}"
    intro
    questions
    summary_and_confirm
    save_answers

    run_audit before

    run_step update      "System update & base packages"     step_update
    run_step users       "Users & SSH keys (admin, panel)"   step_users
    run_step docker      "Docker CE"                         step_docker
    run_step firewall    "Firewall (UFW + Docker)"           step_firewall
    run_step ssh         "SSH security"                      step_ssh
    run_step ips         "Intrusion prevention"              step_ips
    run_step unattended  "Automatic security updates"        step_unattended
    run_step sysctl      "Kernel & network settings"         step_sysctl
    run_step auth        "Sudo logging & password policy"    step_auth
    run_step services    "Unneeded services"                 step_services
    run_step laptop      "Laptop server mode"                step_laptop
    run_step logging     "Journald & swap"                   step_logging
    run_step auditd      "auditd"                            step_auditd
    run_step rkhunter    "rkhunter"                          step_rkhunter
    run_step aide        "AIDE"                              step_aide
    run_step endlessh    "Endlessh tarpit"                   step_endlessh
    run_step telegraf    "Telegraf (metrics agent)"          step_telegraf
    run_step telegram    "Telegram alerts"                   step_telegram
    run_step cloudflared "Cloudflare Tunnel"                 step_cloudflared
    run_step suid        "SUID review"                       step_suid

    run_audit after
    write_rollback
    write_report
    write_report_json

    title "Done"
    local i result
    for i in "${!STEP_NAMES[@]}"; do
        printf '  %-36s %s\n' "${STEP_NAMES[$i]}" "${STEP_RESULTS[$i]}"
    done
    echo
    echo "  Report:  ${REPORT_FILE}"
    [[ -f ${REPORT_FILE%.md}.json ]] && echo "  JSON:    ${REPORT_FILE%.md}.json"
    [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]] && echo "           (copies in ~${SUDO_USER}/)"
    echo "  Log:     ${LOG_FILE}"
    if [[ ${#MANUAL_TODO[@]} -gt 0 ]]; then
        echo; echo "${C_Y}  To do by hand:${C_0}"
        for i in "${MANUAL_TODO[@]}"; do echo "   - $i"; done
    fi

    for result in "${STEP_RESULTS[@]}"; do
        [[ "$result" == "FAILED" ]] && return 1
    done
    return 0
}

# Run only when executed, so the test can load the functions without starting a run.
if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
    main "$@"
    exit $?
fi
