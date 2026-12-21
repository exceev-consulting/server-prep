#!/usr/bin/env bash
# shellcheck disable=SC2016  # the checks run with bash -c: their $ expand there
# Tests scripts/release-plan.sh, the plan of the weekly release train
# (docs/decisions/0004-weekly-release-train.md): the window in Paris time (winter and summer), the bump
# from the labels, the gates (nothing user-visible, breaking, hold, release-blocker, lint, e2e, failed
# runs, a tag that exists), the last call, the holidays, a week released, closed or left open, a release
# that stopped halfway, a maintainer's manual release and anyone else's dispatch, which is the train.
# Then it runs four steps of .github/workflows/release.yml as GitHub runs them (bash -eo pipefail):
# the plan, the re-run check, the move of main (a main that moved during the run, a 502 after the move)
# and the tag and release (a draft left by a run that stopped during the upload).
# A fake gh answers from JSON files made here (tests/release-milestones.sh uses it too). No network, no
# root, nothing on the host changes. Needs jq and GNU date with the Europe/Paris time zone.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLAN="$ROOT/scripts/release-plan.sh"
WORKFLOW="$ROOT/.github/workflows/release.yml"
command -v jq >/dev/null || { printf 'not ok: jq is needed\n'; exit 1; }
if [[ $(TZ=Europe/Paris date -d '2026-07-01 12:00 UTC' +%H 2>/dev/null) != 14 ]]; then
    printf 'not ok: GNU date with the Europe/Paris time zone is needed\n'
    exit 1
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export REPO=example/server-prep RELEASE_MAINTAINERS="maint-a maint-b" RELEASE_SKIP_FRIDAYS="2026-12-25 2027-01-01"
unset RELEASE_HOLD GITHUB_STEP_SUMMARY GITHUB_OUTPUT GITHUB_ENV GITHUB_REPOSITORY   # CI sets it: the REPO= checks need it gone
fail=0

# --- fake gh: begin (tests/release-milestones.sh loads the lines up to "fake gh: end")
write_fake_gh() {   # write_fake_gh DIR: DIR/gh answers `gh api` from the files of the world $FAKE_GH
    cat > "$1/gh" <<'EOF'
#!/usr/bin/env bash
# Fake gh: answers `gh api` from the JSON files of $FAKE_GH and changes its milestones, issues, tags,
# releases and main as GitHub would; `gh release view|create|upload|edit` too. Each call goes to
# $FAKE_GH/calls.log (the first line of each field). A call whose "METHOD path" (or "release SUB TAG")
# matches a regex of $FAKE_GH/fail fails with HTTP 502.
set -u
w=${FAKE_GH:?}
if [[ ${1:-} == release ]]; then
    sub=${2:-} tag=${3:-} rfilter='' undraft=0
    shift 3
    printf 'release %s %s\n' "$sub" "$tag" >> "$w/calls.log"
    if [[ -s $w/fail ]] && grep -qE -f "$w/fail" <<<"release $sub $tag"; then
        echo "gh: Server Error (HTTP 502)" >&2
        exit 1
    fi
    while (($#)); do
        case $1 in
            --jq) rfilter=$2; shift 2 ;;
            --draft=false) undraft=1; shift ;;
            *) shift ;;
        esac
    done
    rel=$(jq --arg t "$tag" '[.[] | select(.tag_name == $t)][0] // empty' "$w/releases.json")
    keep() { jq "$@" "$w/releases.json" > "$w/releases.json.tmp" && mv "$w/releases.json.tmp" "$w/releases.json"; }
    case $sub in
        view)   # drafts too, as gh finds them by their tag
            [[ -n $rel ]] || { echo "release not found" >&2; exit 1; }
            rel=$(jq '{isDraft: .draft, tagName: .tag_name}' <<<"$rel")
            if [[ -n $rfilter ]]; then jq -r "$rfilter" <<<"$rel"; else printf '%s\n' "$rel"; fi ;;
        create)   # a draft while it uploads; $FAKE_GH/upload-stops: the run stops there
            [[ -z $rel ]] || { echo "a release with the same tag name already exists" >&2; exit 1; }
            keep --arg t "$tag" '[{tag_name: $t, published_at: "2026-12-18T13:50:00Z", draft: true}] + .'
            if [[ -f $w/upload-stops ]]; then echo "fake gh: the upload stopped" >&2; exit 1; fi
            keep --arg t "$tag" 'map(if .tag_name == $t then .draft = false else . end)' ;;
        upload)
            [[ -n $rel ]] || { echo "release not found" >&2; exit 1; } ;;
        edit)
            [[ -n $rel ]] || { echo "release not found" >&2; exit 1; }
            if ((undraft)); then keep --arg t "$tag" 'map(if .tag_name == $t then .draft = false else . end)'; fi ;;
        *) echo "fake gh: no answer for release $sub" >&2; exit 3 ;;
    esac
    exit 0
fi
[[ ${1:-} == api ]] || { echo "fake gh: only gh api and gh release, not: $*" >&2; exit 2; }
shift
method='' path='' filter='' silent=0 input=0 fields=()
while (($#)); do
    case $1 in
        -X) method=$2; shift 2 ;;
        -H) shift 2 ;;
        --jq) filter=$2; shift 2 ;;
        --paginate) shift ;;
        --silent) silent=1; shift ;;
        --input) input=1; shift 2 ;;
        -f|-F) fields+=("$2"); shift 2 ;;
        -*) echo "fake gh: unknown option $1" >&2; exit 2 ;;
        *) path=$1; shift ;;
    esac
