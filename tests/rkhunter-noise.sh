#!/usr/bin/env bash
# shellcheck disable=SC2034
# Tests the warnings rkhunter gave on every scan of a clean server (issue #257): the daily Telegram report's
# count on sample logs (the last scan only), the audit's rkhunter_noise (mon.rkhunter_config) on sample files,
# and the rkhunter.conf.local that step_rkhunter writes, with and without server-prep's root access block.
# Also tests what would let rkhunter download as root (CVE-2026-141142, issue #281): the audit's
# rkhunter_download (mon.rkhunter_download) on sample files, and WEB_CMD=/bin/false in that file.
# No root needed and nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'chmod -R u+rw "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

fail() { printf 'not ok: %s\n' "$*"; exit 1; }

# ---------------------------------------------------------------------------
# The daily report: the rk= line of server-prep-daily-report, run on a sample log.
# ---------------------------------------------------------------------------
rk_line="$(grep -E '^rk=.*/var/log/rkhunter\.log' "$SCRIPT_DIR/server-prep.sh")"
[[ $(grep -c . <<<"$rk_line") -eq 1 ]] || fail "report: want one rk= line in server-prep.sh, found: $rk_line"
grep -qF 'rkhunter warnings: ${rk:--}' "$SCRIPT_DIR/server-prep.sh" || fail "report: the message no longer shows \${rk:--}"
LOG="$tmp/rkhunter.log"
rk_line="${rk_line//\/var\/log\/rkhunter.log/$LOG}"

# expect_count LABEL WANT   (writes nothing: set up $LOG first)
expect_count() {
    local rk=""
    eval "$rk_line"
    [[ ${rk:--} == "$2" ]] || fail "report: $1 shows '${rk:--}', want '$2'"
    printf 'ok: report: %s shows rkhunter warnings: %s\n' "$1" "$2"
}

# One scan as rkhunter --cronjob --report-warnings-only --appendlog logs it: WARNINGS lines of warnings.
scan() {
    local i
    printf '[06:25:01] Running Rootkit Hunter version 1.4.6 on web-01\n'
    printf '[06:25:01] Info: Start date is Thu Dec 10 06:25:01 UTC 2026\n'
    printf '[06:25:02] Checking for hidden files and directories [ Warning ]\n'
    for ((i = 1; i <= $1; i++)); do
        printf '[06:25:02] Warning: Hidden file found: /etc/.hidden%s: ASCII text\n' "$i"
        printf '           Continuation line of the warning\n'
    done
    printf '[06:26:40] System checks summary\n'
    printf '[06:26:40] Info: End date is Thu Dec 10 06:26:40 UTC 2026\n'
}

{ scan 3; scan 3; } > "$LOG"
expect_count 'two appended scans of 3 warnings' 3
{ scan 3; scan 3; scan 0; } > "$LOG"
expect_count 'a clean last scan after two with warnings' 0
{ scan 0; scan 2; } > "$LOG"
expect_count 'a clean scan, then one with 2 warnings' 2
scan 1 > "$LOG"
expect_count 'one scan of 1 warning' 1
: > "$LOG"
expect_count 'an empty log' 0
rm -f "$LOG"
expect_count 'no log' -
if [[ $(id -u) -ne 0 ]]; then
    scan 3 > "$LOG"; chmod 000 "$LOG"
    expect_count 'a log it cannot read' -
    rm -f "$LOG"
fi

# ---------------------------------------------------------------------------
# The audit: server-audit.sh runs its checks on load, so it cannot be sourced: load only the function.
# ---------------------------------------------------------------------------
eval "$(sed -n '/^rkhunter_noise() {/,/^}/p' "$SCRIPT_DIR/server-audit.sh")"
declare -F rkhunter_noise >/dev/null || fail "rkhunter_noise not found in server-audit.sh"
eval "$(sed -n '/^rkhunter_download() {/,/^}/p' "$SCRIPT_DIR/server-audit.sh")"
declare -F rkhunter_download >/dev/null || fail "rkhunter_download not found in server-audit.sh"
eval "$(sed -n '/^rkhunter_download_fix() {/,/^}/p' "$SCRIPT_DIR/server-audit.sh")"
declare -F rkhunter_download_fix >/dev/null || fail "rkhunter_download_fix not found in server-audit.sh"

