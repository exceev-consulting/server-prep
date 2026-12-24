#!/usr/bin/env bash
# release-plan.sh - what the release workflow does now: the weekly release train
# (docs/decisions/0004-weekly-release-train.md). Read only: it reads GitHub with `gh api` and never
# writes there. The plan job of .github/workflows/release.yml runs it; the release-captain routine and
# the Status Board run it with --event preview --json.
#
# Usage:
#   scripts/release-plan.sh [--event schedule|workflow_dispatch|preview] [--actor LOGIN]
#       [--first-actor LOGIN] [--bump auto|patch|minor|major] [--force true|false] [--ref REF]
#       [--now TIME] [--json]
#
#   --event    schedule: a run of the train. workflow_dispatch: a manual release when --actor and
#              --first-actor are both in RELEASE_MAINTAINERS, else a run of the train. preview (the
#              default): what the train would decide if it ran now inside the window (outside it too,
#              except after the window).
#   --actor    the login that started this attempt (github.triggering_actor: a re-run counts as its own).
#   --first-actor
#              the login that started the first attempt (github.actor: a re-run keeps it, and keeps the
#              inputs of that first attempt). Default: --actor. A maintainer's re-run of a dispatch by
#              anyone else is the train, so its inputs never count.
#   --bump     auto (the default): from the labels of the pull requests merged since the last tag,
#              without the skip-changelog ones: any breaking gives major (never automatic: the train
#              skips and a maintainer runs -f bump=major), else any enhancement gives minor, else
#              patch. A train run always uses auto.
#   --force    true: a manual release also ignores a hold, a release-blocker, the e2e tests (running or
#              red) and "nothing user-visible"; never a lint that fails or has not run. Ignored by the train.
#   --ref      the branch or commit to release (default main).
#   --now      the time to plan at, any `date -d` string, read as Paris time (default: now). For tests.
#   --json     one JSON object instead of key=value lines (adds the gates and the merged pull requests).
#
# Prints key=value lines for $GITHUB_OUTPUT: decision, reason, mode, sha, version, bump, friday,
# close_until, ensure, resume, milestone_url. The decision:
#   release  release `sha` as `version` (resume=1: only tag and publish the `release: vX` commit `sha`,
#            the end of a run that stopped after its commit reached main; a hold, a release-blocker, two
#            failed runs or a lint that has not passed on that commit stop it as they stop a release)
#   done     this week's release is out (`version`): only close the week
#   wait     not now (held, blocked, lint or e2e not green...): the next scheduled run decides again;
#            from Saturday 12:00 Paris time (the last call) the train turns it into skip
#   skip     no release this week (`reason`): close the week and move what is still open
#   idle     outside the release window, or the week is already closed: nothing to release
# close_until: the milestones job closes every open "Release YYYY-MM-DD" milestone dated on or before
# it (empty: none). ensure=1: one of the next two shipping Fridays has no milestone yet.
#
# The release window: Friday 14:00 to Saturday 14:00, Paris time (TZ=Europe/Paris: tzdata follows
# daylight saving time, which changes on Sundays only). A train run releases only inside it.
#
# Environment:
#   REPO                  owner/name (default: GITHUB_REPOSITORY)
#   RELEASE_MAINTAINERS   the logins whose dispatch is a manual release (default: nobody)
#   RELEASE_HOLD          a maintainer's reason to hold the train (the repository variable)
#   RELEASE_SKIP_FRIDAYS  Fridays with no release, YYYY-MM-DD separated by spaces ("none": no
#                         holiday). Unset: the default list of .github/workflows/release.yml, next to
#                         this script: run it from a checkout (a copy of the script alone stops with
#                         exit status 1 instead of planning without the holidays).
#   With --event preview, each of these two that is unset is read from the repository variable of
#   that name, as the workflow passes it on. The JSON names where the holidays came from
#   (skipFridaysSource: environment, variable or workflow).
# Needs bash 4+, GNU date, jq and gh (logged in, or GH_TOKEN). Exit status: 0 for every decision,
# 1 when GitHub or the default list of holidays cannot be read, 2 on a wrong argument.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() { sed -n '2,/^set -euo/{ /^set -euo/d; s/^# \{0,1\}//; p; }' "${BASH_SOURCE[0]}"; }
die() { printf 'release-plan: %s\n' "$*" >&2; exit 1; }
bad_arg() { printf 'release-plan: %s (see --help)\n' "$*" >&2; exit 2; }