done
if ((input)); then cat >/dev/null; fi
if [[ -z $method ]]; then
    if ((${#fields[@]} || input)); then method=POST; else method=GET; fi   # as gh does
fi
{
    printf '%s %s' "$method" "$path"
    for f in ${fields[@]+"${fields[@]}"}; do printf ' %s' "${f%%$'\n'*}"; done
    printf '\n'
} >> "$w/calls.log"
if [[ -s $w/fail ]] && grep -qE -f "$w/fail" <<<"$method $path"; then
    echo "gh: Server Error (HTTP 502)" >&2
    exit 1
fi
query=''
if [[ $path == *\?* ]]; then query=${path#*\?}; fi
route=${path%%\?*}
route=${route#repos/*/*/}
param() {   # param NAME: its value in the query string
    local p ps
    IFS='&' read -ra ps <<<"$query"
    for p in ${ps[@]+"${ps[@]}"}; do
        if [[ $p == "$1="* ]]; then printf '%s' "${p#*=}"; return; fi
    done
}
field() {   # field NAME: the value of -f/-F NAME=...
    local f
    for f in ${fields[@]+"${fields[@]}"}; do
        if [[ $f == "$1="* ]]; then printf '%s' "${f#*=}"; return; fi
    done
}
has_field() { [[ " ${fields[*]+${fields[*]}}" == *" $1="* ]]; }
out() {   # out JSON: the answer, through --jq as gh does
    if ((silent)); then return 0; fi
    if [[ -n $filter ]]; then jq -r "$filter" <<<"$1"; else printf '%s\n' "$1"; fi
}
missing() { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
read_or() { if [[ -f $w/$1 ]]; then cat "$w/$1"; else printf '%s' "$2"; fi; }
save() { jq "${@:2}" "$w/$1" > "$w/$1.tmp" && mv "$w/$1.tmp" "$w/$1"; }   # save FILE JQ-ARGS...
case "$method $route" in
    "GET milestones")
        out "$(cat "$w/milestones.json")" ;;
    "POST milestones")
        new=$(jq --arg t "$(field title)" --arg due "$(field due_on)" --arg d "$(field description)" \
            '{number: ((map(.number) | max // 0) + 1), title: $t, state: "open", due_on: $due, description: $d}' \
            "$w/milestones.json")
        save milestones.json --argjson m "$new" '. + [$m]'
        out "$new" ;;
    "GET milestones/"*)
        m=$(jq --argjson n "${route#milestones/}" '.[] | select(.number == $n)' "$w/milestones.json")
        [[ -n $m ]] || missing
        out "$m" ;;
    "PATCH milestones/"*)
        hs=false hd=false
        if has_field state; then hs=true; fi
        if has_field description; then hd=true; fi
        save milestones.json --argjson n "${route#milestones/}" --arg s "$(field state)" --arg d "$(field description)" \
            --argjson hs "$hs" --argjson hd "$hd" \
            'map(if .number == $n then (if $hs then .state = $s else . end) | (if $hd then .description = $d else . end) else . end)'
        out '{}' ;;
    "GET issues")
        out "$(jq --arg m "$(param milestone)" --arg s "$(param state)" --arg l "$(param labels)" \
            '[.[] | select($m == "" or ((.milestone // {}).number | tostring) == $m)
                  | select($s == "" or $s == "all" or .state == $s)
                  | select($l == "" or any(.labels[]?; .name == $l))]' "$w/issues.json")" ;;
    "PATCH issues/"*)
        save issues.json --argjson n "${route#issues/}" --argjson m "$(field milestone)" \
            'map(if .number == $n then .milestone = {number: $m} else . end)'
        out '{}' ;;
    "GET releases")   # one page, newest first, as GitHub: per_page of them (30 without it)
        n=$(param per_page)
        out "$(read_or releases.json '[]' | jq --argjson n "${n:-30}" '.[:$n]')" ;;
    "GET releases/tags/"*)
        r=$(jq --arg t "${route#releases/tags/}" '.[] | select(.tag_name == $t and (.draft | not))' "$w/releases.json")
        [[ -n $r ]] || missing
        out "$r" ;;
    "GET git/ref/tags/"*)
        r=$(jq --arg t "${route#git/ref/tags/}" '.[$t] // empty | {ref: "refs/tags/\($t)", object: .}' "$w/tags.json")
        [[ -n $r ]] || missing
        out "$r" ;;
    "GET git/tags/"*)
        r=$(jq --arg s "${route#git/tags/}" '.[$s] // empty | {object: {type: "commit", sha: .}}' "$w/tagobjs.json")
        [[ -n $r ]] || missing
        out "$r" ;;
    "GET git/ref/heads/main")
        out "$(jq '{object: {sha: .main}}' "$w/refs.json")" ;;
    "PATCH git/refs/heads/main")
        if [[ -f $w/main-refuses ]]; then echo "gh: Update is not a fast forward (HTTP 422)" >&2; exit 1; fi
        save refs.json --arg s "$(field sha)" '.main = $s'
        if [[ -f $w/main-answers-502 ]]; then echo "gh: Server Error (HTTP 502)" >&2; exit 1; fi   # moved all the same
        out '{}' ;;
    "POST git/tags")
        save tagobjs.json --arg o "$(field object)" '. + {"7a9feed": $o}'
        out '{"sha": "7a9feed"}' ;;
    "POST git/refs")
        save tags.json --arg r "$(field ref)" --arg s "$(field sha)" '. + {($r | ltrimstr("refs/tags/")): {type: "tag", sha: $s}}'
        out '{}' ;;
    "POST git/trees") out '{"sha": "7ee0002"}' ;;
    "POST git/commits") out '{"sha": "c0ffeeb"}' ;;
    "POST check-runs") out '{}' ;;
    "GET commits")
        out "$(read_or history.json '[]')" ;;
    "GET commits/"*/pulls)
        c=${route#commits/}
        out "$(read_or "pulls/${c%/pulls}.json" '[]')" ;;
    "GET commits/"*/check-runs)
        c=${route#commits/}
        out "$(read_or "checks/${c%/check-runs}.json" '{"check_runs": []}')" ;;
    "GET commits/"*)
        ref=${route#commits/}
        sha=$(jq -r --arg r "$ref" '.[$r] // empty' "$w/refs.json")
        out "$(jq -n --arg s "${sha:-$ref}" '{sha: $s}')" ;;
    "GET contents/"*)
        cat "$w/files/${route#contents/}" 2>/dev/null || missing ;;
    "GET compare/"*)
        printf '%s\n' "${route#compare/}" >> "$w/compared.log"
        out "$(read_or compare.json '{"commits": []}')" ;;
    "GET actions/variables/"*)
        v=$(jq -r --arg n "${route#actions/variables/}" '.[$n] // empty' "$w/variables.json" 2>/dev/null)
        [[ -n $v ]] || missing
        out "$(jq -n --arg v "$v" '{value: $v}')" ;;
    "GET actions/workflows/e2e.yml/runs")
        out "$(read_or e2e.json '{"workflow_runs": []}')" ;;
    "GET actions/workflows/release.yml/runs")
        out "$(jq --arg b "$(param branch)" '.workflow_runs |= map(select($b == "" or .head_branch == $b))' \
            <<<"$(read_or release-runs.json '{"workflow_runs": []}')")" ;;
    "GET actions/runs/"*/jobs)
        r=${route#actions/runs/}
        out "$(read_or "jobs/${r%/jobs}.json" '{"jobs": []}')" ;;
    *)
        echo "fake gh: no answer for $method $path" >&2
        exit 3 ;;
esac
EOF
    chmod +x "$1/gh"
}

new_world() {   # new_world DIR: the repository on Tuesday 2026-12-15: v1.1.2 out, three pull requests merged since
    local w=$1
    mkdir -p "$w/files" "$w/pulls" "$w/checks"
    : > "$w/calls.log"
    cat > "$w/milestones.json" <<'EOF'
[{"number": 1, "title": "Phase 0: Foundation", "state": "open", "due_on": null, "description": "The base."},
 {"number": 7, "title": "Release 2026-12-11", "state": "closed", "due_on": "2026-12-11T12:00:00Z", "description": "Last week."},
 {"number": 8, "title": "Release 2026-12-18", "state": "open", "due_on": "2026-12-18T12:00:00Z", "description": "This week."},
 {"number": 9, "title": "Release 2027-01-08", "state": "open", "due_on": "2027-01-08T12:00:00Z", "description": "After the holidays."}]
EOF
    cat > "$w/issues.json" <<'EOF'
[{"number": 274, "state": "open", "milestone": {"number": 8}, "labels": [{"name": "bug"}]},
 {"number": 286, "state": "open", "milestone": {"number": 8}, "labels": [{"name": "documentation"}], "pull_request": {}},
 {"number": 270, "state": "closed", "milestone": {"number": 8}, "labels": [{"name": "bug"}]},
 {"number": 120, "state": "open", "milestone": {"number": 1}, "labels": [{"name": "enhancement"}]}]
EOF
    cat > "$w/releases.json" <<'EOF'
[{"tag_name": "v1.1.2", "published_at": "2026-12-12T09:00:00Z", "draft": false},
 {"tag_name": "v1.1.1", "published_at": "2026-12-05T09:00:00Z", "draft": false}]
EOF
    printf '%s\n' '{"v1.1.2": {"type": "tag", "sha": "7a90112"}, "v1.1.1": {"type": "tag", "sha": "7a90111"}}' > "$w/tags.json"
    printf '%s\n' '{"7a90112": "b0b0112", "7a90111": "b0b0111"}' > "$w/tagobjs.json"
    printf '%s\n' '{"main": "c0ffee9"}' > "$w/refs.json"
    printf '#!/usr/bin/env bash\nPREP_VERSION="1.1.2"\n' > "$w/files/server-prep.sh"
    printf '# Changelog\n\n## [Unreleased]\n\n- Fix: one.\n- Fix: two.\n\n## [1.1.2] - 2026-12-12\n\n- Fix: older.\n' \
        > "$w/files/CHANGELOG.md"
    cat > "$w/compare.json" <<'EOF'
{"commits": [{"sha": "c0ffee1", "commit": {"message": "server-audit.sh: a fix (#301)"}},
             {"sha": "c0ffee2", "commit": {"message": "docs: a guide (#302)\n\nmore"}},
             {"sha": "c0ffee3", "commit": {"message": "deps: bump an action (#303)"}}]}
EOF
    set_pr "$w" c0ffee1 301 bug
    set_pr "$w" c0ffee2 302 documentation
    set_pr "$w" c0ffee3 303 enhancement skip-changelog
    set_lint "$w" c0ffee9 success
    printf '%s\n' '{"workflow_runs": [{"event": "push", "head_branch": "main", "status": "completed", "conclusion": "success"}]}' \
        > "$w/e2e.json"
}
set_pr() {   # set_pr WORLD COMMIT NUMBER LABEL...: the pull request merged as COMMIT
    local w=$1 c=$2 n=$3
    shift 3
    jq -n --argjson n "$n" '[{number: $n, merged_at: "2026-12-16T10:00:00Z", base: {ref: "main"},
        labels: ($ARGS.positional | map({name: .}))}]' --args "$@" > "$w/pulls/$c.json"
}
set_lint() {   # set_lint WORLD COMMIT CONCLUSION...: the lint check-runs of COMMIT (pending: not finished)
    local w=$1 c=$2
    shift 2
    jq -n '{check_runs: ($ARGS.positional | map(if . == "pending" then {name: "lint", status: "in_progress", conclusion: null}
        else {name: "lint", status: "completed", conclusion: .} end))}' --args "$@" > "$w/checks/$c.json"
}
set_runs() {   # set_runs WORLD ID:BRANCH:CONCLUSION:JOB=CONCLUSION,...: the runs of release.yml in the window
    local w=$1 r id branch concl jobs
    shift
    mkdir -p "$w/jobs"
    printf '{"workflow_runs": []}\n' > "$w/release-runs.json"
    for r in "$@"; do
        IFS=: read -r id branch concl jobs <<<"$r"
        edit "$w" release-runs.json --argjson id "$id" --arg b "$branch" --arg c "$concl" \
            '.workflow_runs += [{id: $id, head_branch: $b, status: "completed", conclusion: $c}]'
        jq -n --arg j "$jobs" '{jobs: ($j | split(",") | map(select(. != "") | split("=")
            | {name: .[0], status: "completed", conclusion: .[1]}))}' > "$w/jobs/$id.json"
    done
}
edit() {   # edit WORLD FILE JQ-ARGS...: changes a JSON file of the world
    jq "${@:3}" "$1/$2" > "$1/$2.tmp" && mv "$1/$2.tmp" "$1/$2"
}
# --- fake gh: end