BLOCK='# BEGIN server-prep root access
Match Address 100.64.0.0/10
    PermitRootLogin prohibit-password
# END server-prep root access'
# Debian's and Ubuntu's sshd_config: PermitRootLogin commented out, the drop-ins first.
STOCK='Include /etc/ssh/sshd_config.d/*.conf
#PermitRootLogin prohibit-password
KbdInteractiveAuthentication no'

# sample ROOT: an empty fake / with the package's rkhunter.conf (ALLOW_SSH_ROOT_USER commented out)
sample() {
    rm -rf "$tmp/root"
    mkdir -p "$tmp/root/etc/ssh"
    printf '#ALLOW_SSH_ROOT_USER=no\nALLOWHIDDENFILE=/etc/.java\n' > "$tmp/root/etc/rkhunter.conf"
}
# expect_noise LABEL WANT_TEXT
expect_noise() {
    local out
    out="$(rkhunter_noise "$tmp/root")"
    [[ $out == "$2" ]] || fail "audit: $1 gives '$out', want '$2'"
    printf 'ok: audit: %s gives %s\n' "$1" "${out:-nothing}"
}
NOT_SET='no PermitRootLogin line in /etc/ssh/sshd_config (rkhunter reads only that file), ALLOW_SSH_ROOT_USER is'

# What the step wrote before the fix, on a Debian 13 server without a panel: the 3 warnings of the issue.
sample
printf '%s\n' "$STOCK" > "$tmp/root/etc/ssh/sshd_config"
printf 'ALLOW_SSH_ROOT_USER=prohibit-password\n' > "$tmp/root/etc/rkhunter.conf.local"
: > "$tmp/root/etc/.updated"; : > "$tmp/root/etc/.resolv.conf.systemd-resolved.bak"
expect_noise 'the old settings without a panel' "$NOT_SET prohibit-password
hidden file /etc/.updated is not in ALLOWHIDDENFILE
hidden file /etc/.resolv.conf.systemd-resolved.bak is not in ALLOWHIDDENFILE"
# rkhunter's own default when no file sets it is "no"
printf '' > "$tmp/root/etc/rkhunter.conf.local"
rm -f "$tmp/root/etc/.updated" "$tmp/root/etc/.resolv.conf.systemd-resolved.bak"
expect_noise 'no ALLOW_SSH_ROOT_USER anywhere' "$NOT_SET no"
printf 'ALLOW_SSH_ROOT_USER=unset\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_noise 'ALLOW_SSH_ROOT_USER=unset without a line' ''
# with the panel's block: its line is the last one, and must match
printf '%s\n\n%s\n' "$STOCK" "$BLOCK" > "$tmp/root/etc/ssh/sshd_config"
expect_noise 'the block and ALLOW_SSH_ROOT_USER=unset' 'PermitRootLogin is prohibit-password in /etc/ssh/sshd_config, ALLOW_SSH_ROOT_USER is unset'
printf 'ALLOW_SSH_ROOT_USER="Prohibit-Password"\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_noise 'the block and ALLOW_SSH_ROOT_USER="Prohibit-Password" (quotes, case)' ''
# rkhunter takes the last value of rkhunter.conf, rkhunter.conf.local, then rkhunter.d/*.conf
mkdir -p "$tmp/root/etc/rkhunter.d"
printf 'ALLOW_SSH_ROOT_USER=no\n' > "$tmp/root/etc/rkhunter.d/local.conf"
expect_noise 'rkhunter.d/ sets another value last' 'PermitRootLogin is prohibit-password in /etc/ssh/sshd_config, ALLOW_SSH_ROOT_USER is no'
rm -r "$tmp/root/etc/rkhunter.d"
# the last PermitRootLogin line counts, whatever its case, with = or spaces
printf 'PERMITROOTLOGIN=yes # comment\n' >> "$tmp/root/etc/ssh/sshd_config"
expect_noise 'a later PERMITROOTLOGIN=yes' 'PermitRootLogin is yes in /etc/ssh/sshd_config, ALLOW_SSH_ROOT_USER is prohibit-password'
# a quoted value: sshd takes it, rkhunter keeps the quotes, so no ALLOW_SSH_ROOT_USER can match it
printf 'PermitRootLogin "no"\n' >> "$tmp/root/etc/ssh/sshd_config"
expect_noise 'a later quoted PermitRootLogin "no"' 'PermitRootLogin is "no" in /etc/ssh/sshd_config, ALLOW_SSH_ROOT_USER is prohibit-password'
# no sshd_config (no openssh-server): rkhunter has nothing to compare
rm -f "$tmp/root/etc/ssh/sshd_config"
expect_noise 'no sshd_config' ''
# the hidden files: listed when they exist and no ALLOWHIDDENFILE names them; wildcards count
sample
: > "$tmp/root/etc/.updated"
printf 'ALLOW_SSH_ROOT_USER=unset\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_noise '/etc/.updated, not whitelisted' 'hidden file /etc/.updated is not in ALLOWHIDDENFILE'
printf 'ALLOW_SSH_ROOT_USER=unset\nALLOWHIDDENFILE="/etc/.upd*"\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_noise '/etc/.updated and ALLOWHIDDENFILE="/etc/.upd*"' ''
printf 'ALLOW_SSH_ROOT_USER=unset\nALLOWHIDDENFILE=/etc/.java /etc/.updated\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_noise '/etc/.updated in a space-separated ALLOWHIDDENFILE' ''

