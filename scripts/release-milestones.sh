#!/usr/bin/env bash
# release-milestones.sh - keeps the weekly "Release YYYY-MM-DD" milestones of the release train
# (docs/decisions/0004-weekly-release-train.md). The milestones job of .github/workflows/release.yml
# runs it, after scripts/release-plan.sh, with a token that has issues: write and pull-requests: write.
#
# Usage:
#   REPO=owner/name FRIDAY=YYYY-MM-DD [CLOSE_UNTIL=YYYY-MM-DD DECISION=release|done|skip VERSION=X.Y.Z
#       REASON=...] scripts/release-milestones.sh [--dry-run] [--now TIME]
#
#   FRIDAY       this week's Friday (the plan's `friday`)
#   CLOSE_UNTIL  close every open Release milestone dated on or before it (the plan's `close_until`;
#                empty: close none)
#   DECISION, VERSION, REASON
#                the plan's decision for the week of CLOSE_UNTIL, its version and its reason
#   --dry-run    print the calls that would change GitHub, change nothing
#   --now TIME   the time to run at, any `date -d` string read as Paris time (default: now). For tests.
#
# 1. Creates the milestones of the next two shipping Fridays that have none: from FRIDAY, or from the
#    Friday after it when its week closes now or is closed. A Friday of RELEASE_SKIP_FRIDAYS (a
#    holiday) is not a shipping Friday and never gets a milestone. Each is due on its Friday, with
#    the standard description, which names the holidays just before it.
# 2. With CLOSE_UNTIL: each open Release milestone dated on or before it gives its open issues and
#    pull requests to the first open Release milestone after it that is not a holiday, then closes,
#    with the week's result added to its description:
#      Result (YYYY-MM-DD): Released vX.Y.Z: <url>. Moved N open item(s) to Release YYYY-MM-DD.
#      Result (YYYY-MM-DD): No release on Friday: <reason>. Released earlier this week: vX.Y.Z. ...
#    A vX.Y.Z release published in that Friday's window (Friday 14:00 to Saturday 14:00, Paris
#    time) counts as the week's release, so a week closed late still says what shipped.
#
# Environment: REPO, FRIDAY, CLOSE_UNTIL, DECISION, VERSION, REASON (above) and RELEASE_SKIP_FRIDAYS
# (YYYY-MM-DD separated by spaces, "none": no holiday; unset: the default list of
# .github/workflows/release.yml next to this script, so run it from a checkout). Needs bash 4+, GNU
# date, jq and gh. Exit status: 0 when done, 1 when GitHub cannot be read or written (the next run
# tries again) or the default list of holidays cannot be read, 2 on a wrong argument.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() { sed -n '2,/^set -euo/{ /^set -euo/d; s/^# \{0,1\}//; p; }' "${BASH_SOURCE[0]}"; }
die() { printf 'release-milestones: %s\n' "$*" >&2; exit 1; }
bad_arg() { printf 'release-milestones: %s (see --help)\n' "$*" >&2; exit 2; }