mkdir -p "$tmp/bin"
write_fake_gh "$tmp/bin"
new_world "$tmp/base"
world() {   # world NAME: a fresh copy of the base world, printed
    rm -rf "${tmp:?}/$1"
    cp -R "$tmp/base" "$tmp/$1"
    printf '%s' "$tmp/$1"
}

plan() {   # plan WORLD ARGS...: runs release-plan.sh with the fake gh; output in $out, exit status in $rc
    local w=$1
    shift
    out=$(PATH="$tmp/bin:$PATH" FAKE_GH="$w" bash "$PLAN" "$@" 2>"$tmp/stderr")
    rc=$?
}
val() { sed -n "s/^$1=//p" <<<"$out"; }
expect() {   # expect LABEL KEY=VALUE|KEY~TEXT...: the last plan exited 0 and printed each KEY=VALUE, or a KEY holding TEXT
    local label=$1 kv k v bad=''
    shift
    if ((rc != 0)); then bad="exit status $rc"; fi
    for kv in "$@"; do
        if [[ $kv =~ ^([a-z_]+)~(.*)$ ]]; then
            k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
            [[ $(val "$k") == *"$v"* ]] || bad+="${bad:+; }$k is '$(val "$k")', want it to hold '$v'"
        else
            k=${kv%%=*} v=${kv#*=}
            [[ $(val "$k") == "$v" ]] || bad+="${bad:+; }$k is '$(val "$k")', want '$v'"
        fi
    done
    if [[ -n $bad ]]; then
        printf 'not ok: %s: %s\n%s\n%s\n' "$label" "$bad" "$out" "$(cat "$tmp/stderr")"
        fail=1
    else
        printf 'ok: %s\n' "$label"
    fi
}
check() {   # check LABEL COMMAND...: COMMAND succeeds
    local label=$1
    shift
    if "$@" >/dev/null; then printf 'ok: %s\n' "$label"; else printf 'not ok: %s\n' "$label"; fail=1; fi
}
FRI=(--event schedule --now '2026-12-18 14:41')   # the first scheduled run of the window, without delay
MANUAL=(--event workflow_dispatch --actor maint-a)

# --- the window, in Paris time
w=$(world idle)
plan "$w" --event schedule --now '2026-12-16 10:00'
expect 'a scheduled run on Wednesday is idle' decision=idle mode=train friday=2026-12-18 close_until= ensure=0 version=
check 'an idle run reads neither the merged pull requests nor server-prep.sh' \
    bash -c "! grep -qE 'compare|contents' '$w/calls.log'"
plan "$w" --event schedule --now '2026-12-17 23:41'
expect 'Thursday evening is idle' decision=idle friday=2026-12-18
plan "$w" --event schedule --now '2026-12-18 13:59'
expect 'Friday 13:59 Paris time is idle' decision=idle
plan "$w" --event schedule --now '2026-12-18 12:41 UTC'
expect 'winter: Friday 12:41 UTC (13:41 Paris time) is idle' decision=idle
plan "$w" --event schedule --now '2026-12-18 13:41 UTC'
expect 'winter: Friday 13:41 UTC (14:41 Paris time) releases' decision=release
plan "$w" --event schedule --now '2026-12-19 13:59'
expect 'Saturday 13:59 Paris time is still in the window' decision=release friday=2026-12-18
w=$(world summer)
edit "$w" milestones.json 'map(.state = "closed") + [{"number": 30, "title": "Release 2027-06-04", "state": "open"}]'
plan "$w" --event schedule --now '2027-06-04 11:41 UTC'
expect 'summer: Friday 11:41 UTC (13:41 Paris time) is idle' decision=idle friday=2027-06-04
plan "$w" --event schedule --now '2027-06-04 12:41 UTC'
expect 'summer: Friday 12:41 UTC (14:41 Paris time) releases' decision=release friday=2027-06-04 close_until=2027-06-04 \
    milestone_url=https://github.com/example/server-prep/milestone/30

# --- the bump, from the labels of the merged pull requests
w=$(world patch)
plan "$w" "${FRI[@]}"
expect 'a bug and a doc fix: patch release (the skip-changelog enhancement does not count)' decision=release \
    version=1.1.3 bump=patch sha=c0ffee9 mode=train resume=0 close_until=2026-12-18 ensure=1 \
    milestone_url=https://github.com/example/server-prep/milestone/8 'reason~2 user-visible change(s) since v1.1.2'
check 'it compares v1.1.2 with main' grep -qxF 'v1.1.2...c0ffee9' "$w/compared.log"
w=$(world minor)
set_pr "$w" c0ffee2 302 documentation enhancement
plan "$w" "${FRI[@]}"
expect 'an enhancement: minor release' decision=release version=1.2.0 bump=minor
w=$(world breaking)
set_pr "$w" c0ffee2 302 enhancement breaking
plan "$w" "${FRI[@]}"
expect 'breaking: the train skips the week, a major release is never automatic' decision=skip bump=major \
    'reason~#302 is labelled breaking' 'reason~-f bump=major' close_until=2026-12-18
plan "$w" "${MANUAL[@]}" --now '2026-12-16 10:00'
expect 'breaking, manual bump=auto: no release, run it again with bump=major' decision=wait 'reason~-f bump=major' close_until=
plan "$w" "${MANUAL[@]}" --bump major --now '2026-12-16 10:00'
expect 'breaking, manual bump=major: major release on a Wednesday' decision=release version=2.0.0 bump=major mode=manual close_until=
w=$(world breaking-skip)
set_pr "$w" c0ffee3 303 breaking skip-changelog
plan "$w" "${FRI[@]}"
expect 'breaking on a skip-changelog pull request does not count' decision=release version=1.1.3

# --- hold, release-blocker, force
w=$(world hold)
RELEASE_HOLD=$'waiting for #290\nsecond line' plan "$w" "${FRI[@]}"
expect 'held: the train waits, one line' decision=wait 'reason=held by a maintainer: waiting for #290 second line' close_until= version=
RELEASE_HOLD='waiting for #290' plan "$w" --event schedule --now '2026-12-19 11:41'
expect 'held on Saturday 11:41: still waiting' decision=wait
RELEASE_HOLD='waiting for #290' plan "$w" --event schedule --now '2026-12-19 12:41'
expect 'held at the last call (Saturday 12:41): no release this week' decision=skip \
    'reason~held by a maintainer: waiting for #290 (still waiting at the last call' close_until=2026-12-18
RELEASE_HOLD='waiting for #290' plan "$w" --event preview --now '2026-12-19 12:41'
expect 'held at the last call, the preview says the same' decision=skip mode=preview close_until=
RELEASE_HOLD='waiting for #290' plan "$w" "${MANUAL[@]}" --now '2026-12-19 12:41'
expect 'held at the last call, a maintainer without force: wait (no last call for a manual run)' decision=wait mode=manual
RELEASE_HOLD='waiting for #290' plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'held, a maintainer forces: release' decision=release version=1.1.3 mode=manual 'reason~forced by a maintainer'
RELEASE_HOLD='waiting for #290' plan "$w" "${MANUAL[@]}" --now '2026-12-16 10:00'
expect 'held, a maintainer without force: no release' decision=wait 'reason~held by a maintainer'
w=$(world blocker)
edit "$w" issues.json '. + [{"number": 290, "state": "open", "labels": [{"name": "release-blocker"}]},
    {"number": 291, "state": "open", "labels": [{"name": "release-blocker"}], "pull_request": {}}]'