# CVE-2026-141142 (issue #281): the audit warns when rkhunter can download as root.
# expect_download LABEL WANT_TEXT
expect_download() {
    local out
    out="$(rkhunter_download "$tmp/root")"
    [[ $out == "$2" ]] || fail "audit: $1 gives '$out', want '$2'"
    printf 'ok: audit: %s gives %s\n' "$1" "${out:-nothing}"
}
download_sample() {   # download_sample: the package's lock, the weekly update off
    rm -rf "$tmp/root"
    mkdir -p "$tmp/root/etc/default"
    printf 'WEB_CMD=/bin/false\n' > "$tmp/root/etc/rkhunter.conf"
    printf 'CRON_DB_UPDATE="false"\n' > "$tmp/root/etc/default/rkhunter"
}
EMPTY_CMD='WEB_CMD is empty, not /bin/false: rkhunter --update would use wget or curl'
download_sample
expect_download 'the packaged WEB_CMD=/bin/false and CRON_DB_UPDATE="false"' ''
printf 'WEB_CMD=""\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_download 'WEB_CMD="" in rkhunter.conf.local (what the step wrote before the fix)' "$EMPTY_CMD"
printf 'WEB_CMD="/bin/false"\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_download 'WEB_CMD="/bin/false" (quotes)' ''
printf 'WEB_CMD=/bin/false  # locked\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_download 'WEB_CMD=/bin/false with a comment after it' ''
# The fix hint (rkhunter_download_fix): re-running the step, unless a WEB_CMD line in rkhunter.d/ is what wins.
# expect_fix LABEL WANT_TEXT
FIX='sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only rkhunter --yes'
expect_fix() {
    local out
    out="$(rkhunter_download_fix "$tmp/root" "$FIX")"
    [[ $out == "$2" ]] || fail "audit fix: $1 gives '$out', want '$2'"
    printf 'ok: audit fix: %s\n' "$1"
}
expect_fix 'WEB_CMD="/bin/false" in rkhunter.conf.local' "$FIX"
printf 'WEB_CMD=""\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_fix 'WEB_CMD="" in rkhunter.conf.local: the step fixes it' "$FIX"
mkdir -p "$tmp/root/etc/rkhunter.d"
printf 'WEB_CMD=/bin/false\n' > "$tmp/root/etc/rkhunter.d/local.conf"
expect_download 'rkhunter.d/ sets /bin/false last' ''
expect_fix 'rkhunter.d/ sets /bin/false last' "$FIX"
printf 'WEB_CMD=/usr/bin/curl\n' > "$tmp/root/etc/rkhunter.d/local.conf"
expect_download 'rkhunter.d/ sets curl last' 'WEB_CMD is /usr/bin/curl, not /bin/false: rkhunter --update would use wget or curl'
RKD_FIX="Remove the WEB_CMD line from /etc/rkhunter.d/local.conf (rkhunter reads /etc/rkhunter.d/ after rkhunter.conf.local, where the step writes WEB_CMD=/bin/false), then: $FIX"
expect_fix 'rkhunter.d/ sets curl last: the hint names that file' "$RKD_FIX"
printf 'WEB_CMD=/bin/false\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_fix 'rkhunter.d/ sets curl after the step'"'"'s /bin/false' "$RKD_FIX"
printf '# no WEB_CMD here\n' > "$tmp/root/etc/rkhunter.d/local.conf"
printf 'WEB_CMD=""\n' > "$tmp/root/etc/rkhunter.conf.local"
expect_fix 'rkhunter.d/ without a WEB_CMD line' "$FIX"
rm -r "$tmp/root/etc/rkhunter.d"
download_sample
printf 'CRON_DB_UPDATE="true"\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'CRON_DB_UPDATE="true"' 'CRON_DB_UPDATE is true in /etc/default/rkhunter: the weekly job runs rkhunter --update'
printf 'CRON_DB_UPDATE="yes"\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'CRON_DB_UPDATE="yes"' 'CRON_DB_UPDATE is yes in /etc/default/rkhunter: the weekly job runs rkhunter --update'
printf 'CRON_DB_UPDATE="no"\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'CRON_DB_UPDATE="no"' ''
rm -f "$tmp/root/etc/default/rkhunter"
expect_download 'no /etc/default/rkhunter' ''
# /etc/default/rkhunter is sourced as shell: "export" and a trailing comment count as the shell reads them.
printf 'export CRON_DB_UPDATE=yes\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'export CRON_DB_UPDATE=yes' 'CRON_DB_UPDATE is yes in /etc/default/rkhunter: the weekly job runs rkhunter --update'
printf 'export  CRON_DB_UPDATE="true"\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'export  CRON_DB_UPDATE="true"' 'CRON_DB_UPDATE is true in /etc/default/rkhunter: the weekly job runs rkhunter --update'
printf 'CRON_DB_UPDATE=true # weekly\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'CRON_DB_UPDATE=true with a comment' 'CRON_DB_UPDATE is true in /etc/default/rkhunter: the weekly job runs rkhunter --update'
printf 'CRON_DB_UPDATE="false" # was true\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'CRON_DB_UPDATE="false" with a comment' ''
printf 'CRON_DB_UPDATE="true"\n#CRON_DB_UPDATE="true"\nexport CRON_DB_UPDATE=no\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'the last assignment wins, a commented line does not count' ''
download_sample
printf 'WEB_CMD=""\n' > "$tmp/root/etc/rkhunter.conf.local"
printf 'CRON_DB_UPDATE=true\n' > "$tmp/root/etc/default/rkhunter"
expect_download 'both locks off' "$EMPTY_CMD
CRON_DB_UPDATE is true in /etc/default/rkhunter: the weekly job runs rkhunter --update"
expect_fix 'both locks off, nothing in rkhunter.d/' "$FIX"