DRY=false NOW=now
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        --dry-run) DRY=true; shift ;;
        --now) (($# >= 2)) || bad_arg "--now needs a value"; NOW=$2; shift 2 ;;
        *) bad_arg "unknown argument: $1" ;;
    esac
done
REPO=${REPO:-${GITHUB_REPOSITORY:-}}
FRIDAY=${FRIDAY:-} CLOSE_UNTIL=${CLOSE_UNTIL:-} DECISION=${DECISION:-} VERSION=${VERSION:-} REASON=${REASON:-}
REASON=${REASON//[$'\r\n']/ }
REASON=${REASON%"${REASON##*[![:space:]]}"}   # one line, no space or dot at the end: the note adds its dot
REASON=${REASON%.}
date_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
[[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || bad_arg "set REPO to owner/name"
[[ $FRIDAY =~ $date_re && $(TZ=UTC date -d "$FRIDAY" +%u 2>/dev/null) == 5 ]] || bad_arg "FRIDAY must be a Friday, YYYY-MM-DD, not '$FRIDAY'"
[[ -z $CLOSE_UNTIL || $CLOSE_UNTIL =~ $date_re ]] || bad_arg "CLOSE_UNTIL must be YYYY-MM-DD, not '$CLOSE_UNTIL'"
[[ -z $CLOSE_UNTIL || ! $CLOSE_UNTIL > $FRIDAY ]] || bad_arg "CLOSE_UNTIL ($CLOSE_UNTIL) is after FRIDAY ($FRIDAY)"
[[ $DECISION =~ ^(|release|done|skip|wait|idle)$ ]] || bad_arg "DECISION: release, done or skip, not '$DECISION'"
if [[ -n $CLOSE_UNTIL && $DECISION =~ ^(release|done)$ ]]; then
    [[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || bad_arg "VERSION must be X.Y.Z with DECISION=$DECISION, not '$VERSION'"
fi

# --- the holidays (the same code is in scripts/release-plan.sh) -----------------------------------
# Unset: the default list, from the RELEASE_SKIP_FRIDAYS line of the release workflow. Without that
# line (a copy of the script outside a checkout), stop: it would make a milestone for a holiday.
if [[ -z ${RELEASE_SKIP_FRIDAYS+set} ]]; then
    wf="$ROOT/.github/workflows/release.yml"
    line=$(grep -m 1 "^ *RELEASE_SKIP_FRIDAYS: .*|| '[^']*' }}" "$wf" 2>/dev/null) \
        || die "no default RELEASE_SKIP_FRIDAYS list in $wf: run it from a checkout of the repository, or set RELEASE_SKIP_FRIDAYS (none: no holiday)"
    RELEASE_SKIP_FRIDAYS=$(sed -n "s/^ *RELEASE_SKIP_FRIDAYS: .*|| '\([^']*\)' }}.*/\1/p" <<<"$line")
fi
SKIP=' '
read -ra days <<<"$RELEASE_SKIP_FRIDAYS"
for d in ${days[@]+"${days[@]}"}; do
    if [[ $d == none ]]; then continue; fi
    if [[ $d =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && [[ $(TZ=UTC date -d "$d" +%u 2>/dev/null) == 5 ]]; then
        SKIP+="$d "
    else
        printf 'release-milestones: RELEASE_SKIP_FRIDAYS: %s is not a Friday written YYYY-MM-DD: left out\n' "$d" >&2
    fi
done
is_holiday() { [[ $SKIP == *" $1 "* ]]; }

export TZ=Europe/Paris
now=$(date -d "$NOW" +%s 2>/dev/null) || bad_arg "--now: date cannot read $NOW"
today=$(date -d "@$now" +%F)
plus_days() { date -d "$1 $2 days" +%F; }
utc_at() { date -u -d "@$(date -d "$1 $2" +%s)" +%FT%TZ; }   # utc_at DAY HH:MM (Paris time)

write() {   # write ARGS...: gh api ARGS, or only print it with --dry-run
    if [[ $DRY == true ]]; then
        printf 'dry run: gh api'
        printf ' %q' "$@"
        printf '\n'
    else
        gh api "$@" >/dev/null
    fi
}
list() {   # number, date and state of each Release milestone
    gh api "repos/$REPO/milestones?state=all&per_page=100" --paginate \
        --jq '.[] | select(.title | test("^Release [0-9]{4}-[0-9]{2}-[0-9]{2}$")) | [.number, (.title | ltrimstr("Release ")), .state] | @tsv'
}
number_of() { awk -F'\t' -v d="$1" '$2 == d { print $1; exit }' <<<"$ms"; }
join_and() {   # join_and A B C -> "A, B and C"
    local out='' i
    for ((i = 1; i <= $#; i++)); do
        if ((i == 1)); then out=${!i}; elif ((i == $#)); then out+=" and ${!i}"; else out+=", ${!i}"; fi
    done
    printf '%s' "$out"
}
about() {   # about FRIDAY: the description of its milestone
    local d=$1 p held=()
    printf '%s' "Weekly release: ships on Friday $d from 14:00 Paris time, by the release workflow on its own." \
        " It holds what should ship that day: bug, security and documentation fixes, small agreed enhancements," \
        " and every open pull request that can merge this week. Features and epics stay in their Phase milestone;" \
        " their pull request comes here. What is still open on Friday moves to the next Release milestone."
    p=$(plus_days "$d" -7)
    while is_holiday "$p"; do
        held=("$p" ${held[@]+"${held[@]}"})
        p=$(plus_days "$p" -7)
    done
    if ((${#held[@]} == 1)); then
        printf ' No release on the holiday Friday %s.' "${held[0]}"
    elif ((${#held[@]} > 1)); then
        printf ' No release on the holiday Fridays %s.' "$(join_and "${held[@]}")"
    fi
}

ms=$(list)

# --- 1. the next two shipping Fridays have their milestone
# From the Friday after FRIDAY when FRIDAY's week is closed or closes now, when its window has started
# and it has no milestone, or when its window is over (the same rule is in scripts/release-plan.sh).
state=$(awk -F'\t' -v d="$FRIDAY" '$2 == d { print $3; exit }' <<<"$ms")
first=$FRIDAY
if [[ $state == closed || $CLOSE_UNTIL == "$FRIDAY" ]] \
    || { [[ -z $state ]] && ((now >= $(date -d "$FRIDAY 14:00" +%s))); } \
    || ((now >= $(date -d "$(plus_days "$FRIDAY" 1) 14:00" +%s))); then
    first=$(plus_days "$FRIDAY" 7)
fi
wanted=() d=$first
while ((${#wanted[@]} < 2)); do
    if ! is_holiday "$d"; then wanted+=("$d"); fi
    d=$(plus_days "$d" 7)
done
created=()
for d in "${wanted[@]}"; do
    if [[ -n $(number_of "$d") ]]; then continue; fi
    write -X POST "repos/$REPO/milestones" -f title="Release $d" -f due_on="${d}T12:00:00Z" -f description="$(about "$d")"
    printf 'created Release %s\n' "$d"
    created+=("$d")
done
[[ -n $CLOSE_UNTIL ]] || exit 0
if ((${#created[@]})) && [[ $DRY == false ]]; then ms=$(list); fi

# --- 2. close the weeks up to CLOSE_UNTIL, after moving what is still open to the next week
target='' tnum='' tdate=''
while IFS=$'\t' read -r td tn; do
    if [[ -n $td ]] && ! is_holiday "$td"; then target=$tn tnum=$tn tdate=$td; break; fi
done < <(awk -F'\t' -v d="$CLOSE_UNTIL" '$3 == "open" && $2 > d { print $2 "\t" $1 }' <<<"$ms" | sort)
if [[ -z $target ]]; then
    for d in ${created[@]+"${created[@]}"}; do
        if [[ $d > $CLOSE_UNTIL ]]; then tnum="<new: Release $d>" tdate=$d; break; fi
    done
    [[ $DRY == true && -n $tdate ]] || die "no open Release milestone after $CLOSE_UNTIL to move the open items to"
fi

# Only vX.Y.Z tags, as in scripts/release-plan.sh: a release such as v1.2.0-rc1 is no weekly release.
# The newest 100, one page, as there: drafts and other tags take room in it too.
releases=$(gh api "repos/$REPO/releases?per_page=100" --jq '.[] | select((.draft | not)
    and (.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))) | [.tag_name, .published_at] | @tsv')
released_between() {   # released_between FROM TO (UTC, ISO): the tags published in [FROM, TO), oldest first
    awk -F'\t' -v s="$1" -v e="$2" '$2 >= s && $2 < e { print $2 "\t" $1 }' <<<"$releases" | sort | cut -f 2
}
result_of() {   # result_of DATE: what happened in the week of that Friday
    local d=$1 start end earlier shipped url note
    start=$(utc_at "$d" 14:00)
    end=$(utc_at "$(plus_days "$d" 1)" 14:00)
    earlier=$(released_between "$(utc_at "$(plus_days "$d" -6)" 14:00)" "$start" | tr '\n' ' ')
    earlier=${earlier% }
    shipped=''
    if [[ $d == "$CLOSE_UNTIL" && $DECISION =~ ^(release|done)$ ]]; then
        shipped="v$VERSION"
    else
        shipped=$(released_between "$start" "$end" | tail -n 1)
    fi
    if [[ -n $shipped ]]; then
        url="https://github.com/$REPO/releases/tag/$shipped"
        note="Released $shipped: $url."
    elif is_holiday "$d"; then
        note="No release on Friday: holiday (RELEASE_SKIP_FRIDAYS)."
    elif [[ $d == "$CLOSE_UNTIL" && -n $REASON ]]; then
        note="No release on Friday: $REASON."
    else
        note="No release on Friday: the release workflow got no run in its window."
    fi
    if [[ -n $earlier ]]; then note+=" Released earlier this week: ${earlier// /, }."; fi
    if ((now >= $(date -d "$end" +%s))); then note="Closed after its window. $note"; fi
    printf '%s' "$note"
}

while IFS=$'\t' read -r num date state <&3; do
    [[ -n $num && $state == open && ! $date > $CLOSE_UNTIL ]] || continue
    items=$(gh api "repos/$REPO/issues?milestone=$num&state=open&per_page=100" --paginate --jq '.[].number')
    read -ra item_list <<<"$(tr '\n' ' ' <<<"$items")"
    for i in ${item_list[@]+"${item_list[@]}"}; do
        write -X PATCH "repos/$REPO/issues/$i" -F milestone="$tnum"
        printf 'moved #%s from Release %s to Release %s\n' "$i" "$date" "$tdate"
    done
    note="$(result_of "$date") Moved ${#item_list[@]} open item(s) to Release $tdate."
    old=$(gh api "repos/$REPO/milestones/$num" --jq '.description // ""')
    write -X PATCH "repos/$REPO/milestones/$num" -f state=closed \
        -f description="${old:+$old$'\n\n'}Result ($today): $note"
    printf 'closed Release %s: %s\n' "$date" "$note"
done 3< <(sort -t $'\t' -k 2,2 <<<"$ms")