plan "$w" "${FRI[@]}"
expect 'an open release-blocker: the train waits' decision=wait 'reason=blocked by #290 #291 (label release-blocker)'
plan "$w" --event schedule --now '2026-12-19 12:41'
expect 'a release-blocker at the last call: no release this week' decision=skip close_until=2026-12-18
plan "$w" "${MANUAL[@]}" --force true --now '2026-12-18 09:00'
expect 'a release-blocker, a maintainer forces: release' decision=release

# --- lint and e2e on main
w=$(world lint)
set_lint "$w" c0ffee9 failure
plan "$w" "${FRI[@]}"
expect 'lint fails: the train waits' decision=wait 'reason~lint fails on c0ffee9'
plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'lint fails: force never skips it' decision=wait 'reason~force never skips lint'
plan "$w" --event schedule --now '2026-12-19 12:41'
expect 'lint fails at the last call: no release this week' decision=skip 'reason~lint fails'
set_lint "$w" c0ffee9 success failure
plan "$w" "${FRI[@]}"
expect 'a failed lint wins over a passed one' decision=wait 'reason~lint fails'
set_lint "$w" c0ffee9 pending
plan "$w" "${FRI[@]}"
expect 'lint still running: wait' decision=wait 'reason~lint has not passed on c0ffee9 yet (pending)'
rm "$w/checks/c0ffee9.json"
plan "$w" "${FRI[@]}"
expect 'no lint on the commit: wait' decision=wait 'reason~(missing)'
w=$(world e2e)
edit "$w" e2e.json '.workflow_runs = [{"event": "push", "head_branch": "main", "status": "completed", "conclusion": "failure"}] + .workflow_runs'
plan "$w" "${FRI[@]}"
expect 'the last e2e run of main failed: the train waits' decision=wait 'reason~ended in failure'
plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'a red e2e run, a maintainer forces: release' decision=release
edit "$w" e2e.json '.workflow_runs = [{"event": "push", "head_branch": "main", "status": "in_progress", "conclusion": null}] + .workflow_runs'
plan "$w" "${FRI[@]}"
expect 'e2e running on main: the train waits' decision=wait 'reason=the e2e tests are running on main'
plan "$w" "${MANUAL[@]}" --now '2026-12-16 10:00'
expect 'e2e running on main: a maintainer without force waits too' decision=wait 'reason=the e2e tests are running on main'
plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'e2e running on main (the hotfix merge started it): a maintainer forces, release at once' decision=release \
    'reason~forced by a maintainer'
w=$(world e2e-other)
edit "$w" e2e.json '.workflow_runs = [{"event": "pull_request", "head_branch": "main", "status": "completed", "conclusion": "failure"},
    {"event": "schedule", "head_branch": "main", "status": "completed", "conclusion": "cancelled"}] + .workflow_runs'
plan "$w" "${FRI[@]}"
expect 'a fork pull request from a branch named main, and a cancelled run, do not count' decision=release

# --- nothing user-visible
w=$(world nothing)
printf '%s\n' '{"commits": [{"sha": "c0ffee3", "commit": {"message": "deps: bump an action (#303)"}}]}' > "$w/compare.json"
printf '# Changelog\n\n## [Unreleased]\n\n## [1.1.2] - 2026-12-12\n\n- Fix: older.\n' > "$w/files/CHANGELOG.md"
plan "$w" "${FRI[@]}"
expect 'only a skip-changelog pull request and no CHANGELOG line: no release this week' decision=skip \
    'reason=nothing user-visible was merged since v1.1.2' close_until=2026-12-18 ensure=1
plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'nothing user-visible, a maintainer forces: a maintenance release' decision=release version=1.1.3 bump=patch
printf '# Changelog\n\n## [Unreleased]\n\n- Fix: a line of its own.\n\n## [1.1.2] - 2026-12-12\n' > "$w/files/CHANGELOG.md"
plan "$w" "${FRI[@]}"
expect 'no visible pull request but a CHANGELOG line: release' decision=release version=1.1.3

# --- the week: released, closed, left open (the late cleanup), failed runs, a tag that exists
w=$(world prerelease)
edit "$w" releases.json '[{"tag_name": "v1.1.3-rc1", "published_at": "2026-12-18T13:45:00Z", "draft": false}] + .'
plan "$w" --event schedule --now '2026-12-18 15:41'
expect 'a release v1.1.3-rc1 in the window is no weekly release: the train releases v1.1.3' decision=release version=1.1.3
plan "$w" --event schedule --now '2026-12-24 20:41'
expect 'nor in the late cleanup: the week closes as skipped' decision=skip 'reason~ended without a release' version=
w=$(world released)
edit "$w" releases.json '[{"tag_name": "v1.1.3", "published_at": "2026-12-18T13:45:00Z", "draft": false}] + .'
plan "$w" --event schedule --now '2026-12-18 15:41'
expect 'released at 14:45 Paris time: the next run only closes the week' decision=done version=1.1.3 \
    'reason=released v1.1.3 this week' close_until=2026-12-18 ensure=1
edit "$w" milestones.json 'map(if .number == 8 then .state = "closed" else . end)'
plan "$w" --event schedule --now '2026-12-18 16:41'
expect 'the week closed: idle' decision=idle 'reason~already closed' close_until= ensure=1
w=$(world stale)
plan "$w" --event schedule --now '2026-12-24 20:41'
expect 'Thursday 2026-12-24, the week of 2026-12-18 still open: close it late' decision=skip \
    'reason~the window of Friday 2026-12-18 ended without a release' close_until=2026-12-18 friday=2026-12-25
plan "$w" --event schedule --now '2026-12-19 14:41'
expect 'Saturday after the window, the week still open: close it' decision=skip close_until=2026-12-18
edit "$w" releases.json '[{"tag_name": "v1.1.3", "published_at": "2026-12-18T14:10:00Z", "draft": false}] + .'
plan "$w" --event schedule --now '2026-12-24 20:41'
expect 'the week left open was released: close it as released' decision=done version=1.1.3 \
    'reason=released v1.1.3 in the window of Friday 2026-12-18' close_until=2026-12-18
