#!/usr/bin/env bash
# shellcheck disable=SC2016  # the checks run with bash -c: their $ expand there
# Tests scripts/release-milestones.sh, the weekly "Release YYYY-MM-DD" milestones of the release train
# (docs/decisions/0004-weekly-release-train.md): the next two shipping Fridays get their milestone,
# never a holiday Friday; the week closes with its result line (released, no release and why, closed
# late, released earlier in the week) after its open issues and pull requests move to the next Release
# milestone; a second run changes nothing; --dry-run changes nothing.
# It uses the fake gh of tests/release-plan.sh. No network, no root, nothing on the host changes.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MS="$ROOT/scripts/release-milestones.sh"
command -v jq >/dev/null || { printf 'not ok: jq is needed\n'; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=/dev/null
source <(sed -n '/^# --- fake gh: begin/,/^# --- fake gh: end/p' "$ROOT/tests/release-plan.sh")
declare -F write_fake_gh new_world >/dev/null || { printf 'not ok: the fake gh of tests/release-plan.sh\n'; exit 1; }
mkdir -p "$tmp/bin"
write_fake_gh "$tmp/bin"
new_world "$tmp/base"
export REPO=example/server-prep RELEASE_SKIP_FRIDAYS="2026-12-25 2027-01-01"
unset FRIDAY CLOSE_UNTIL DECISION VERSION REASON GITHUB_REPOSITORY   # CI sets it: the REPO= check needs it gone
fail=0
URL=https://github.com/example/server-prep

world() {   # world NAME: a fresh copy of the base world, printed
    rm -rf "${tmp:?}/$1"
    cp -R "$tmp/base" "$tmp/$1"
    printf '%s' "$tmp/$1"
}
run() {   # run WORLD [VAR=VALUE...] -- ARGS...: runs release-milestones.sh; output in $out, exit status in $rc
    local w=$1 vars=()
    shift
    while (($#)) && [[ $1 != -- ]]; do vars+=("$1"); shift; done
    shift
    out=$(env PATH="$tmp/bin:$PATH" FAKE_GH="$w" ${vars[@]+"${vars[@]}"} bash "$MS" "$@" 2>"$tmp/stderr")
    rc=$?
}
check() {   # check LABEL COMMAND...: COMMAND succeeds
    local label=$1
    shift
    if "$@" >/dev/null; then
        printf 'ok: %s\n' "$label"
    else
        printf 'not ok: %s\n%s\n%s\n' "$label" "$out" "$(cat "$tmp/stderr")"
        fail=1
    fi
}
titles() { jq -r '[.[] | .title] | join(",")' "$1/milestones.json"; }
open_titles() { jq -r '[.[] | select(.state == "open") | .title] | join(",")' "$1/milestones.json"; }
desc() { jq -r --argjson n "$2" '.[] | select(.number == $n) | .description' "$1/milestones.json"; }
state() { jq -r --argjson n "$2" '.[] | select(.number == $n) | .state' "$1/milestones.json"; }
item_ms() { jq -r --argjson n "$2" '.[] | select(.number == $n) | .milestone.number' "$1/issues.json"; }
writes() { grep -cE '^(POST|PATCH|DELETE) ' "$1/calls.log"; }
export -f titles open_titles desc state item_ms   # for the checks run with bash -c

# --- creation: the next two shipping Fridays, never a holiday
w=$(world tuesday)
run "$w" FRIDAY=2026-12-18 -- --now '2026-12-15 10:00'
check 'Tuesday: 2026-12-18 and 2027-01-08 exist (the holidays in between are skipped): nothing to do' \
    bash -c '[[ $0 == 0 && -z $1 && $(grep -cE "^(POST|PATCH)" "$2/calls.log") == 0 ]]' "$rc" "$out" "$w"
w=$(world empty)
printf '[]\n' > "$w/milestones.json"
run "$w" FRIDAY=2026-12-18 -- --now '2026-12-15 10:00'
check 'no milestone: creates Release 2026-12-18 and Release 2027-01-08, not the holidays' \
    bash -c '[[ $0 == 0 && $1 == $'"'"'created Release 2026-12-18\ncreated Release 2027-01-08'"'"' && $(titles "$2") == "Release 2026-12-18,Release 2027-01-08" ]]' \
    "$rc" "$out" "$w"
check 'each is due on its Friday' \
    jq -e '[.[] | .due_on] == ["2026-12-18T12:00:00Z", "2027-01-08T12:00:00Z"]' "$w/milestones.json"
check 'the standard description, without a holiday note before 2026-12-18' bash -c \
    '[[ $0 == "Weekly release: ships on Friday 2026-12-18 from 14:00 Paris time, by the release workflow on its own. It holds what should ship that day: bug, security and documentation fixes, small agreed enhancements, and every open pull request that can merge this week. Features and epics stay in their Phase milestone; their pull request comes here. What is still open on Friday moves to the next Release milestone." ]]' \
    "$(desc "$w" 1)"
check 'the description of 2027-01-08 names both holidays before it' bash -c \
    '[[ $0 == *"next Release milestone. No release on the holiday Fridays 2026-12-25 and 2027-01-01." ]]' "$(desc "$w" 2)"
run "$w" FRIDAY=2026-12-18 -- --now '2026-12-15 10:00'
check 'a second run creates nothing' bash -c '[[ $0 == 0 && -z $1 && $(titles "$2") == "Release 2026-12-18,Release 2027-01-08" ]]' "$rc" "$out" "$w"
w=$(world one-holiday)
printf '[]\n' > "$w/milestones.json"
run "$w" RELEASE_SKIP_FRIDAYS=2027-01-01 FRIDAY=2026-12-25 -- --now '2026-12-21 10:00'
check 'one holiday: 2026-12-25 and 2027-01-08, whose description names the one holiday' bash -c \
    '[[ $0 == 0 && $(titles "$1") == "Release 2026-12-25,Release 2027-01-08" && $2 == *"No release on the holiday Friday 2027-01-01." ]]' \
    "$rc" "$w" "$(desc "$w" 2)"
w=$(world none)
printf '[]\n' > "$w/milestones.json"
run "$w" RELEASE_SKIP_FRIDAYS=none FRIDAY=2026-12-25 -- --now '2026-12-21 10:00'
check 'RELEASE_SKIP_FRIDAYS=none: 2026-12-25 and 2027-01-01 get a milestone' \
    bash -c '[[ $(titles "$0") == "Release 2026-12-25,Release 2027-01-01" ]]' "$w"
w=$(world default)
printf '[]\n' > "$w/milestones.json"
(unset RELEASE_SKIP_FRIDAYS; run "$w" FRIDAY=2026-12-25 -- --now '2026-12-21 10:00'; [[ $(titles "$w") == "Release 2027-01-08,Release 2027-01-15" ]])
check 'RELEASE_SKIP_FRIDAYS unset: the default list of release.yml skips 2026-12-25 and 2027-01-01' test $? -eq 0
mkdir -p "$tmp/lone-copy"
cp "$MS" "$tmp/lone-copy/release-milestones.sh"
w=$(world lone)
printf '[]\n' > "$w/milestones.json"
(unset RELEASE_SKIP_FRIDAYS; MS="$tmp/lone-copy/release-milestones.sh"; run "$w" FRIDAY=2026-12-25 -- --now '2026-12-21 10:00'
 [[ $rc == 1 && $(titles "$w") == "" ]] && grep -q 'no default RELEASE_SKIP_FRIDAYS list in .*run it from a checkout' "$tmp/stderr")
check 'a copy of the script outside a checkout, no holiday list: it stops, and makes no milestone for 2026-12-25' test $? -eq 0
w=$(world holiday-friday)
edit "$w" milestones.json 'map(if .number == 8 then .state = "closed" else . end)'
run "$w" FRIDAY=2026-12-25 -- --now '2026-12-25 14:41'
check 'on the holiday Friday: no milestone for it, the next two are 2027-01-08 and 2027-01-15' bash -c \
    '[[ $0 == 0 && $1 == "created Release 2027-01-15" && $(open_titles "$2") == "Phase 0: Foundation,Release 2027-01-08,Release 2027-01-15" ]]' \
    "$rc" "$out" "$w"

# --- Friday: the week closes, what is open moves to the next Release milestone
w=$(world released)
run "$w" FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-18 DECISION=release VERSION=1.1.3 REASON='2 user-visible change(s) since v1.1.2' \
    -- --now '2026-12-18 14:50'
check 'released: the open issue and pull request move to Release 2027-01-08, the closed issue stays' bash -c \
    '[[ $0 == 0 && $(item_ms "$1" 274) == 9 && $(item_ms "$1" 286) == 9 && $(item_ms "$1" 270) == 8 && $(item_ms "$1" 120) == 1 ]]' "$rc" "$w"
check 'the move is a number, as the API wants it' grep -qxF 'PATCH repos/example/server-prep/issues/274 milestone=9' "$w/calls.log"
check 'Release 2026-12-18 is closed with its result after its description' bash -c \
    '[[ $0 == closed && $1 == "This week."$'"'"'\n\n'"'"'"Result (2026-12-18): Released v1.1.3: $2/releases/tag/v1.1.3. Moved 2 open item(s) to Release 2027-01-08." ]]' \
    "$(state "$w" 8)" "$(desc "$w" 8)" "$URL"
check 'two weeks ahead: Release 2027-01-15 is created (2026-12-25 and 2027-01-01 are holidays)' bash -c \
    '[[ $(open_titles "$0") == "Phase 0: Foundation,Release 2027-01-08,Release 2027-01-15" ]]' "$w"
check 'the output says what it did' bash -c '[[ $0 == *"created Release 2027-01-15"* && $0 == *"moved #274 from Release 2026-12-18 to Release 2027-01-08"* && $0 == *"closed Release 2026-12-18: Released v1.1.3"* ]]' "$out"
n=$(writes "$w")
run "$w" FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-18 DECISION=release VERSION=1.1.3 -- --now '2026-12-18 15:41'
check 'a second run changes nothing' bash -c '[[ $0 == 0 && -z $1 && $(grep -cE "^(POST|PATCH)" "$2/calls.log") == "$3" ]]' "$rc" "$out" "$w" "$n"
w=$(world skipped)
edit "$w" releases.json '[{"tag_name": "v1.1.3", "published_at": "2026-12-16T09:00:00Z", "draft": false}] + .'
run "$w" FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-18 DECISION=skip \
    REASON=$'held by a maintainer: until #290 (still waiting at the last call, Saturday 12:00 Paris time).\n' -- --now '2026-12-19 12:41'
check 'no release: the reason, the release of Wednesday, one line' bash -c \
    '[[ $0 == *"Result (2026-12-19): No release on Friday: held by a maintainer: until #290 (still waiting at the last call, Saturday 12:00 Paris time). Released earlier this week: v1.1.3. Moved 2 open item(s) to Release 2027-01-08." ]]' \
    "$(desc "$w" 8)"
w=$(world prerelease)
edit "$w" releases.json '[{"tag_name": "v1.1.3-rc1", "published_at": "2026-12-18T14:10:00Z", "draft": false},
    {"tag_name": "v1.1.3-rc0", "published_at": "2026-12-16T09:00:00Z", "draft": false}] + .'
run "$w" FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-18 DECISION=skip REASON='held by a maintainer: until #290' -- --now '2026-12-19 12:41'
check 'releases v1.1.3-rc0 and v1.1.3-rc1 are no weekly release: the result says no release, as the plan does' bash -c \
    '[[ $0 == 0 && $1 == *"Result (2026-12-19): No release on Friday: held by a maintainer: until #290. Moved 2 open item(s) to Release 2027-01-08." && $1 != *rc* ]]' \
    "$rc" "$(desc "$w" 8)"
w=$(world late)
edit "$w" milestones.json '. + [{"number": 10, "title": "Release 2026-12-11", "state": "open", "description": "Two weeks ago."}]'
edit "$w" issues.json '. + [{"number": 250, "state": "open", "milestone": {"number": 10}, "labels": []}]'
run "$w" FRIDAY=2026-12-25 CLOSE_UNTIL=2026-12-18 DECISION=skip \
    REASON='the window of Friday 2026-12-18 ended without a release: no run of the release workflow could release in it' \
    -- --now '2026-12-24 20:41'
check 'closed late: both old weeks close, each with its own result' bash -c \
    '[[ $0 == 0 && $1 == *"Result (2026-12-24): Closed after its window. Released v1.1.2: $3/releases/tag/v1.1.2. Moved 1 open item(s) to Release 2027-01-08." && $2 == *"Result (2026-12-24): Closed after its window. No release on Friday: the window of Friday 2026-12-18 ended without a release: no run of the release workflow could release in it. Moved 2 open item(s) to Release 2027-01-08." ]]' \
    "$rc" "$(desc "$w" 10)" "$(desc "$w" 8)" "$URL"
check 'and every open item lands in Release 2027-01-08' bash -c '[[ $(item_ms "$0" 250) == 9 && $(item_ms "$0" 274) == 9 ]]' "$w"
w=$(world late-drafts)
edit "$w" milestones.json '. + [{"number": 10, "title": "Release 2026-12-11", "state": "open", "description": "Two weeks ago."}]'
edit "$w" releases.json '[range(40) | {tag_name: "v1.2.\(.)", published_at: null, draft: true}] + .'
run "$w" FRIDAY=2026-12-25 CLOSE_UNTIL=2026-12-18 DECISION=skip REASON='no run could release' -- --now '2026-12-24 20:41'
check '40 newer drafts: a week closed late still finds its release (one page of 100)' bash -c \
    '[[ $0 == 0 && $1 == *"Released v1.1.2: $2/releases/tag/v1.1.2."* ]]' "$rc" "$(desc "$w" 10)" "$URL"
check 'the holiday week gets no milestone' bash -c '[[ $(titles "$0") != *2026-12-25* && $(titles "$0") != *2027-01-01* ]]' "$w"
w=$(world late-done)
edit "$w" releases.json '[{"tag_name": "v1.1.3", "published_at": "2026-12-18T14:10:00Z", "draft": false}] + .'
run "$w" FRIDAY=2026-12-25 CLOSE_UNTIL=2026-12-18 DECISION=done VERSION=1.1.3 -- --now '2026-12-24 20:41'
check 'closed late after a release in its window: it says what shipped' bash -c \
    '[[ $0 == *"Result (2026-12-24): Closed after its window. Released v1.1.3: $1/releases/tag/v1.1.3. Moved 2 open item(s)"* ]]' \
    "$(desc "$w" 8)" "$URL"
w=$(world hand-holiday)
edit "$w" milestones.json 'map(if .number == 8 then .state = "closed" else . end)
    + [{"number": 12, "title": "Release 2026-12-25", "state": "open", "description": "Made by hand."},
       {"number": 13, "title": "Release 2027-01-01", "state": "open", "description": "Made by hand."}]'
edit "$w" issues.json '. + [{"number": 251, "state": "open", "milestone": {"number": 12}, "labels": []}]'
run "$w" FRIDAY=2026-12-25 CLOSE_UNTIL=2026-12-25 DECISION=skip \
    REASON='holiday: no release on Friday 2026-12-25 (RELEASE_SKIP_FRIDAYS)' -- --now '2026-12-25 14:41'
check 'a holiday milestone made by hand: closed as a holiday, its items skip the next holiday too' bash -c \
    '[[ $0 == 0 && $(state "$1" 12) == closed && $2 == *"No release on Friday: holiday (RELEASE_SKIP_FRIDAYS). Moved 1 open item(s) to Release 2027-01-08." && $(item_ms "$1" 251) == 9 ]]' \
    "$rc" "$w" "$(desc "$w" 12)"

# --- dry run, failures and arguments
w=$(world dry)
printf '%s\n' '[{"number": 8, "title": "Release 2026-12-18", "state": "open", "description": "This week."}]' > "$w/milestones.json"
cp "$w/milestones.json" "$tmp/before-ms.json"
cp "$w/issues.json" "$tmp/before-issues.json"
run "$w" FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-18 DECISION=release VERSION=1.1.3 -- --dry-run --now '2026-12-18 14:50'
check '--dry-run changes nothing' bash -c '[[ $0 == 0 ]] && cmp -s "$1/milestones.json" "$2" && cmp -s "$1/issues.json" "$3" && ! grep -qE "^(POST|PATCH)" "$1/calls.log"' \
    "$rc" "$w" "$tmp/before-ms.json" "$tmp/before-issues.json"
check '--dry-run prints the calls, with the milestones it would create as the target' bash -c \
    '[[ $0 == *"dry run: gh api -X POST repos/example/server-prep/milestones -f title=Release\ 2027-01-08"* && $0 == *"moved #274 from Release 2026-12-18 to Release 2027-01-08"* && $0 == *"dry run: gh api -X PATCH repos/example/server-prep/milestones/8 -f state=closed"* ]]' \
    "$out"
w=$(world gh-fails)
printf '%s\n' '^PATCH .*/issues/286$' > "$w/fail"
run "$w" FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-18 DECISION=release VERSION=1.1.3 -- --now '2026-12-18 14:50'
check 'GitHub refuses a move: exit 1, the week stays open (the next run tries again)' bash -c \
    '[[ $0 == 1 && $(state "$1" 8) == open ]]' "$rc" "$w"
for a in 'FRIDAY=2026-12-17' 'FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-25' 'FRIDAY=2026-12-18 CLOSE_UNTIL=2026-12-18 DECISION=release' \
         'FRIDAY=2026-12-18 DECISION=maybe' 'FRIDAY=2026-12-18 REPO=' 'FRIDAY=2026-12-18 -- --what' 'FRIDAY=2026-12-18 -- --now'; do
    read -ra words <<<"$a"
    [[ $a == *--* ]] || words+=(--)
    run "$tmp/base" "${words[@]}"
    check "release-milestones.sh $a: exit 2" test "$rc" -eq 2
done
run "$tmp/base" -- --help
check '--help: exit 0, with the usage' bash -c '[[ $0 == 0 && $1 == *"Usage:"* ]]' "$rc" "$out"

if ((fail)); then
    printf 'not ok: scripts/release-milestones.sh (see above)\n'
    exit 1
fi
printf 'ok: the Release milestones: two shipping Fridays ahead, never a holiday, the week closed with its result\n'
