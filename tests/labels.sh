#!/usr/bin/env bash
# Checks .github/labels.yml, the label taxonomy (issue #24): every label has a name, a color of 6 hex
# digits and a description of 100 characters at most, each a double-quoted string; no two names match
# ignoring case; and the five labels the release notes use are there. It checks that the sync job of
# .github/workflows/labels.yml checks out main. Then it runs the same check on broken copies built in
# a temp folder. When mikefarah yq and jq are installed (GitHub-hosted runners
# have both), it also checks that yq reads the same labels, and runs scripts/sync-labels.sh (the sync
# of the labels workflow) against a fake gh: what it adds and updates, that it never deletes or
# renames a label, and its summary line. Without them it skips that part, except in CI. It never
# reads the labels on GitHub. No root, no network, and nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABELS="$SCRIPT_DIR/.github/labels.yml"
# .github/release.yml sorts the release notes by these. .github/dependabot.yml also sets
# skip-changelog. scripts/check-pr.sh accepts the same five as a pull request's release-notes label:
# tests/check-pr.sh checks that its RELEASE_LABELS line is the same as this one.
RELEASE_LABELS=(security enhancement bug documentation skip-changelog)
# The release workflow reads these (scripts/release-plan.sh): breaking stops the weekly release (a
# major one is a maintainer's run) and release-blocker holds it. .github/release.yml lists breaking.
TRAIN_LABELS=(breaking release-blocker)
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