edit "$w" releases.json '[range(40) | {tag_name: "v1.2.\(.)", published_at: null, draft: true}] + .'
plan "$w" --event schedule --now '2026-12-24 20:41'
expect '40 newer drafts: the release of the week left open is still found (one page of 100)' decision=done version=1.1.3
w=$(world failed)
set_runs "$w" 11:main:failure:plan=success,release=failure,milestones=skipped 12:main:success:plan=success,release=success \
    13:main:failure:plan=success,release=failure
plan "$w" "${FRI[@]}"
expect 'two failed release runs in the window: no more tries this week' decision=skip 'reason~2 release runs failed' close_until=2026-12-18
set_runs "$w" 11:main:failure:plan=success,release=failure,milestones=skipped 13:main:failure:plan=failure \
    14:main:failure:plan=success,release=success,milestones=failure 15:feature:failure:plan=success,release=failure
plan "$w" "${FRI[@]}"
expect 'a failed plan job (a GitHub error), a failed milestones job and a run of another branch are no failed release' \
    decision=release version=1.1.3
check 'it reads only the runs of main' grep -q '^GET repos/example/server-prep/actions/workflows/release.yml/runs?branch=main&' "$w/calls.log"
w=$(world tagged)
edit "$w" tags.json '. + {"v1.1.3": {"type": "commit", "sha": "e1e1e1e"}}'
plan "$w" "${FRI[@]}"
expect 'the new tag exists already: wait for a maintainer' decision=wait 'reason~tag v1.1.3 already exists' version=

# --- holidays: no release, no milestone
w=$(world holiday)
edit "$w" milestones.json 'map(if .number == 8 then .state = "closed" else . end)'
plan "$w" --event schedule --now '2026-12-25 14:41'
expect 'holiday Friday 2026-12-25: no release, nothing to close' decision=skip \
    'reason=holiday: no release on Friday 2026-12-25 (RELEASE_SKIP_FRIDAYS)' close_until= ensure=1
plan "$w" --event preview --now '2026-12-25 14:41' --json
check 'holiday: the next two milestones skip 2027-01-01' \
    jq -e '.holiday == true and .nextMilestones == ["2027-01-08", "2027-01-15"]' <<<"$out"
(unset RELEASE_SKIP_FRIDAYS; plan "$w" --event schedule --now '2026-12-25 14:41'; [[ $(val decision) == skip && $(val reason) == holiday* ]])
check 'RELEASE_SKIP_FRIDAYS unset: the default list of release.yml has 2026-12-25' test $? -eq 0
(unset RELEASE_SKIP_FRIDAYS; plan "$w" --event preview --now '2026-12-24 18:23' --json
 jq -e '.decision == "skip" and .skipFridaysSource == "workflow" and .nextMilestones == ["2027-01-08", "2027-01-15"]' <<<"$out" >/dev/null)
check 'the JSON says the holidays came from release.yml' test $? -eq 0
mkdir -p "$tmp/lone"
cp "$PLAN" "$tmp/lone/release-plan.sh"
(unset RELEASE_SKIP_FRIDAYS; PLAN="$tmp/lone/release-plan.sh"; plan "$w" --event preview --now '2026-12-24 18:23' --json
 [[ $rc == 1 && -z $out ]] && grep -q 'no default RELEASE_SKIP_FRIDAYS list in .*run it from a checkout' "$tmp/stderr")
check 'a copy of the script outside a checkout, no holiday list: it stops instead of planning a release on 2026-12-25' \
    test $? -eq 0
(PLAN="$tmp/lone/release-plan.sh"; plan "$w" --event preview --now '2026-12-24 18:23' --json
 jq -e '.decision == "skip" and .skipFridaysSource == "environment"' <<<"$out" >/dev/null)
check 'the same copy with RELEASE_SKIP_FRIDAYS set: it plans' test $? -eq 0
RELEASE_SKIP_FRIDAYS=none plan "$w" --event schedule --now '2026-12-25 14:41'
expect 'RELEASE_SKIP_FRIDAYS=none: no holiday' decision=release
RELEASE_SKIP_FRIDAYS='2026-12-24 2026-12-25 not-a-date' plan "$w" --event schedule --now '2026-12-25 14:41'
expect 'a list with a Thursday and a word: they are left out' decision=skip 'reason~holiday'
check 'and named on stderr' grep -q '2026-12-24 is not a Friday' "$tmp/stderr"
plan "$w" "${MANUAL[@]}" --now '2026-12-25 14:41'
expect 'a maintainer can release on a holiday' decision=release mode=manual
edit "$w" milestones.json '. + [{"number": 12, "title": "Release 2026-12-25", "state": "open"}]'
plan "$w" --event schedule --now '2026-12-25 14:41'
expect 'a milestone made by hand for a holiday closes with it' decision=skip close_until=2026-12-25

# --- a release that stopped halfway, and a main that moved
w=$(world resume)
printf 'PREP_VERSION="1.2.0"\n' > "$w/files/server-prep.sh"
printf '%s\n' '[{"sha": "c0ffee9", "commit": {"message": "docs: merged after the release commit (#305)"}},
    {"sha": "d00d001", "commit": {"message": "release: v1.2.0"}}]' > "$w/history.json"
set_lint "$w" d00d001 success   # the release job posts it before main takes the commit
plan "$w" "${FRI[@]}"
expect 'release: v1.2.0 on main, no tag: finish it on that commit (main moved since)' decision=release resume=1 \
    sha=d00d001 version=1.2.0 bump=resume 'reason~not tagged or published' close_until=2026-12-18
plan "$w" --event schedule --now '2026-12-16 10:00'
expect 'the train finishes it only in the window' decision=idle
plan "$w" "${MANUAL[@]}" --now '2026-12-16 10:00'
expect 'a maintainer can finish it at once' decision=release resume=1 sha=d00d001
# The maintainer found the release bad after its commit reached main: a hold or a blocker stops the
# end of it as it stops a release; lint on main (c0ffee9) does not count, lint on the release commit does.
set_lint "$w" c0ffee9 failure
RELEASE_HOLD='v1.2.0 breaks Debian 12' plan "$w" "${FRI[@]}"
expect 'release: v1.2.0 on main, held: the train waits, it does not publish' decision=wait resume=0 version= \
    'reason=held by a maintainer: v1.2.0 breaks Debian 12 (v1.2.0 is on main but not tagged or published)' close_until=
RELEASE_HOLD='v1.2.0 breaks Debian 12' plan "$w" --event schedule --now '2026-12-19 12:41'
expect 'release: v1.2.0 on main, still held at the last call: no release this week' decision=skip resume=0 \
    'reason~held by a maintainer: v1.2.0 breaks Debian 12' close_until=2026-12-18
RELEASE_HOLD='v1.2.0 breaks Debian 12' plan "$w" "${MANUAL[@]}" --now '2026-12-16 10:00'
expect 'release: v1.2.0 on main, held: a maintainer without force waits' decision=wait 'reason~held by a maintainer'
RELEASE_HOLD='v1.2.0 breaks Debian 12' plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'release: v1.2.0 on main, held: a maintainer forces, it is finished' decision=release resume=1 sha=d00d001 \
    'reason~forced by a maintainer'
edit "$w" issues.json '. + [{"number": 290, "state": "open", "labels": [{"name": "release-blocker"}]}]'
plan "$w" "${FRI[@]}"
expect 'release: v1.2.0 on main, an open release-blocker: the train waits' decision=wait resume=0 \
    'reason=blocked by #290 (label release-blocker; v1.2.0 is on main but not tagged or published)'
