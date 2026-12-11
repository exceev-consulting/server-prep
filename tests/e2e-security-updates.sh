#!/usr/bin/env bash
# shellcheck disable=SC2034
# Tests catch_up_security, which runs in the e2e scenarios audit-prepared and audit-rebooted before
# the audit (issue #246), on a faked VM. A security update that the archive published after the last
# update step began (its security index is newer) is upgraded by the test, alone, and named in a note.
# One the update step could see (the index is not newer, or a time is unknown) fails the scenario
# with the package named, and nothing is upgraded. No root, no network and no VM. Needs jq.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! command -v jq >/dev/null 2>&1; then
    printf 'ok: skip the e2e security update tests (jq missing)\n'
    exit 0
fi
# Stop before any path is built if mktemp fails: an empty $tmp would write the files to /.
if ! tmp="$(mktemp -d)" || [[ -z $tmp || ! -d $tmp ]]; then
    printf 'not ok: mktemp -d failed, no temporary directory\n'
    exit 1
fi
trap 'rm -rf "$tmp"' EXIT

fail() { printf 'not ok: %s\n' "$*"; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }
expect_eq() {   # expect_eq "what must be true" GOT WANT
    [[ "$2" == "$3" ]] || fail "$1"$'\n'"  got:  $2"$'\n'"  want: $3"
    pass "$1"
}

# The scenario's helpers and bookkeeping, loaded as tests/e2e/run.sh loads them.
E2E_DIR="$ROOT/tests/e2e" REPO_DIR="$ROOT"
WORK="$tmp/work" OUT="$tmp/out" OS_ID=ubuntu-24.04 VM_CFG=/home/ops/ci.cfg
mkdir -p "$WORK" "$OUT"
# shellcheck source=tests/e2e/lib/record.sh
. "$E2E_DIR/lib/record.sh"
# shellcheck source=tests/e2e/scenarios.sh
. "$E2E_DIR/scenarios.sh"

# The VM, faked. apt-get -s prints $tmp/sim, the security InRelease files have the times of
# $tmp/index (find -printf %T@), date prints $tmp/now, and apt is idle. The upgrade saves its
# command in $tmp/upgrade-cmd and exits $tmp/upgrade-rc: 0 empties $tmp/sim, as apt would, or
# leaves the lines of $tmp/sim-left when that file exists (a held package, for example).
as_root() {
    local rc
    case $1 in
        *'date +%s'*) cat "$tmp/now" ;;
        *'apt-get -s'*) cat "$tmp/sim" ;;
        *'find /var/lib/apt/lists'*) cat "$tmp/index" ;;
        *'--only-upgrade'*)
            printf '%s\n' "$1" > "$tmp/upgrade-cmd"
            read -r rc < "$tmp/upgrade-rc"
            if [[ $rc -eq 0 ]]; then
                if [[ -f $tmp/sim-left ]]; then cp "$tmp/sim-left" "$tmp/sim"; else : > "$tmp/sim"; fi
            fi
            return "$rc" ;;
    esac
    return 0
}

SINCE=1764150000
JWT='Inst python3-jwt [2.7.0-1] (2.7.0-1ubuntu0.1 Ubuntu:24.04/noble-updates, Ubuntu:24.04/noble-security [all])'
SSL='Inst libssl3t64 [3.5.1-1] (3.5.1-1+deb13u1 Debian-Security:13/stable-security [amd64])'
KERNEL='Inst linux-image-6.8.0-90-generic (6.8.0-90.91 Ubuntu:24.04/noble-security [amd64])'
COMPOSE='Inst docker-compose-plugin [5.7.0-1~ubuntu.24.04~noble] (5.7.1-1~ubuntu.24.04~noble Docker:noble [amd64])'

# audit CASE SIM INDEX [SINCE] [UPGRADE_RC] [LEFT]: catch_up_security in audit-prepared on the Inst
# lines SIM and the security index times INDEX (one per line, empty for none), after a update step
# that began at SINCE (empty: unknown). An upgrade that exits 0 leaves the Inst lines LEFT pending.
# Sets STATUS, REASON and CMD (the upgrade's command, empty if none).
audit() {
    printf '%s' "$2" > "$tmp/sim"
    printf '%s' "$3" > "$tmp/index"
    printf '%s\n' "${5:-0}" > "$tmp/upgrade-rc"
    rm -f "$tmp/upgrade-cmd" "$tmp/sim-left"
    [[ -z ${6:-} ]] || printf '%s' "$6" > "$tmp/sim-left"
    UPDATE_SINCE="${4-$SINCE}"
    : > "$WORK/scenarios.jsonl"
    { begin audit-prepared; catch_up_security; finish; } > "$tmp/$1.harness" 2>&1
    STATUS="$(jq -r .status "$WORK/scenarios.jsonl")"
    REASON="$(jq -r .reason "$WORK/scenarios.jsonl")"
    CMD="$(cat "$tmp/upgrade-cmd" 2>/dev/null)"
}

# --- mark_update_step ---------------------------------------------------------------------------------
printf '%s\n' "$SINCE" > "$tmp/now"
mark_update_step
expect_eq "mark_update_step keeps the VM's clock" "$UPDATE_SINCE" "$SINCE"
printf 'date: invalid\n' > "$tmp/now"
mark_update_step
expect_eq "mark_update_step leaves no time when date gives no number" "$UPDATE_SINCE" ""

# --- the Inst lines -----------------------------------------------------------------------------------
expect_eq "inst_moves names an upgrade with its old and new version, and a new package with its version" \
    "$(printf '%s\n' "$JWT" "$KERNEL" | inst_moves)" \
    "python3-jwt 2.7.0-1 -> 2.7.0-1ubuntu0.1, linux-image-6.8.0-90-generic 6.8.0-90.91"