# ---------------------------------------------------------------------------
# The step: load the real functions without starting a run (see tests/exit-status.sh).
# ---------------------------------------------------------------------------
# shellcheck disable=SC1091
. "$SCRIPT_DIR/server-prep.sh" --yes
LOG_FILE="$tmp/run.log"
DRY_RUN=0
INSTALL_RKHUNTER=yes
ONLY=""; SKIP=""

# rkhunter_ssh_root_user: the value of the last PermitRootLogin line, as rkhunter reads it; "unset" for
# none, for "yes" (rkhunter must keep warning about it) and for a value sshd does not take
# expect_root_user LABEL SSHD_CONFIG_TEXT WANT
expect_root_user() {
    printf '%s\n' "$2" > "$tmp/sshd_config"
    [[ $(rkhunter_ssh_root_user "$tmp/sshd_config") == "$3" ]] ||
        fail "step: $1 gives $(rkhunter_ssh_root_user "$tmp/sshd_config"), want $3"
}
expect_root_user 'no line (the stock file)' "$STOCK" unset
expect_root_user 'the block' "$STOCK"$'\n\n'"$BLOCK" prohibit-password
expect_root_user "the image's own PermitRootLogin no" "$STOCK"$'\nPermitRootLogin no' no
expect_root_user 'PermitRootLogin no, then the block' "$STOCK"$'\nPermitRootLogin no\n\n'"$BLOCK" prohibit-password
expect_root_user '"  permitrootlogin=Without-Password # x" (case, =, comment)' \
    "$STOCK"$'\n  permitrootlogin=Without-Password # x' without-password