EVENT=preview ACTOR='' FIRST_ACTOR='' FIRST_SET=0 BUMP=auto FORCE=false REF=main NOW=now JSON=0
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        --json) JSON=1; shift; continue ;;
        --event|--actor|--first-actor|--bump|--force|--ref|--now)
            (($# >= 2)) || bad_arg "$1 needs a value" ;;
        *) bad_arg "unknown argument: $1" ;;
    esac
    case $1 in
        --event) EVENT=$2 ;;
        --actor) ACTOR=$2 ;;
        --first-actor) FIRST_ACTOR=$2 FIRST_SET=1 ;;
        --bump) BUMP=$2 ;;
        --force) FORCE=$2 ;;
        --ref) REF=$2 ;;
        --now) NOW=$2 ;;
    esac
    shift 2
done
[[ $EVENT =~ ^(schedule|workflow_dispatch|preview)$ ]] || bad_arg "--event: schedule, workflow_dispatch or preview, not $EVENT"
[[ $BUMP =~ ^(auto|patch|minor|major)$ ]] || bad_arg "--bump: auto, patch, minor or major, not $BUMP"
[[ $FORCE =~ ^(true|false)$ ]] || bad_arg "--force: true or false, not $FORCE"
[[ $REF =~ ^[A-Za-z0-9._/-]+$ ]] || bad_arg "--ref: a branch or a commit, not $REF"
if ((!FIRST_SET)); then FIRST_ACTOR=$ACTOR; fi

