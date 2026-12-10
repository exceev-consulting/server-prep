#!/usr/bin/env bash
# shellcheck disable=SC2034
# Tests rkhunter's daily scan on a server without cron (issue #256): the audit's rkhunter_daily (mon.rkhunter)
# on sample /etc/default/rkhunter files, then step_rkhunter with fake commands. No root needed and nothing on
# the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { printf 'not ok: %s\n' "$*"; exit 1; }

# ---------------------------------------------------------------------------
# The audit: server-audit.sh runs its checks on load, so it cannot be sourced: load only the function.
# ---------------------------------------------------------------------------
eval "$(sed -n '/^rkhunter_daily() {/,/^}/p' "$SCRIPT_DIR/server-audit.sh")"
declare -F rkhunter_daily >/dev/null || fail "rkhunter_daily not found in server-audit.sh"

TIMER_ON=0
systemctl() { [[ $* == "is-enabled --quiet server-prep-rkhunter.timer" && $TIMER_ON -eq 1 ]]; }

CRON="$tmp/bin/cron"; ANACRON="$tmp/bin/anacron"; NOEXEC="$tmp/bin/noexec"
mkdir -p "$tmp/bin"
printf '#!/bin/sh\n' > "$CRON"; printf '#!/bin/sh\n' > "$ANACRON"; printf '#!/bin/sh\n' > "$NOEXEC"
chmod +x "$CRON" "$ANACRON"
MISSING="$tmp/bin/missing"

# expect_daily LABEL WANT_OUTPUT WANT_RC DEFAULTS_TEXT|-(no file) DAEMON...
expect_daily() {
    local label="$1" want_out="$2" want_rc="$3" text="$4" out rc=0
    shift 4
    rm -f "$tmp/defaults"
    [[ $text == - ]] || printf '%s\n' "$text" > "$tmp/defaults"
    out="$(rkhunter_daily "$tmp/defaults" "$@")" || rc=$?
    [[ $out == "$want_out" && $rc -eq $want_rc ]] ||
        fail "audit: $label gives '$out' (exit $rc), want '$want_out' (exit $want_rc)"
    printf 'ok: audit: %s gives %s\n' "$label" "${out:-nothing}"
}

ON='CRON_DAILY_RUN="true"'
# What the rkhunter step writes (set_kv with '='), with cron: Ubuntu's cloud images.
expect_daily 'CRON_DAILY_RUN="true" and cron' cron 0 "$ON" "$CRON" "$ANACRON"
expect_daily 'CRON_DAILY_RUN="true" and anacron only' cron 0 "$ON" "$MISSING" "$ANACRON"
# Debian's cloud images: no cron, no anacron (a daemon file that is not executable does not count).
expect_daily 'no cron, no timer (the bug)' '' 1 "$ON" "$MISSING" "$NOEXEC"
TIMER_ON=1
expect_daily 'no cron, the timer is on' server-prep-rkhunter.timer 0 "$ON" "$MISSING" "$NOEXEC"
TIMER_ON=0
# /etc/cron.daily/rkhunter scans only when the value starts with y or t: Debian's default is empty.
expect_daily 'the package default CRON_DAILY_RUN=""' off 1 'CRON_DAILY_RUN=""' "$CRON"
expect_daily 'a commented-out CRON_DAILY_RUN="true"' off 1 '#CRON_DAILY_RUN="true"' "$CRON"
expect_daily 'no /etc/default/rkhunter' off 1 - "$CRON"
expect_daily 'CRON_DAILY_RUN=yes without quotes' cron 0 'CRON_DAILY_RUN=yes' "$CRON"
expect_daily "CRON_DAILY_RUN='True' in single quotes" cron 0 "CRON_DAILY_RUN='True'" "$CRON"
expect_daily 'CRON_DAILY_RUN="false"' off 1 'CRON_DAILY_RUN="false"' "$CRON"
# The script sources the file: the last line wins.
expect_daily 'CRON_DAILY_RUN set twice, last "false"' off 1 "$ON"$'\nCRON_DAILY_RUN="false"' "$CRON"
expect_daily 'CRON_DAILY_RUN set twice, last "true"' cron 0 'CRON_DAILY_RUN=""'$'\n'"$ON" "$CRON"

# ---------------------------------------------------------------------------
# The step: load the real functions without starting a run (see tests/exit-status.sh).
# ---------------------------------------------------------------------------
unset -f systemctl
# shellcheck disable=SC1091
. "$SCRIPT_DIR/server-prep.sh" --yes
LOG_FILE="$tmp/run.log"
DRY_RUN=0
INSTALL_RKHUNTER=yes
ONLY=""; SKIP=""

# The audit checks the same daemons as the step.
audit_daemons="$(sed -n 's/.*rkhunter_daily \/etc\/default\/rkhunter \([^)]*\)).*/\1/p' "$SCRIPT_DIR/server-audit.sh")"
[[ $audit_daemons == "${CRON_DAEMONS[*]}" ]] ||
    fail "server-audit.sh checks the daemons '$audit_daemons', server-prep.sh CRON_DAEMONS is '${CRON_DAEMONS[*]}'"
printf 'ok: server-audit.sh and server-prep.sh look for the same cron daemons (%s)\n' "${CRON_DAEMONS[*]}"