printf '%s\n' "$JWT" "$COMPOSE" "$SSL" > "$tmp/sim" && : > "$tmp/index"
expect_eq "security_updates keeps the lines of a security suite (Ubuntu's and Debian's), as the audit counts them" \
    "$(security_updates)" "$JWT"$'\n'"$SSL"
printf '%s\n' "1764140000.1234567890" "$((SINCE + 600)).5" "1764100000.0" > "$tmp/index"
expect_eq "security_index_time is the newest security index, in whole seconds" "$(security_index_time)" "$((SINCE + 600))"

# --- catch_up_security --------------------------------------------------------------------------------
audit none "$COMPOSE"$'\n' "$((SINCE + 600))"$'\n'
expect_eq "no security update pending: the scenario passes, nothing is upgraded" "$STATUS|$REASON|$CMD" "passed||"
grep -qx 'security updates pending before the audit: none' "$OUT/audit-prepared.log" ||
    fail "the scenario log does not say none is pending: $(cat "$OUT/audit-prepared.log")"
pass "the scenario log says no security update is pending"

audit issue-246 "$JWT"$'\n'"$COMPOSE"$'\n' "$((SINCE + 600)).25"$'\n'
expect_eq "issue #246: a security update published after the update step began passes, with a note naming it" \
    "$STATUS|$REASON" \
    "passed|security update(s) published after the update step began, upgraded by the test before the audit: python3-jwt 2.7.0-1 -> 2.7.0-1ubuntu0.1"
[[ $CMD == *' install --only-upgrade python3-jwt' ]] || fail "the test does not upgrade python3-jwt alone: $CMD"
pass "the test upgrades the security update alone, not the Docker release"
grep -qxF "$JWT" "$OUT/audit-prepared.log" ||
    fail "the scenario log does not list the pending security update: $(cat "$OUT/audit-prepared.log")"
grep -qx 'security updates pending after the test upgraded them: none' "$OUT/audit-prepared.log" ||
    fail "the scenario log does not say what is left after the upgrade: $(cat "$OUT/audit-prepared.log")"
pass "the scenario log lists the pending security update and what is left after the upgrade"

audit two "$JWT"$'\n'"$KERNEL"$'\n' "$((SINCE + 60))"$'\n'
expect_eq "two security updates published since: the note names both, the new kernel package with its version" \
    "$STATUS|${REASON#*: }" "passed|python3-jwt 2.7.0-1 -> 2.7.0-1ubuntu0.1, linux-image-6.8.0-90-generic 6.8.0-90.91"
[[ $CMD == *' install --only-upgrade python3-jwt linux-image-6.8.0-90-generic' ]] ||
    fail "the test does not upgrade both packages: $CMD"
pass "the test upgrades both packages"

audit seen "$JWT"$'\n' "$((SINCE - 3600))"$'\n'
expect_eq "a security update in an index older than the update step fails the scenario and names it" "$STATUS|$REASON|$CMD" \
    "failed|every security update pending before the audit came out after the update step began: the update step saw python3-jwt 2.7.0-1 -> 2.7.0-1ubuntu0.1|"
grep -qxF "$JWT" "$OUT/audit-prepared.log" ||
    fail "the scenario log does not list the security update the update step saw: $(cat "$OUT/audit-prepared.log")"
pass "the scenario log lists the security update the update step saw"

audit same-second "$JWT"$'\n' "$SINCE"$'\n'
expect_eq "an index published the second the update step began counts as seen" "$STATUS|$CMD" "failed|"

audit no-since "$JWT"$'\n' "$((SINCE + 600))"$'\n' ""
expect_eq "without the update step's time, the check stays strict and says it cannot tell" "$STATUS|$REASON|$CMD" \
    "failed|every security update pending before the audit came out after the update step began: cannot tell (no update step time or no security index time): python3-jwt 2.7.0-1 -> 2.7.0-1ubuntu0.1|"

audit no-index "$SSL"$'\n' ""
expect_eq "without a security index time, the check stays strict and says it cannot tell" "$STATUS|$REASON|$CMD" \
    "failed|every security update pending before the audit came out after the update step began: cannot tell (no update step time or no security index time): libssl3t64 3.5.1-1 -> 3.5.1-1+deb13u1|"

audit upgrade-fails "$JWT"$'\n' "$((SINCE + 600))"$'\n' "$SINCE" 100
expect_eq "an upgrade that fails fails the scenario" "$STATUS|$REASON" \
    "failed|the test's upgrade of the security updates published since then exits 0: got '100', want '0'"
grep -qxF "security updates pending after the test upgraded them: $JWT" "$OUT/audit-prepared.log" ||
    fail "the scenario log does not show the update still pending: $(cat "$OUT/audit-prepared.log")"
pass "the scenario log shows the security update still pending after a failed upgrade"
grep -q '^note: ' "$tmp/upgrade-fails.harness" &&
    fail "a failed upgrade still gives a note that the test upgraded the update: $(cat "$tmp/upgrade-fails.harness")"
pass "a failed upgrade gives no note"

audit upgrade-leaves-one "$JWT"$'\n'"$SSL"$'\n' "$((SINCE + 600))"$'\n' "$SINCE" 0 "$SSL"$'\n'
expect_eq "an upgrade that exits 0 but leaves a security update pending fails the scenario and names it" "$STATUS|$REASON" \
    "failed|no security update is pending after the test's upgrade: libssl3t64 3.5.1-1 -> 3.5.1-1+deb13u1"
grep -q '^note: ' "$tmp/upgrade-leaves-one.harness" &&
    fail "an upgrade that leaves an update pending still gives a note: $(cat "$tmp/upgrade-leaves-one.harness")"
pass "an upgrade that leaves an update pending gives no note"