end_label() {   # end_label: checks the label parse_labels has just read (its locals) and prints it as name TAB color TAB description
    local bad=0
    if (( ncolor != 1 )); then
        printf 'not ok: label "%s": %d color lines, want 1\n' "$name" "$ncolor"
        bad=1
    elif [[ ! "$color" =~ ^[0-9A-Fa-f]{6}$ ]]; then
        printf 'not ok: label "%s": color "%s" is not 6 hex digits (no #)\n' "$name" "$color"
        bad=1
    fi
    if (( ndesc != 1 )); then
        printf 'not ok: label "%s": %d description lines, want 1\n' "$name" "$ndesc"
        bad=1
    elif [[ -z "$desc" ]]; then
        printf 'not ok: label "%s": empty description\n' "$name"
        bad=1
    elif (( ${#desc} > 100 )); then
        # GitHub refuses it, so the sync of scripts/sync-labels.sh would fail after the merge.
        # ${#desc} counts characters in a UTF-8 locale but bytes in the C locale: all descriptions are
        # ASCII today, so keep them ASCII or a check could pass on one machine and fail on another.
        printf 'not ok: label "%s": description of %d characters, GitHub takes 100 at most\n' "$name" "${#desc}"
        bad=1
    fi
    (( bad )) || printf '%s\t%s\t%s\n' "$name" "$color" "$desc" >&3
    return "$bad"
}

parse_labels() {   # parse_labels FILE: prints each valid label on fd 3 and each problem on stdout; returns 1 on any problem
    # Stricter than YAML on purpose: only blank lines, comments and the three keys, each value in
    # double quotes with no " or \ inside, so this reads exactly what YAML reads.
    local file="$1" line lineno=0 bad=0 key value open=0
    local name="" color="" desc="" ncolor=0 ndesc=0
    local re='^(- name|  color|  description): "([^"\\]*)"$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        [[ -z "$line" || "$line" == '#'* ]] && continue
        if [[ ! "$line" =~ $re ]]; then
            printf 'not ok: line %d: want a comment, a blank line, - name, color or description with a value in double quotes (no " or \\ inside): %s\n' \
                "$lineno" "$line"
            bad=1
            continue
        fi
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        if [[ "$value" == *$'\t'* || "$value" == ' '* || "$value" == *' ' ]]; then
            printf 'not ok: line %d: the value holds a tab or starts or ends with a space: %s\n' "$lineno" "$line"
            bad=1
            continue
        fi
        if [[ "$key" == '- name' ]]; then
            if (( open )); then end_label || bad=1; fi
            open=1 name="$value" color="" desc="" ncolor=0 ndesc=0
            if [[ -z "$name" ]]; then
                printf 'not ok: line %d: empty name\n' "$lineno"
                bad=1
            fi
        elif (( ! open )); then
            printf 'not ok: line %d: %s before the first - name\n' "$lineno" "${key#  }"
            bad=1
        elif [[ "$key" == '  color' ]]; then
            color="$value" ncolor=$((ncolor + 1))
        else
            desc="$value" ndesc=$((ndesc + 1))
        fi
    done < "$file"
    if (( open )); then end_label || bad=1; fi
    return "$bad"
}

check_labels() {   # check_labels FILE: prints each problem; returns 1 on any
    local file="$1" bad=0 parsed names dups dup l json read_by_yq
    [[ -f "$file" ]] || { printf 'not ok: %s not found\n' "$file"; return 1; }
    # The labels go to fd 3, captured in a file; the problems go straight to stdout.
    parse_labels "$file" 3>"$tmp/parsed" || bad=1
    parsed="$(cat "$tmp/parsed")"
    if [[ -z "$parsed" ]]; then
        printf 'not ok: no valid label in the file\n'
        return 1
    fi
    names="$(cut -f1 <<<"$parsed")"
    dups="$(tr '[:upper:]' '[:lower:]' <<<"$names" | sort | uniq -d)"
    if [[ -n "$dups" ]]; then
        while IFS= read -r dup; do
            printf 'not ok: two labels are named "%s" ignoring case\n' "$dup"
        done <<<"$dups"
        bad=1
    fi
    for l in "${RELEASE_LABELS[@]}"; do
        if ! grep -qxF -- "$l" <<<"$names"; then
            printf 'not ok: label "%s" is missing: the release notes use it, never rename or remove it\n' "$l"
            bad=1
        fi
    done
    for l in "${TRAIN_LABELS[@]}"; do
        if ! grep -qxF -- "$l" <<<"$names"; then
            printf 'not ok: label "%s" is missing: the release workflow reads it, never rename or remove it\n' "$l"
            bad=1
        fi
    done
    # A second reader when one is there: what yq reads must be what this check read.
    if (( ! bad )) && command -v jq >/dev/null && command -v yq >/dev/null \
        && yq --version 2>&1 | grep -q mikefarah; then
        if ! json="$(yq -o=json '.' "$file" 2>&1)"; then
            printf 'not ok: yq cannot read the file: %s\n' "$json"
            bad=1
        elif ! read_by_yq="$(jq -r 'if type == "array" and all(.[]; type == "object" and ((keys - ["color", "description", "name"]) | length) == 0)
                then .[] | [.name, .color, .description] | map(tostring) | @tsv
                else error("not a list of name, color and description maps") end' <<<"$json" 2>&1)"; then
            printf 'not ok: yq reads something else than a list of labels: %s\n' "$read_by_yq"
            bad=1
        elif [[ "$read_by_yq" != "$parsed" ]]; then
            printf 'not ok: yq reads other labels than this check:\n'
            diff <(printf '%s\n' "$parsed") <(printf '%s\n' "$read_by_yq")
            bad=1
        fi
    fi
    return "$bad"
}

# The repo itself
if ! check_labels "$LABELS"; then
    printf 'not ok: .github/labels.yml has problems (see above)\n'
    exit 1
fi
printf 'ok: .github/labels.yml: %d labels, all valid, no duplicate, release-notes labels there\n' \
    "$(grep -c '^- name: ' "$LABELS")"

# The sync job checks out main itself: a re-run of an old run would otherwise sync the file of that
# run's older commit and put back an old color or description.
WORKFLOW="$SCRIPT_DIR/.github/workflows/labels.yml"
if ! awk '/^  sync:$/ { s = 1; next } s && /^  [a-z]/ { exit } s && /^          ref: main$/ { found = 1 }
          END { exit !found }' "$WORKFLOW"; then
    printf 'not ok: the sync job of .github/workflows/labels.yml does not check out main (ref: main)\n'
    exit 1
fi
printf 'ok: the sync job of .github/workflows/labels.yml checks out main\n'

# The check on broken copies
expect_broken() {   # expect_broken WHAT FILE WANT: check_labels must fail on FILE and say WANT
    local out
    if out="$(check_labels "$2" 2>&1)"; then
        printf 'not ok: %s passes, want a failure\n' "$1"
        exit 1
    fi
    if [[ "$out" != *"$3"* ]]; then
        printf 'not ok: %s fails without saying "%s":\n%s\n' "$1" "$3" "$out"
        exit 1
    fi
    printf 'ok: %s fails\n' "$1"
}

drop_label() {   # drop_label NAME OUT: the repo file without label NAME
    awk -v n="- name: \"$1\"" '
        $0 == n { skip = 1; next }
        /^- name: / || /^$/ || /^#/ { skip = 0 }
        !skip' "$LABELS" > "$2"
}

edit_label() {   # edit_label NAME KEY LINE OUT: the repo file with the KEY line of label NAME replaced by LINE ("" drops it)
    awk -v n="- name: \"$1\"" -v k="  $2:" -v r="$3" '
        /^- name: / { in_label = ($0 == n) }
        in_label && index($0, k) == 1 { if (r != "") print r; next }
        { print }' "$LABELS" > "$4"
}

for l in "${RELEASE_LABELS[@]}" "${TRAIN_LABELS[@]}"; do
    drop_label "$l" "$tmp/no-$l.yml"
    expect_broken "a file without $l" "$tmp/no-$l.yml" "label \"$l\" is missing"
done

{ cat "$LABELS"; printf '%s\n' '- name: "Bug"' '  color: "d73a4a"' '  description: "Same name, other case"'; } > "$tmp/dup.yml"
expect_broken 'a file with two names that match ignoring case' "$tmp/dup.yml" 'two labels are named "bug" ignoring case'

edit_label bug color '  color: "#d73a4a"' "$tmp/hash.yml"
expect_broken 'a color with #' "$tmp/hash.yml" 'color "#d73a4a" is not 6 hex digits'

edit_label bug color '  color: "d73a4"' "$tmp/short.yml"
expect_broken 'a color of 5 digits' "$tmp/short.yml" 'color "d73a4" is not 6 hex digits'

edit_label bug color '' "$tmp/no-color.yml"
expect_broken 'a label without color' "$tmp/no-color.yml" 'label "bug": 0 color lines, want 1'

edit_label bug description '  description: ""' "$tmp/empty-desc.yml"
expect_broken 'an empty description' "$tmp/empty-desc.yml" 'label "bug": empty description'

edit_label bug description '' "$tmp/no-desc.yml"
expect_broken 'a label without description' "$tmp/no-desc.yml" 'label "bug": 0 description lines, want 1'

edit_label bug color '  color: d73a4a' "$tmp/unquoted.yml"
expect_broken 'an unquoted color' "$tmp/unquoted.yml" 'want a comment, a blank line'

sed 's/^- name: "area: audit"$/- name: area: audit/' "$LABELS" > "$tmp/unquoted-name.yml"
expect_broken 'an unquoted name with ": "' "$tmp/unquoted-name.yml" 'want a comment, a blank line'

sed 's/^- name: "bug"$/- name: ""/' "$LABELS" > "$tmp/empty-name.yml"
expect_broken 'an empty name' "$tmp/empty-name.yml" 'empty name'

edit_label bug description "  description: \"$(printf 'x%.0s' {1..101})\"" "$tmp/long-desc.yml"
expect_broken 'a description of 101 characters' "$tmp/long-desc.yml" 'description of 101 characters'

printf 'ok: the labels check passes on .github/labels.yml and fails on every broken copy\n'

# The sync (scripts/sync-labels.sh) against a fake gh. GitHub starts with the labels of the file, its
# colors in lower case as GitHub stores them.
if ! command -v jq >/dev/null || ! command -v yq >/dev/null || ! yq --version 2>&1 | grep -q mikefarah; then
    if [[ "${CI:-}" == true ]]; then
        printf 'not ok: the sync test needs jq and mikefarah yq, which GitHub-hosted runners have\n'
        exit 1
    fi
    printf 'skip: the sync test (scripts/sync-labels.sh) needs jq and mikefarah yq\n'
    exit 0
fi

mkdir -p "$tmp/bin"
# label list answers only with --limit 200 (30 labels without it); label create logs its arguments;
# any other call (label delete, label edit) fails the test.
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    'label list --limit 200 --json name,color,description')
        cat "$FAKE_GH_LABELS" ;;
    'label create '*)
        if [[ $# -ne 9 || $3 != --color || $5 != --description || $7 != --force || $8 != -- ]]; then
            printf 'fake gh: unexpected call: gh %s\n' "$*" >&2
            exit 3
        fi
        printf '%s\t%s\t%s\n' "$9" "$4" "$6" >> "$FAKE_GH_LOG"
        [[ "$9" != "${FAKE_GH_FAIL:-}" ]] || { printf 'HTTP 422: Validation Failed\n' >&2; exit 1; } ;;
    *)
        printf 'fake gh: unexpected call: gh %s\n' "$*" >&2
        exit 3 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
github="$(yq -o=json '.' "$LABELS" | jq '[.[] | .color |= ascii_downcase]')"

sync_case() {   # sync_case WHAT FILE GITHUB_JSON STATUS WANT_OUT WANT_LOG [--apply]: runs the sync, checks its status, output and gh label create calls
    local what="$1" file="$2" gh_json="$3" want_rc="$4" want_out="$5" want_log="$6" rc out log
    shift 6
    printf '%s\n' "$gh_json" > "$tmp/github.json"
    : > "$tmp/gh.log"
    out="$(PATH="$tmp/bin:$PATH" FAKE_GH_LABELS="$tmp/github.json" FAKE_GH_LOG="$tmp/gh.log" \
        FAKE_GH_FAIL="${FAKE_GH_FAIL:-}" bash "$SCRIPT_DIR/scripts/sync-labels.sh" --file "$file" "$@" 2>&1)"
    rc=$?
    log="$(cat "$tmp/gh.log")"
    if (( rc != want_rc )) || [[ "$out" != *"$want_out"* || "$log" != "$want_log" ]]; then
        printf 'not ok: sync %s: exit %d (want %d), output:\n%s\ngh label create calls:\n%s\nwant output with "%s" and calls:\n%s\n' \
            "$what" "$rc" "$want_rc" "$out" "$log" "$want_out" "$want_log"
        exit 1
    fi
    printf 'ok: sync %s\n' "$what"
}

sync_case 'of the same labels changes nothing (colors compare ignoring case)' \
    "$LABELS" "$github" 0 '0 added, 0 updated' '' --apply
sync_case 'dry run of the same labels' "$LABELS" "$github" 0 'Dry run, nothing changed: 0 to add, 0 to update' ''

edit_label 'area: ci' description '  description: "GitHub Actions, tests, local checks, label sync"' "$tmp/desc.yml"
sync_case 'of one edited description updates that label alone' "$tmp/desc.yml" "$github" 0 \
    'update: "area: ci": description "GitHub Actions, tests, local checks" -> "GitHub Actions, tests, local checks, label sync"
0 added, 1 updated' $'area: ci\tC5DEF5\tGitHub Actions, tests, local checks, label sync' --apply
sync_case 'dry run of one edited description calls no gh label create' "$tmp/desc.yml" "$github" 0 \
    'Dry run, nothing changed: 0 to add, 1 to update' ''

{ cat "$LABELS"; printf '%s\n' '- name: "area: tests"' '  color: "C5DEF5"' '  description: "tests/"'; } > "$tmp/new.yml"
sync_case 'of a new label adds it' "$tmp/new.yml" "$github" 0 \
    '1 added, 0 updated' $'area: tests\tC5DEF5\ttests/' --apply

drop_label epic "$tmp/no-epic.yml"
sync_case 'of a file without a label leaves it on GitHub' "$tmp/no-epic.yml" "$github" 0 \
    'on GitHub only, left as is (the sync never deletes a label): "epic"' '' --apply

renamed="$(jq '[.[] | if .name == "bug" then .name = "Bug" | .color = "ff0000" else . end]' <<<"$github")"
sync_case 'of a name whose case differs updates GitHub'"'"'s label and leaves the rename to a maintainer' \
    "$LABELS" "$renamed" 0 'rename by hand: GitHub names "bug" "Bug": gh label edit "Bug" --name "bug"' \
    $'Bug\td73a4a\tSomething isn\'t working' --apply

FAKE_GH_FAIL='area: ci' sync_case 'that gh fails on exits with 1' "$tmp/desc.yml" "$github" 1 \
    $'0 added, 0 updated\n1 failed' $'area: ci\tC5DEF5\tGitHub Actions, tests, local checks, label sync' --apply

broken="$(jq '[.[] | if .name == "area: ci" then .description += "\nset through the API" else . end]' <<<"$github")"
sync_case 'of a description with a line break on GitHub updates that label alone' "$LABELS" "$broken" 0 \
    'update: "area: ci": description "GitHub Actions, tests, local checks\nset through the API" -> "GitHub Actions, tests, local checks"
0 added, 1 updated' $'area: ci\tC5DEF5\tGitHub Actions, tests, local checks' --apply

many="$(jq '[range(200) | {name: "l\(.)", color: "ededed", description: "d"}]' <<<'null')"
sync_case 'stops when GitHub lists 200 labels or more' "$LABELS" "$many" 1 'GitHub lists 200 labels' '' --apply

printf 'ok: the sync adds and updates only what differs, never deletes or renames a label\n'