REPO=${REPO:-${GITHUB_REPOSITORY:-}}
[[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || bad_arg "set REPO to owner/name"
# A preview run outside the workflow reads the repository variables that the workflow passes on, when
# they are not in its environment (HTTP 404: not set). Without a token that may read them, it warns and
# goes on without them.
repo_var() {   # repo_var NAME: prints the value; 1 when it is not set or cannot be read
    local out
    if out=$(gh api "repos/$REPO/actions/variables/$1" --jq .value 2>&1); then printf '%s' "$out"; return 0; fi
    if [[ $out != *"HTTP 404"* ]]; then
        printf 'release-plan: cannot read the repository variable %s (%s): the preview goes on without it\n' "$1" "${out%%$'\n'*}" >&2
    fi
    return 1
}
skip_source=environment
if [[ -z ${RELEASE_SKIP_FRIDAYS+set} ]]; then skip_source=workflow; fi
if [[ $EVENT == preview ]]; then
    if [[ -z ${RELEASE_HOLD+set} ]] && v=$(repo_var RELEASE_HOLD); then RELEASE_HOLD=$v; fi
    if [[ -z ${RELEASE_SKIP_FRIDAYS+set} ]] && v=$(repo_var RELEASE_SKIP_FRIDAYS); then
        RELEASE_SKIP_FRIDAYS=$v skip_source=variable
    fi
fi
HOLD=${RELEASE_HOLD:-}
HOLD=${HOLD//[$'\r\n']/ }

# --- the holidays (the same code is in scripts/release-milestones.sh) ----------------------------
# Unset: the default list, from the RELEASE_SKIP_FRIDAYS line of the release workflow. Without that
# line (a copy of the script outside a checkout), stop: a plan without the holidays is wrong.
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
        printf 'release-plan: RELEASE_SKIP_FRIDAYS: %s is not a Friday written YYYY-MM-DD: left out\n' "$d" >&2
    fi
done
is_holiday() { [[ $SKIP == *" $1 "* ]]; }

# --- when: this week's Friday and its window, in Paris time ----------------------------------------
export TZ=Europe/Paris
now=$(date -d "$NOW" +%s 2>/dev/null) || bad_arg "--now: date cannot read $NOW"
dow=$(date -d "@$now" +%u)
today=$(date -d "@$now" +%F)
if ((dow == 6)); then
    friday=$(date -d "$today -1 days" +%F)
else
    friday=$(date -d "$today $(((5 - dow + 7) % 7)) days" +%F)
fi
saturday=$(date -d "$friday +1 days" +%F)
start=$(date -d "$friday 14:00" +%s)
last_call=$(date -d "$saturday 12:00" +%s)
end=$(date -d "$saturday 14:00" +%s)
utc() { date -u -d "@$1" +%FT%TZ; }
in_window=false at_last_call=false after_window=false
if ((now >= start && now < end)); then in_window=true; fi
if ((now >= last_call && now < end)); then at_last_call=true; fi
if ((now >= end)); then after_window=true; fi

# --- who: a maintainer's dispatch is a manual release. A schedule, or a dispatch or re-run by anyone
# else (the routines' app included), is the train: its inputs are ignored. A re-run keeps the inputs
# of the first attempt, so both the one who started the run and the one who started this attempt
# must be maintainers: a maintainer's re-run of the app's dispatch is the train.
mode=train
is_maintainer() {
    local m
    read -ra maintainers <<<"${RELEASE_MAINTAINERS:-}"
    for m in ${maintainers[@]+"${maintainers[@]}"}; do
        if [[ -n $1 && $1 == "$m" ]]; then return 0; fi
    done
    return 1
}
if [[ $EVENT == preview ]]; then
    mode=preview
elif [[ $EVENT == workflow_dispatch ]] && is_maintainer "$ACTOR" && is_maintainer "$FIRST_ACTOR"; then
    mode=manual
fi
if [[ $mode != manual ]]; then BUMP=auto FORCE=false; fi
forced=false
if [[ $mode == manual && $FORCE == true ]]; then forced=true; fi

api() { gh api "$@"; }
raw() { gh api -H 'Accept: application/vnd.github.raw+json' "$@"; }
exists() {   # exists PATH: 0 when GitHub has it, 1 on HTTP 404; stops on any other error
    local err
    if err=$(gh api --silent "$1" 2>&1 >/dev/null); then return 0; fi
    if [[ $err == *"HTTP 404"* ]]; then return 1; fi
    die "cannot read $1: $err"
}

# --- the weekly milestones: number, date and state of each "Release YYYY-MM-DD"
ms=$(api "repos/$REPO/milestones?state=all&per_page=100" --paginate \
    --jq '.[] | select(.title | test("^Release [0-9]{4}-[0-9]{2}-[0-9]{2}$")) | [.number, (.title | ltrimstr("Release ")), .state] | @tsv')
ms_field() { awk -F'\t' -v d="$1" -v f="$2" '$2 == d { print $f; exit }' <<<"$ms"; }
open_until() { awk -F'\t' -v d="$1" '$3 == "open" && $2 <= d { n++ } END { exit !n }' <<<"$ms"; }
week_state=$(ms_field "$friday" 3)
week_state=${week_state:-absent}
week_number=$(ms_field "$friday" 1)
milestone_url=''
if [[ -n $week_number ]]; then milestone_url="https://github.com/$REPO/milestone/$week_number"; fi

# --- main: its commit (the version in server-prep.sh there is read below, when it is needed)
head=$(api "repos/$REPO/commits/$REF" --jq '.sha')
[[ $head =~ ^[0-9a-f]{7,40}$ ]] || die "no commit for $REF"
sha=$head cur='' last_tag=''

decision='' reason='' resume=0 version='' bump='' level='' close_cand=''
visible=0 unlinked=0 unreleased=0 prs='[]' blockers='' lint='' e2e='' failed_runs=0 compared=0
set_decision() { decision=$1; reason=$2; }

# --- the releases published lately: tag and time. Only vX.Y.Z tags count: a release such as
# v1.2.0-rc1 is no weekly release, and the milestones job takes `version` as X.Y.Z. One page of the
# newest 100 (drafts and other tags take room in it too): about two years of weekly releases.
releases=''
if [[ $mode != manual ]]; then
    releases=$(api "repos/$REPO/releases?per_page=100" --jq '.[] | select((.draft | not)
        and (.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))) | [.tag_name, .published_at] | @tsv')
fi
released_in() {   # released_in FRIDAY: the newest release published in that Friday's window, if any
    local s e
    s=$(utc "$(date -d "$1 14:00" +%s)")
    e=$(utc "$(date -d "$(date -d "$1 +1 days" +%F) 14:00" +%s)")
    awk -F'\t' -v s="$s" -v e="$e" '$2 >= s && $2 < e { print $2 "\t" $1 }' <<<"$releases" | sort | tail -n 1 | cut -f 2
}
week_release=$(released_in "$friday")

# --- 1. the window, the week, the holidays (the train; a preview after the window too)
if [[ $mode == train && $in_window == false ]] || [[ $mode == preview && $after_window == true ]]; then
    set_decision idle "outside the release window (Friday 14:00 to Saturday 14:00, Paris time)"
    # The late cleanup: an open week whose window is over got no run that could close it (GitHub
    # dropped or delayed them all). Close it now, with the latest such week.
    stale=$(awk -F'\t' -v f="$friday" -v incl="$after_window" \
        '$3 == "open" && ($2 < f || (incl == "true" && $2 == f)) { print $2 }' <<<"$ms" | sort | tail -n 1)
    if [[ -n $stale ]]; then
        late=$(released_in "$stale")
        if [[ -n $late ]]; then
            set_decision "done" "released $late in the window of Friday $stale"
            version=${late#v}
        elif is_holiday "$stale"; then
            set_decision skip "holiday: no release on Friday $stale (RELEASE_SKIP_FRIDAYS)"
        else
            set_decision skip "the window of Friday $stale ended without a release: no run of the release workflow could release in it"
        fi
        close_cand=$stale
    fi
elif [[ $mode != manual && $week_state == closed ]]; then
    set_decision idle "the week of Friday $friday is already closed"
elif [[ $mode != manual && -n $week_release ]]; then
    set_decision "done" "released $week_release this week"
    version=${week_release#v}
elif [[ $mode != manual ]] && is_holiday "$friday"; then
    set_decision skip "holiday: no release on Friday $friday (RELEASE_SKIP_FRIDAYS)"
fi

if [[ -z $decision ]] || ((JSON)); then
    prep=$(raw "repos/$REPO/contents/server-prep.sh?ref=$head")
    cur=$(sed -n 's/^PREP_VERSION="\([^"]*\)"$/\1/p' <<<"$prep")
    cur=${cur%%$'\n'*}
    [[ $cur =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "no PREP_VERSION=\"X.Y.Z\" line in server-prep.sh at $head"
    last_tag="v$cur"
fi

# The facts the gates read, for the commit `sha`: failed release runs in the window, open
# release-blocker items, lint on `sha` and the newest e2e run of main.
read_gates() {
    local id runs n
    if [[ $mode == train ]] || [[ $mode == preview && $in_window == true ]]; then
        # A failed release run: a run of this workflow on main whose release job failed. A plan job
        # stopped by a GitHub error, a failed milestones job or a run from another branch tried no release.
        failed_runs=0
        runs=$(api "repos/$REPO/actions/workflows/release.yml/runs?branch=main&created=%3E%3D$(utc "$start")&per_page=100" \
            --jq '.workflow_runs[] | select(.conclusion == "failure") | .id')
        for id in $runs; do
            [[ $id =~ ^[0-9]+$ ]] || die "not a run id: $id"
            n=$(api "repos/$REPO/actions/runs/$id/jobs?per_page=100" \
                --jq '[.jobs[] | select(.name == "release" and .conclusion == "failure")] | length')
            if ((n > 0)); then failed_runs=$((failed_runs + 1)); fi
        done
    fi
    blockers=$(api "repos/$REPO/issues?state=open&labels=release-blocker&per_page=100" --paginate --jq '.[] | "#\(.number)"')
    blockers=$(tr '\n' ' ' <<<"$blockers")
    blockers=${blockers% }
    # The check-runs named lint on the commit, the latest of each (GitHub's default filter): one that
    # fails wins over one that passed (the release posts its own lint on its commit).
    lint=$(api "repos/$REPO/commits/$sha/check-runs?check_name=lint&per_page=100" \
        --jq '[.check_runs[] | if .status != "completed" then "pending" else .conclusion end]
            | if length == 0 then "missing"
              elif any(.[]; . != "success" and . != "pending" and . != "neutral" and . != "skipped") then "failure"
              elif any(.[]; . == "pending") then "pending" else "success" end')
    # The newest e2e run of main that is not a pull request's (a fork's branch may be called main),
    # skipping cancelled ones: running, or how it ended. none: no run yet.
    e2e=$(api "repos/$REPO/actions/workflows/e2e.yml/runs?branch=main&per_page=20" \
        --jq '[.workflow_runs[] | select(.event != "pull_request" and .event != "pull_request_target" and .head_branch == "main")
                | select(.status != "completed" or (.conclusion != "cancelled" and .conclusion != "skipped"))]
            | if length == 0 then "none" elif .[0].status != "completed" then "running" else .[0].conclusion end')
}

# --- 2. a release that stopped halfway: its "release: vX" commit is on main, its tag or its
# release is missing. Finish it: tag and publish that commit (main may have moved since). The gates
# that a maintainer or main can close after the commit still stop it: two failed runs, a hold, a
# release-blocker (force passes these two) and lint on that commit. The e2e tests and the bump were
# read when the commit was made.
resume_or_wait() {   # resume_or_wait WHAT NEXT: the release of `sha` as $cur, unless a gate stops it
    read_gates
    if ((failed_runs >= 2)); then
        set_decision skip "$failed_runs release runs failed in this window: a maintainer must look at them ($1)"
    elif [[ -n $HOLD && $forced == false ]]; then
        set_decision wait "held by a maintainer: $HOLD ($1)"
    elif [[ -n $blockers && $forced == false ]]; then
        set_decision wait "blocked by $blockers (label release-blocker; $1)"
    elif [[ $lint == failure ]]; then
        set_decision wait "lint fails on $sha: fix it first (force never skips lint; $1)"
    elif [[ $lint != success ]]; then
        set_decision wait "lint has not passed on $sha yet ($lint; $1)"
    else
        set_decision release "$1: $2"
        resume=1 version=$cur bump=resume
        if [[ $forced == true ]]; then reason+=" (forced by a maintainer)"; fi
    fi
}
release_commit() {   # the "release: $last_tag" commit in main's history of server-prep.sh; empty: none
    api "repos/$REPO/commits?sha=$head&path=server-prep.sh&per_page=30" \
        --jq "[.[] | select((.commit.message | split(\"\\n\")[0]) == \"release: $last_tag\") | .sha][0] // empty"
}
if [[ -z $decision ]]; then
    if exists "repos/$REPO/git/ref/tags/$last_tag"; then
        if ! exists "repos/$REPO/releases/tags/$last_tag"; then
            obj=$(api "repos/$REPO/git/ref/tags/$last_tag" --jq '[.object.type, .object.sha] | join(" ")')
            if [[ ${obj%% *} == tag ]]; then
                sha=$(api "repos/$REPO/git/tags/${obj#* }" --jq '.object.sha')
            else
                sha=${obj#* }
            fi
            # Publish only the release commit on main: a tag moved to any other commit (a branch that
            # never reached main) would run that commit's scripts in the release job and ship them.
            rel=$(release_commit)
            if [[ -z $rel || $sha != "$rel" ]]; then
                set_decision wait "$last_tag points to $sha, which is not the \"release: $last_tag\" commit on main: a maintainer must look"
                sha=$head
            else
                resume_or_wait "$last_tag is tagged but not published" "publish it"
            fi
        fi
    else
        rel=$(release_commit)
        if [[ -n $rel ]]; then
            sha=$rel
            resume_or_wait "$last_tag is on main but not tagged or published" "finish it"
        else
            set_decision wait "server-prep.sh says $cur at $head, but there is no tag $last_tag and no \"release: $last_tag\" commit: a maintainer must look"
        fi
    fi
fi

# --- 3. what was merged since the last release: one pull request per commit (squash merges)
if [[ -z $decision ]]; then
    compared=1
    commits=$(api "repos/$REPO/compare/$last_tag...$sha?per_page=100" --paginate \
        --jq '.commits[] | select(.commit.message | startswith("release: v") | not) | .sha')
    read -ra commit_list <<<"$(tr '\n' ' ' <<<"$commits")"
    for c in ${commit_list[@]+"${commit_list[@]}"}; do
        pr=$(api "repos/$REPO/commits/$c/pulls" \
            --jq '[.[] | select(.merged_at != null and .base.ref == "main") | {number, labels: [.labels[].name]}][0] // empty')
        if [[ -z $pr ]]; then
            unlinked=$((unlinked + 1))   # no pull request: it ships all the same
            continue
        fi
        prs=$(jq -c --argjson p "$pr" 'if any(.[]; .number == $p.number) then . else . + [$p] end' <<<"$prs")
    done
    prs=$(jq -c 'map(. + {visible: (.labels | index("skip-changelog") | not)})' <<<"$prs")
    visible=$(($(jq '[.[] | select(.visible)] | length' <<<"$prs") + unlinked))
    level=$(jq -r '[.[] | select(.visible) | .labels[]] as $l
        | if ($l | index("breaking")) then "major" elif ($l | index("enhancement")) then "minor" else "patch" end' <<<"$prs")
    breaking=$(jq -r '[.[] | select(.visible and (.labels | index("breaking"))) | "#\(.number)"] | join(" ")' <<<"$prs")
    changelog=$(raw "repos/$REPO/contents/CHANGELOG.md?ref=$sha")
    unreleased=$(awk '/^## \[/ { if (f) stop = 1; f = !stop && /^## \[Unreleased\]/; next } f && /^- / { n++ } END { print n + 0 }' <<<"$changelog")
    bump=$level
    if [[ $BUMP != auto ]]; then bump=$BUMP; fi

    # --- 4. the gates: every fact first (the preview shows them all), then the first that fails decides
    read_gates

    if ((failed_runs >= 2)); then
        set_decision skip "$failed_runs release runs failed in this window: a maintainer must look at them"
    elif ((visible == 0 && unreleased == 0)) && [[ $forced == false ]]; then
        set_decision skip "nothing user-visible was merged since $last_tag"
    elif [[ $level == major && $BUMP == auto ]]; then
        if [[ $mode == manual ]]; then
            set_decision wait "pull request $breaking is labelled breaking: run it again with -f bump=major"
        else
            set_decision skip "pull request $breaking is labelled breaking: a major release is never automatic, a maintainer runs it with -f bump=major"
        fi
    elif [[ -n $HOLD && $forced == false ]]; then
        set_decision wait "held by a maintainer: $HOLD"
    elif [[ -n $blockers && $forced == false ]]; then
        set_decision wait "blocked by $blockers (label release-blocker)"
    elif [[ $lint == failure ]]; then
        set_decision wait "lint fails on $sha: fix main first (force never skips lint)"
    elif [[ $lint != success ]]; then
        set_decision wait "lint has not passed on $sha yet ($lint)"
    elif [[ $e2e == running && $forced == false ]]; then
        set_decision wait "the e2e tests are running on main"
    elif [[ $e2e != success && $e2e != none && $forced == false ]]; then
        set_decision wait "the last e2e run on main ended in $e2e: re-run it or fix main"
    else
        IFS=. read -r ma mi pa <<<"$cur"
        case $bump in
            major) version="$((ma + 1)).0.0" ;;
            minor) version="$ma.$((mi + 1)).0" ;;
            *) version="$ma.$mi.$((pa + 1))" ;;
        esac
        if exists "repos/$REPO/git/ref/tags/v$version"; then
            set_decision wait "tag v$version already exists while server-prep.sh says $cur: a maintainer must look"
            version=''
        else
            set_decision release "$visible user-visible change(s) since $last_tag: $bump release"
            if [[ $forced == true ]]; then reason+=" (forced by a maintainer)"; fi
        fi
    fi
fi

# --- 5. the last call: from Saturday 12:00 Paris time, what still waits is no release this week
if [[ $mode != manual && $decision == wait && $at_last_call == true ]]; then
    set_decision skip "$reason (still waiting at the last call, Saturday 12:00 Paris time)"
fi

# --- 6. the milestones: what to close (only when one is open), and whether the next two shipping
# Fridays have theirs. They start the Friday after this one when its week is closed or closes now, when
# its window has started and it has no milestone, or when its window is over (the same rule is in
# scripts/release-milestones.sh).
if [[ $mode == train && $in_window == true && $decision =~ ^(release|done|skip)$ ]]; then close_cand=$friday; fi
close_until=''
if [[ -n $close_cand ]] && open_until "$close_cand"; then close_until=$close_cand; fi
first=$friday
if [[ $week_state == closed || $close_until == "$friday" || $after_window == true ]] \
    || { [[ $week_state == absent ]] && ((now >= start)); }; then
    first=$(date -d "$friday +7 days" +%F)
fi
ensure=0 wanted=() d=$first
while ((${#wanted[@]} < 2)); do
    if ! is_holiday "$d"; then wanted+=("$d"); fi
    d=$(date -d "$d +7 days" +%F)
done
for d in "${wanted[@]}"; do
    if [[ -z $(ms_field "$d" 1) ]]; then ensure=1; fi
done

reason=${reason//[$'\r\n']/ }
if ((JSON)); then
    jq -n --arg decision "$decision" --arg reason "$reason" --arg mode "$mode" --arg sha "$sha" --arg head "$head" \
        --arg version "$version" --arg bump "$bump" --arg level "$level" --arg last_tag "$last_tag" \
        --arg friday "$friday" --arg window_start "$(utc "$start")" --arg last_call "$(utc "$last_call")" \
        --arg window_end "$(utc "$end")" --argjson in_window "$in_window" --arg skip "$SKIP" --arg skip_source "$skip_source" \
        --arg close_until "$close_until" --arg milestone_url "$milestone_url" --argjson resume "$resume" \
        --argjson ensure "$ensure" --arg wanted "${wanted[*]}" --arg hold "$HOLD" --arg blockers "$blockers" \
        --arg lint "$lint" --arg e2e "$e2e" --argjson failed_runs "$failed_runs" --argjson visible "$visible" \
        --argjson unlinked "$unlinked" --argjson unreleased "$unreleased" --argjson prs "$prs" \
        '{decision: $decision, reason: $reason, mode: $mode, sha: $sha, head: $head, version: $version,
          bump: $bump, level: $level, lastTag: $last_tag, friday: $friday, windowStart: $window_start,
          lastCall: $last_call, windowEnd: $window_end, inWindow: $in_window,
          holiday: ($skip | contains(" " + $friday + " ")), skipFridays: ($skip | split(" ") | map(select(. != ""))),
          skipFridaysSource: $skip_source,
          closeUntil: $close_until, milestoneUrl: $milestone_url, resume: ($resume == 1),
          ensure: ($ensure == 1), nextMilestones: ($wanted | split(" ")),
          gates: {hold: $hold, blockers: ($blockers | split(" ") | map(select(. != ""))), lint: $lint, e2e: $e2e,
                  failedRuns: $failed_runs},
          visiblePrs: $visible, unlinkedCommits: $unlinked, unreleasedLines: $unreleased,
          changelogGap: ($visible > 0 and $unreleased == 0), prs: $prs}'
else
    printf '%s=%s\n' decision "$decision" reason "$reason" mode "$mode" sha "$sha" version "$version" \
        bump "$bump" friday "$friday" close_until "$close_until" ensure "$ensure" resume "$resume" \
        milestone_url "$milestone_url"
fi

if [[ -n ${GITHUB_STEP_SUMMARY:-} && $mode != preview ]]; then
    {
        printf '### Release plan: %s\n\n' "$decision"
        printf -- '- Why: %s\n' "$reason"
        printf -- "- Mode: %s; week of Friday %s; main at \`%s\`\n" "$mode" "$friday" "$head"
        if [[ -n $version ]]; then printf -- '- Version: %s -> v%s (%s)\n' "$last_tag" "$version" "$bump"; fi
        if ((compared)); then
            printf -- '- Since %s: %s user-visible change(s), %s line(s) under [Unreleased]; lint %s, e2e %s\n' \
                "$last_tag" "$visible" "$unreleased" "$lint" "$e2e"
        elif [[ -n $lint ]]; then
            printf -- "- %s, stopped halfway, at \`%s\`: lint %s\n" "$last_tag" "$sha" "$lint"
        fi
        if ((visible > 0 && unreleased == 0)); then
            printf -- '- No line under [Unreleased]: the release notes list only the pull requests\n'
        fi
        jq -r --arg repo "$REPO" '.[] | "  - [#\(.number)](https://github.com/\($repo)/pull/\(.number)): \(.labels | join(", "))"' <<<"$prs"
    } >> "$GITHUB_STEP_SUMMARY"
fi