edit "$w" issues.json 'map(select(.number != 290))'
set_lint "$w" d00d001 success failure
plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'release: v1.2.0 on main, lint fails on that commit: wait, even forced' decision=wait resume=0 'reason~lint fails on d00d001'
set_lint "$w" d00d001 success
set_runs "$w" 21:main:failure:plan=success,release=failure 22:main:failure:plan=success,release=failure
plan "$w" "${FRI[@]}"
expect 'release: v1.2.0 on main, two failed runs in the window: no more tries this week' decision=skip resume=0 \
    'reason~2 release runs failed' close_until=2026-12-18
rm "$w/release-runs.json"
plan "$w" "${FRI[@]}"
expect 'release: v1.2.0 on main, lint red on main only: finish it' decision=release resume=1 sha=d00d001
set_lint "$w" c0ffee9 success
edit "$w" tags.json '. + {"v1.2.0": {"type": "tag", "sha": "7a90120"}}'
edit "$w" tagobjs.json '. + {"7a90120": "d00d001"}'
plan "$w" "${FRI[@]}"
expect 'tagged, not published: publish the tagged commit' decision=release resume=1 sha=d00d001 'reason~tagged but not published'
edit "$w" tagobjs.json '.["7a90120"] = "bad0bad"'   # the tag moved to a commit that is not on main
plan "$w" "${FRI[@]}"
expect 'tagged on a commit that is not the release commit on main: wait for a maintainer, never publish it' \
    decision=wait resume=0 version= sha=c0ffee9 'reason~v1.2.0 points to bad0bad, which is not the "release: v1.2.0" commit on main'
plan "$w" "${MANUAL[@]}" --force true --now '2026-12-16 10:00'
expect 'the same tag, a maintainer forces: still wait (force never publishes a commit that is not on main)' \
    decision=wait resume=0 'reason~a maintainer must look'
edit "$w" tags.json '.["v1.2.0"] = {"type": "commit", "sha": "bad0bad"}'
plan "$w" "${FRI[@]}"
expect 'a lightweight tag on that commit: wait too' decision=wait resume=0 'reason~v1.2.0 points to bad0bad'
edit "$w" tags.json '.["v1.2.0"] = {"type": "tag", "sha": "7a90120"}'
edit "$w" tagobjs.json '.["7a90120"] = "d00d001"'
edit "$w" releases.json '[{"tag_name": "v1.2.0", "published_at": null, "draft": true}] + .'
plan "$w" "${FRI[@]}"
expect 'tagged, a draft release (a run stopped during the upload): publish it' decision=release resume=1 sha=d00d001 \
    'reason~tagged but not published'
edit "$w" releases.json 'map(select(.tag_name != "v1.2.0"))'
printf '[]\n' > "$w/history.json"
edit "$w" tags.json 'del(.["v1.2.0"])'
plan "$w" "${FRI[@]}"
expect 'a version with no tag and no release commit: wait for a maintainer' decision=wait 'reason~a maintainer must look'
w=$(world moved)
printf '%s\n' '{"main": "c0ffeea"}' > "$w/refs.json"
edit "$w" compare.json '.commits += [{"sha": "c0ffee4", "commit": {"message": "server-prep.sh: a feature (#304)"}}]'
set_pr "$w" c0ffee4 304 enhancement
set_lint "$w" c0ffeea success
plan "$w" --event schedule --now '2026-12-18 15:41'
expect 'main moved during the last run: the next run plans with the new main' decision=release sha=c0ffeea version=1.2.0
check 'and compares v1.1.2 with it' grep -qxF 'v1.1.2...c0ffeea' "$w/compared.log"

# --- who runs it: a maintainer's dispatch is manual, anyone else's is the train
w=$(world actors)
plan "$w" --event workflow_dispatch --actor 'exceev-claude[bot]' --bump major --force true --now '2026-12-16 10:00'
expect "the routines' app dispatching with inputs on a Wednesday: the train, idle" decision=idle mode=train
RELEASE_HOLD=x plan "$w" --event workflow_dispatch --actor 'exceev-claude[bot]' --bump major --force true --now '2026-12-18 14:41'
expect "the routines' app in the window: its force and bump are ignored" decision=wait mode=train 'reason~held'
plan "$w" --event workflow_dispatch --actor 'exceev-claude[bot]' --bump major --now '2026-12-18 14:41'
expect "the routines' app in the window: bump from the labels" decision=release bump=patch version=1.1.3
plan "$w" --event workflow_dispatch --actor '' --now '2026-12-16 10:00'
expect 'no actor: the train' mode=train decision=idle
RELEASE_MAINTAINERS='' plan "$w" "${MANUAL[@]}" --now '2026-12-16 10:00'
expect 'RELEASE_MAINTAINERS empty: nobody is a maintainer' mode=train decision=idle
plan "$w" "${MANUAL[@]}" --bump minor --now '2026-12-16 10:00'
expect 'a maintainer picks minor on a Wednesday' decision=release mode=manual version=1.2.0 bump=minor close_until=
plan "$w" "${MANUAL[@]}" --first-actor maint-b --bump minor --now '2026-12-16 10:00'
expect "a maintainer's re-run of another maintainer's dispatch: manual" decision=release mode=manual version=1.2.0
plan "$w" --event workflow_dispatch --actor maint-a --first-actor 'exceev-claude[bot]' --bump major --force true \
    --now '2026-12-16 10:00'
expect "a maintainer's re-run of the app's dispatch (its inputs kept): the train, idle" decision=idle mode=train bump=
RELEASE_HOLD=x plan "$w" --event workflow_dispatch --actor maint-a --first-actor 'exceev-claude[bot]' --bump major \
    --force true --now '2026-12-18 14:41'
expect "a maintainer's re-run of the app's dispatch in the window: force and bump ignored" decision=wait mode=train \
    'reason~held'
plan "$w" --event workflow_dispatch --actor 'exceev-claude[bot]' --first-actor maint-a --bump major --force true \
    --now '2026-12-16 10:00'
expect "the app's re-run of a maintainer's dispatch: the train, idle" decision=idle mode=train
plan "$w" --event workflow_dispatch --actor maint-a --first-actor '' --now '2026-12-16 10:00'
expect 'an empty --first-actor is nobody: the train' decision=idle mode=train

# --- the preview of the captain and the Status Board
w=$(world preview)
plan "$w" --event preview --json --now '2026-12-17 18:23'
check 'preview on Thursday: valid JSON, the release Friday would make, every gate' jq -e '
    .decision == "release" and .mode == "preview" and .version == "1.1.3" and .closeUntil == ""
    and .friday == "2026-12-18" and .windowStart == "2026-12-18T13:00:00Z" and .lastCall == "2026-12-19T11:00:00Z"
    and .gates.lint == "success" and .gates.e2e == "success" and .gates.blockers == [] and .gates.hold == ""
    and .visiblePrs == 2 and .unreleasedLines == 2 and .changelogGap == false and .lastTag == "v1.1.2"
    and ([.prs[] | select(.visible) | .number] == [301, 302]) and .skipFridays == ["2026-12-25", "2027-01-01"]' \
    <<<"$out"
plan "$w" --event preview --json --now '2026-12-19 15:00'
check 'preview after the window, the week still open: what the late cleanup does' \
    jq -e '.decision == "skip" and (.reason | test("ended without a release"))' <<<"$out"
printf '%s\n' '{"RELEASE_HOLD": "until #290", "RELEASE_SKIP_FRIDAYS": "2026-12-18"}' > "$w/variables.json"
(unset RELEASE_SKIP_FRIDAYS; plan "$w" --event preview --now '2026-12-17 18:23'
 [[ $(val decision) == skip && $(val reason) == "holiday: no release on Friday 2026-12-18"* ]])
check 'preview: the repository variable RELEASE_SKIP_FRIDAYS replaces the default list' test $? -eq 0
(unset RELEASE_SKIP_FRIDAYS; PLAN="$tmp/lone/release-plan.sh"; plan "$w" --event preview --now '2026-12-17 18:23' --json
 jq -e '.decision == "skip" and .skipFridaysSource == "variable"' <<<"$out" >/dev/null)