expect_root_user 'PermitRootLogin yes' "$STOCK"$'\nPermitRootLogin yes' unset
expect_root_user 'a value sshd does not take' "$STOCK"$'\nPermitRootLogin $(id)' unset
expect_root_user 'a quoted "no" (rkhunter keeps the quotes)' "$STOCK"$'\nPermitRootLogin "no"' unset
[[ $(rkhunter_ssh_root_user "$tmp/missing") == unset ]] || fail "step: no sshd_config does not give unset"
printf 'ok: step: rkhunter_ssh_root_user reads the last PermitRootLogin line of sshd_config\n'

# Fake host: write_file writes under $ROOT; the step reads the sample sshd_config instead of /etc/ssh's.
ROOT="$tmp/root"
pkg_install() { :; }
set_kv() { :; }
run() { :; }
cron_daemon() { return 0; }
write_file() {
    local path="$ROOT$1" text
    text="$(cat)"
    [[ -f $path && "$(cat "$path")" == "$text" ]] && return 0
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$text" > "$path"
    changed
}
eval "real_$(declare -f rkhunter_ssh_root_user)"
rkhunter_ssh_root_user() { real_rkhunter_ssh_root_user "$ROOT/etc/ssh/sshd_config"; }

# expect_step LABEL SSHD_CONFIG_TEXT WANT_ROOT_USER WANT_RESULT: the written file, then what the audit says of it
expect_step() {
    local label="$1" want="$3" out
    STEP_IDS=(); STEP_NAMES=(); STEP_RESULTS=(); STEP_DETAILS=(); MANUAL_TODO=()
    printf '%s\n' "$2" > "$ROOT/etc/ssh/sshd_config"
    run_step rkhunter "rkhunter" step_rkhunter > "$tmp/out" 2>&1
    [[ ${STEP_RESULTS[0]} == "$4" ]] || fail "step: $label: result ${STEP_RESULTS[0]}, want $4 (${STEP_DETAILS[0]})"
    grep -qx "ALLOW_SSH_ROOT_USER=$want" "$ROOT/etc/rkhunter.conf.local" ||
        fail "step: $label: rkhunter.conf.local has $(grep ALLOW_SSH "$ROOT/etc/rkhunter.conf.local"), want $want"
    grep -qx 'ALLOWHIDDENFILE=/etc/.updated' "$ROOT/etc/rkhunter.conf.local" &&
        grep -qx 'ALLOWHIDDENFILE=/etc/.resolv.conf.systemd-resolved.bak' "$ROOT/etc/rkhunter.conf.local" ||
        fail "step: $label: rkhunter.conf.local does not allow systemd's hidden files"
    grep -qx 'WEB_CMD=/bin/false' "$ROOT/etc/rkhunter.conf.local" ||
        fail "step: $label: rkhunter.conf.local does not set WEB_CMD=/bin/false"
    out="$(rkhunter_noise "$ROOT")"
    [[ -z $out ]] || fail "step: $label: the audit says rkhunter still warns: $out"
    printf 'ok: step: %s: %s, ALLOW_SSH_ROOT_USER=%s, the audit finds no warning\n' "$label" "$4" "$want"
}

sample
: > "$ROOT/etc/.updated"; : > "$ROOT/etc/.resolv.conf.systemd-resolved.bak"
expect_step 'no panel (no block)' "$STOCK" unset CHANGED
expect_step 'no panel, re-run' "$STOCK" unset "OK (already)"
# a panel added later, then --only rkhunter: the file follows the block
expect_step 'a panel (the block)' "$STOCK"$'\n\n'"$BLOCK" prohibit-password CHANGED
expect_step 'the panel removed' "$STOCK" unset CHANGED
# an image's or operator's own line in the main file, which write_sshd_config keeps
expect_step "the image's own PermitRootLogin no" "$STOCK"$'\nPermitRootLogin no' no CHANGED
expect_step "the image's own PermitRootLogin no, then a panel" "$STOCK"$'\nPermitRootLogin no\n\n'"$BLOCK" \
    prohibit-password CHANGED

printf 'ok: rkhunter warning tests passed\n'