# Fake host: write_file writes under $ROOT and counts a change only when the content differs, like the real
# one; run records the command and returns ENABLE_RC for systemctl enable; systemctl answers TIMER_ON.
ROOT="$tmp/root"
pkg_install() { :; }
set_kv() { :; }
write_file() {
    local path="$ROOT$1" text
    text="$(cat)"
    [[ -f $path && "$(cat "$path")" == "$text" ]] && return 0
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$text" > "$path"
    WRITTEN+=("$1")
    changed
}
run() {
    CMDS+=("$*")
    [[ $1 == systemctl && $2 == enable ]] && return "$ENABLE_RC"
    return 0
}
systemctl() { [[ $TIMER_ON -eq 1 ]]; }
ran() { local c; for c in "${CMDS[@]}"; do [[ $c == "$1" ]] && return 0; done; return 1; }

# expect_step LABEL WANT_RESULT WANT_DETAIL_SUBSTR   (set CRON_DAEMONS, TIMER_ON and ENABLE_RC first)
expect_step() {
    local label="$1" want_res="$2" want_detail="$3"
    CMDS=(); WRITTEN=(); STEP_IDS=(); STEP_NAMES=(); STEP_RESULTS=(); STEP_DETAILS=(); MANUAL_TODO=()
    run_step rkhunter "rkhunter" step_rkhunter > "$tmp/out" 2>&1
    [[ ${STEP_RESULTS[0]} == "$want_res" ]] ||
        fail "step: $label: result ${STEP_RESULTS[0]}, want $want_res (${STEP_DETAILS[0]}; ran: ${CMDS[*]})"
    [[ ${STEP_DETAILS[0]} == *"$want_detail"* ]] ||
        fail "step: $label: detail '${STEP_DETAILS[0]}', want *$want_detail*"
    printf 'ok: step: %s: %s\n' "$label" "${STEP_RESULTS[0]}"
}
UNIT="$ROOT/etc/systemd/system/server-prep-rkhunter"

# With cron (Ubuntu): the package's cron job scans, so no timer. The first run writes rkhunter.conf.local.
CRON_DAEMONS=("$MISSING" "$CRON"); TIMER_ON=0; ENABLE_RC=0
expect_step "with cron" CHANGED "daily scan via cron"
[[ ${WRITTEN[*]} == /etc/rkhunter.conf.local && ! -e $UNIT.service && ! -e $UNIT.timer ]] ||
    fail "step: with cron: wrote ${WRITTEN[*]}"
ran "systemctl enable --now server-prep-rkhunter.timer" && fail "step: with cron: the timer was enabled"

# Without cron (Debian's cloud images): a timer runs /etc/cron.daily/rkhunter.
CRON_DAEMONS=("$MISSING" "$NOEXEC"); TIMER_ON=0; ENABLE_RC=0
expect_step "without cron, first run" CHANGED "daily scan via server-prep-rkhunter.timer"
[[ -f $UNIT.service && -f $UNIT.timer ]] || fail "step: without cron: the service and the timer are not both written"
grep -qx 'ExecStart=/etc/cron.daily/rkhunter' "$UNIT.service" || fail "step: the service does not run the package's daily script"
grep -qx 'Type=oneshot' "$UNIT.service" || fail "step: the service is not Type=oneshot"
# one ConditionPathExists=! line per daemon, inside [Unit]: no second scan once cron is installed
for d in "${CRON_DAEMONS[@]}"; do
    sed -n '/^\[Unit\]/,/^\[/p' "$UNIT.service" | grep -qxF "ConditionPathExists=!$d" ||
        fail "step: the service has no 'ConditionPathExists=!$d' in [Unit]"
done
grep -qx 'OnCalendar=daily' "$UNIT.timer" && grep -qx 'Persistent=true' "$UNIT.timer" &&
    grep -qx 'WantedBy=timers.target' "$UNIT.timer" || fail "step: the timer is not daily, persistent and wanted by timers.target"
ran "systemctl daemon-reload" || fail "step: no daemon-reload after writing the units"
ran "systemctl enable --now server-prep-rkhunter.timer" || fail "step: the timer is not enabled"
printf 'ok: step: the service runs /etc/cron.daily/rkhunter, skipped once cron is installed; the timer is daily\n'

# A re-run: same units, timer on: nothing changes.
TIMER_ON=1
expect_step "without cron, re-run" "OK (already)" "daily scan via server-prep-rkhunter.timer"
[[ ${#WRITTEN[@]} -eq 0 ]] || fail "step: re-run: wrote ${WRITTEN[*]}"

# The units are there but the timer was turned off: the step turns it back on.
TIMER_ON=0
expect_step "without cron, timer turned off" CHANGED "daily scan via server-prep-rkhunter.timer"

# The timer does not start: the step fails, so the report does not promise a daily scan.
ENABLE_RC=1
expect_step "without cron, the timer does not start" FAILED "no daily rkhunter scan"

# Not asked for: nothing happens.
INSTALL_RKHUNTER=no; ENABLE_RC=0
expect_step "INSTALL_RKHUNTER=no" SKIPPED ""
[[ ${#CMDS[@]} -eq 0 ]] || fail "step: INSTALL_RKHUNTER=no ran ${CMDS[*]}"

printf 'ok: rkhunter daily scan tests passed\n'