check 'preview: with the repository variable, a copy outside a checkout plans too' test $? -eq 0
RELEASE_SKIP_FRIDAYS=none plan "$w" --event preview --now '2026-12-17 18:23'
expect 'preview: the repository variable RELEASE_HOLD holds it' decision=wait 'reason=held by a maintainer: until #290'
RELEASE_HOLD='' plan "$w" --event preview --now '2026-12-17 18:23'
expect 'preview: RELEASE_HOLD in the environment (empty) wins over the variable' decision=release
plan "$w" --event schedule --now '2026-12-18 14:41'
expect 'a train run never reads the variables itself (the workflow passes them on)' decision=release
printf 'GET .*actions/variables/\n' > "$w/fail"
plan "$w" --event preview --now '2026-12-17 18:23'
expect 'preview: variables that cannot be read: a warning, the preview goes on' decision=release
check 'and the warning names the variable' grep -q 'cannot read the repository variable RELEASE_HOLD' "$tmp/stderr"
rm "$w/fail" "$w/variables.json"
GITHUB_STEP_SUMMARY="$tmp/summary" plan "$w" "${FRI[@]}"
check 'the step summary names the decision and the pull requests' \
    grep -qF '[#302](https://github.com/example/server-prep/pull/302): documentation' "$tmp/summary"

# --- arguments and errors
w=$(world args)
for a in '--event push' '--bump huge' '--force yes' '--ref a;b' '--now' '--now not-a-date' '--what'; do
    read -ra args <<<"$a"
    plan "$w" "${args[@]}"
    check "release-plan.sh $a: exit 2" test "$rc" -eq 2
done
plan "$w" --help
check '--help: exit 0, with the usage' bash -c '[[ $0 == 0 && $1 == *"Usage:"* ]]' "$rc" "$out"
REPO='' plan "$w" "${FRI[@]}"
check 'no REPO: exit 2' test "$rc" -eq 2
printf 'GET .*git/ref/tags/v1.1.2$\n' > "$w/fail"
plan "$w" "${FRI[@]}"
check 'GitHub fails (not a 404): exit 1, no decision' bash -c '[[ $0 == 1 && -z $1 ]] && grep -q "cannot read" "$2"' \
    "$rc" "$out" "$tmp/stderr"

# --- steps of .github/workflows/release.yml, run as GitHub runs them
step_run() {   # step_run NAME: the run: block of that step of release.yml, without its indentation
    awk -v n="      - name: $1" '
        $0 == n { s = 1; next }
        s && /^      - / { exit }
        s && /^        run: \|$/ { r = 1; next }
        r && /^          / { print substr($0, 11); next }
        r { exit }' "$WORKFLOW"
}
for s in Plan 'Who runs it' 'The planned commit is on main' 'Put the version bump on main' 'Tag and publish the release'; do
    check "release.yml has the step \"$s\"" test -n "$(step_run "$s")"
done
check 'every checkout of release.yml keeps no token (persist-credentials: false)' bash -c \
    'n=$(grep -c "uses: actions/checkout@" "$0"); [[ $n -gt 0 && $(grep -c "^ *persist-credentials: false$" "$0") == "$n" ]]' "$WORKFLOW"
step_block() {   # step_block NAME: every line of that step of release.yml
    awk -v n="      - name: $1" '$0 == n { s = 1; print; next } s && /^      - / { exit } s { print }' "$WORKFLOW"
}
for s in 'Update server-prep.sh, CHANGELOG.md and the site data' Lint; do
    check "the step \"$s\" runs the checkout's scripts with an empty GH_TOKEN" \
        grep -qE '^          GH_TOKEN: ""( |$)' <<< "$(step_block "$s")"
done
run_step() {   # run_step NAME DIR [VAR=VALUE...]: runs the step in DIR; output in $out, exit status in $rc
    local name=$1 dir=$2
    shift 2
    out=$(cd "$dir" && env PATH="$tmp/bin2:$tmp/bin:$PATH" "$@" bash -eo pipefail -c "$(step_run "$name")" 2>&1)
    rc=$?
}
mkdir -p "$tmp/bin2"
cat > "$tmp/bin2/git" <<'EOF'
#!/usr/bin/env bash
# fake git: the checkout of the release job
case "$*" in
    'rev-parse HEAD') echo "${FAKE_HEAD:?}" ;;
    'rev-parse HEAD^{tree}') echo 7ee0001 ;;
    'fetch -q origin main'|'reset -q --hard '*) ;;
    'merge-base --is-ancestor '*' FETCH_HEAD') [[ ${FAKE_ON_MAIN:-1} == 1 ]] ;;   # FAKE_ON_MAIN=0: not on main
    *) echo "fake git: $*" >&2; exit 2 ;;
esac
EOF
chmod +x "$tmp/bin2/git"

w=$(world step-plan)
: > "$tmp/output"
run_step Plan "$ROOT" FAKE_GH="$w" GITHUB_OUTPUT="$tmp/output" EVENT=workflow_dispatch ACTOR=maint-b FIRST_ACTOR=maint-b \
    BUMP=auto FORCE=false RELEASE_HOLD='until the fix of #290'
check 'the Plan step: a manual run that does not release warns, its outputs reach GITHUB_OUTPUT' bash -c \
    '[[ $0 == 0 && $1 == *"::warning::No release: held by a maintainer: until the fix of #290"* ]] && grep -qx "decision=wait" "$2" && grep -qx "mode=manual" "$2"' \
    "$rc" "$out" "$tmp/output"
: > "$tmp/output"
run_step Plan "$ROOT" FAKE_GH="$w" GITHUB_OUTPUT="$tmp/output" EVENT=workflow_dispatch ACTOR=maint-b \
    FIRST_ACTOR='exceev-claude[bot]' BUMP=major FORCE=true RELEASE_HOLD='until the fix of #290'
check "the Plan step: a maintainer's re-run of the app's dispatch passes github.actor on, and is the train" bash -c \
    '[[ $0 == 0 ]] && grep -qx "mode=train" "$1" && ! grep -qx "bump=major" "$1" && ! grep -q "forced" "$1"' "$rc" "$tmp/output"
run_step 'Who runs it' "$tmp" ATTEMPT=1 ACTOR='exceev-claude[bot]'
check 'first attempt: anyone' test "$rc" -eq 0
run_step 'Who runs it' "$tmp" ATTEMPT=2 ACTOR='exceev-claude[bot]'
check "a re-run of the release job by the routines' app: refused" bash -c '[[ $0 == 1 && $1 == *"::error::"* ]]' "$rc" "$out"
run_step 'Who runs it' "$tmp" ATTEMPT=3 ACTOR=maint-b
check 'a re-run by a maintainer: allowed' test "$rc" -eq 0
run_step 'The planned commit is on main' "$tmp" PLAN_SHA=c0ffee9 FAKE_ON_MAIN=1
check 'the planned commit is in the history of main: the job goes on' test "$rc" -eq 0
run_step 'The planned commit is on main' "$tmp" PLAN_SHA=bad0bad FAKE_ON_MAIN=0
check 'the planned commit is not on main: the job stops before any script of the checkout runs' bash -c \
    '[[ $0 == 1 && $1 == *"::error::the planned commit bad0bad is not on main"* ]]' "$rc" "$out"

co="$tmp/checkout"
mkdir -p "$co/site" "$co/wiki"
for f in server-prep.sh CHANGELOG.md site/data.json site/data.js README.md wiki/Concepts.md wiki/Architecture.md; do
    printf 'content of %s\n' "$f" > "$co/$f"
done
move() {   # move WORLD HEAD: runs "Put the version bump on main" for the plan c0ffee9, the checkout at HEAD
    : > "$tmp/env"
    run_step 'Put the version bump on main' "$co" FAKE_GH="$1" FAKE_HEAD="$2" PLAN_SHA=c0ffee9 VERSION=1.1.3 \
        REPO=example/server-prep GITHUB_ENV="$tmp/env" RELEASE_TOKEN=app-token GH_TOKEN=job-token
}
w=$(world step-move)
move "$w" c0ffee9
check 'main takes the release commit: RELEASE_COMMIT, lint posted on it, main moved to it' bash -c \
    '[[ $0 == 0 ]] && grep -qx "RELEASE_COMMIT=c0ffeeb" "$1" && grep -q "^POST repos/example/server-prep/check-runs name=lint head_sha=c0ffeeb" "$2/calls.log" && [[ $(jq -r .main "$2/refs.json") == c0ffeeb ]]' \
    "$rc" "$tmp/env" "$w"
w=$(world step-moved)
touch "$w/main-refuses"
printf '%s\n' '{"main": "c0ffeea"}' > "$w/refs.json"
move "$w" c0ffee9
check 'a merge moved main during the run: no release now, no failure, MOVED=1' bash -c \
    '[[ $0 == 0 && $1 == *"::warning::main moved during the run (now c0ffeea)"* ]] && grep -qx "MOVED=1" "$2" && ! grep -q RELEASE_COMMIT "$2"' \
    "$rc" "$out" "$tmp/env"
w=$(world step-502)
touch "$w/main-answers-502"
move "$w" c0ffee9
check 'GitHub moved main to the release commit, then answered 502: go on with it, not "main moved"' bash -c \
    '[[ $0 == 0 && $1 != *"main moved"* ]] && grep -qx "RELEASE_COMMIT=c0ffeeb" "$2" && ! grep -q MOVED "$2"' "$rc" "$out" "$tmp/env"
w=$(world step-refused)
touch "$w/main-refuses"
move "$w" c0ffee9
check 'main refuses the commit and did not move: the run fails (the app or its key)' bash -c \
    '[[ $0 == 1 && $1 == *"::error::main did not take the release commit"* ]] && ! grep -q MOVED "$2"' "$rc" "$out" "$tmp/env"
w=$(world step-checkout)
move "$w" 0dd0dd0
check 'a checkout that is not the planned commit: the run fails before any commit' bash -c \
    '[[ $0 == 1 && $1 == *"the plan is c0ffee9"* ]] && ! grep -q "git/trees" "$2/calls.log"' "$rc" "$out" "$w"

n_co=0
publish() {   # publish WORLD RESUME: runs "Tag and publish the release" for v1.2.0 of d00d001, in a new checkout
    local c="$tmp/publish-$((n_co += 1))" f
    mkdir -p "$c/extras/telegraf"
    for f in server-prep.sh server-preconfig.sh server-audit.sh server-prep.conf.example extras/telegraf/telegraf.conf.example; do
        printf 'content of %s\n' "$f" > "$c/$f"
    done
    printf '# Changelog\n\n## [Unreleased]\n\n## [1.2.0] - 2026-12-18\n\n- Fix: one.\n' > "$c/CHANGELOG.md"
    printf -- '- Fix: one.\n' > "$c/notes.md"
    : > "$tmp/output"
    run_step 'Tag and publish the release' "$c" FAKE_GH="$1" FAKE_HEAD=d00d001 RESUME="$2" VERSION=1.2.0 MODE=train \
        FRIDAY=2026-12-18 MILESTONE_URL=https://github.com/example/server-prep/milestone/8 PLAN_SHA=d00d001 \
        REPO=example/server-prep GITHUB_OUTPUT="$tmp/output"
}
draft_of() { jq -r '.[] | select(.tag_name == "v1.2.0") | .draft' "$1/releases.json"; }
export -f draft_of
w=$(world step-publish)
publish "$w" 0
check 'publish: tags d00d001 and publishes v1.2.0, released=1' bash -c \
    '[[ $0 == 0 && $(draft_of "$1") == false ]] && grep -qx "released=1" "$2" && grep -q "^POST repos/example/server-prep/git/tags tag=v1.2.0 .*object=d00d001" "$1/calls.log" && grep -qx "release create v1.2.0" "$1/calls.log"' \
    "$rc" "$w" "$tmp/output"
w=$(world step-upload-stops)
touch "$w/upload-stops"
publish "$w" 0
check 'publish: the upload stops, the release stays a draft: the run fails, no released=1' bash -c \
    '[[ $0 != 0 && $(draft_of "$1") == true ]] && ! grep -q released "$2"' "$rc" "$w" "$tmp/output"
rm "$w/upload-stops"
: > "$w/calls.log"
publish "$w" 1
check 'publish, resumed with that draft: uploads again, publishes it, released=1, no second tag or release' bash -c \
    '[[ $0 == 0 && $(draft_of "$1") == false ]] && grep -qx "released=1" "$2" && grep -qx "release upload v1.2.0" "$1/calls.log" && grep -qx "release edit v1.2.0" "$1/calls.log" && ! grep -qE "^POST .*git/(tags|refs)|release create" "$1/calls.log"' \
    "$rc" "$w" "$tmp/output"
: > "$w/calls.log"
publish "$w" 1
check 'publish, already published: changes nothing, released=1' bash -c \
    '[[ $0 == 0 ]] && grep -qx "released=1" "$2" && ! grep -qE "^(POST|PATCH) |release (create|upload|edit)" "$1/calls.log"' \
    "$rc" "$w" "$tmp/output"
w=$(world step-draft-stays)
edit "$w" releases.json '[{"tag_name": "v1.2.0", "published_at": null, "draft": true}] + .'
edit "$w" tags.json '. + {"v1.2.0": {"type": "tag", "sha": "7a90120"}}'
edit "$w" tagobjs.json '. + {"7a90120": "d00d001"}'
printf '^release edit\n' > "$w/fail"
publish "$w" 1
check 'publish: a draft GitHub will not publish: the run fails, no released=1 (the week is not closed as released)' bash -c \
    '[[ $0 != 0 && $(draft_of "$1") == true ]] && grep -qx "release edit v1.2.0" "$1/calls.log" && ! grep -q released "$2"' \
    "$rc" "$w" "$tmp/output"
w=$(world step-tag-elsewhere)
edit "$w" tags.json '. + {"v1.2.0": {"type": "tag", "sha": "7a90120"}}'
edit "$w" tagobjs.json '. + {"7a90120": "bad0bad"}'
publish "$w" 1
check 'publish: the tag v1.2.0 names another commit: the run fails before any release, no released=1' bash -c \
    '[[ $0 == 1 && $3 == *"::error::the tag v1.2.0 points to bad0bad, not to the release commit d00d001"* ]] && ! grep -qE "^POST |release (create|upload|edit)" "$1/calls.log" && ! grep -q released "$2"' \
    "$rc" "$w" "$tmp/output" "$out"
w=$(world step-tag-light)
edit "$w" tags.json '. + {"v1.2.0": {"type": "commit", "sha": "d00d001"}}'
publish "$w" 1
check 'publish: a lightweight tag on the release commit is kept: no new tag, the release is published' bash -c \
    '[[ $0 == 0 && $(draft_of "$1") == false ]] && grep -qx "released=1" "$2" && grep -qx "release create v1.2.0" "$1/calls.log" && ! grep -qE "^POST .*git/(tags|refs)" "$1/calls.log"' \
    "$rc" "$w" "$tmp/output"
w=$(world step-tag-light-elsewhere)
edit "$w" tags.json '. + {"v1.2.0": {"type": "commit", "sha": "bad0bad"}}'
publish "$w" 1
check 'publish: a lightweight tag on another commit: the run fails before any release' bash -c \
    '[[ $0 == 1 && $2 == *"points to bad0bad"* ]] && ! grep -qE "release (create|upload|edit)" "$1/calls.log"' "$rc" "$w" "$out"

if ((fail)); then
    printf 'not ok: scripts/release-plan.sh (see above)\n'
    exit 1
fi
printf 'ok: the release plan: window, bump, gates, last call, holidays, resume, actors and the release steps\n'
