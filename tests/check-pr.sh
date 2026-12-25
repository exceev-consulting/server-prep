#!/usr/bin/env bash
# Checks scripts/check-pr.sh, the pull request hygiene checks of CONTRIBUTING.md (issue #41), on sample
# pull requests: the title form, a release-notes label, and a line under ## [Unreleased] in CHANGELOG.md
# when server-*.sh, server-prep.conf.example or extras/ change (skip-changelog waives it). Offline first,
# then with --pr against a fake gh, which answers only the read calls the script must make: it compares
# CHANGELOG.md at the merge base and at the head, never at the base branch's tip. With GITHUB_ACTIONS=true,
# a title cannot reach the start of a line or an ::error line. It also keeps the five release-notes labels
# of the script in step with tests/labels.sh and .github/release.yml, and reads .github/labeler.yml (the
# area labels of the labeler workflow) with a strict reader: every label it adds must be in
# .github/labels.yml. The --pr part needs jq: without it, it is skipped, except in CI. No root, no
# network, and nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$SCRIPT_DIR/scripts/check-pr.sh"
LABELS="$SCRIPT_DIR/.github/labels.yml"
LABELER="$SCRIPT_DIR/.github/labeler.yml"
TITLE_FORM='<script or area>: <what changes>'
TITLE_EXAMPLE='"server-audit.sh: detect Openship"'
TITLE_CNTRL='keep it on one line, with no tab or other control character'
LABEL_HINT='add one of these labels: security, enhancement, bug, documentation, skip-changelog'
CHANGELOG_HINT='add a line under ## [Unreleased] in CHANGELOG.md, or the skip-changelog label'
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# expect WHAT STATUS [WANT...] -- ARGS...: runs scripts/check-pr.sh ARGS, checks its exit status and
# that its output (stdout and stderr) holds every WANT. Exits at the first failure.
expect() {
    local what="$1" want_rc="$2" out rc w
    local wants=()
    shift 2
    while (( $# )) && [[ "$1" != -- ]]; do
        wants+=("$1")
        shift
    done
    shift
    # GITHUB_ACTIONS is true in CI: these runs leave out the ::error lines, which section 4 checks.
    out="$(GITHUB_ACTIONS="" bash "$CHECK" "$@" 2>&1)"
    rc=$?
    if (( rc != want_rc )); then
        printf 'not ok: %s: exit %d, want %d. Output:\n%s\n' "$what" "$rc" "$want_rc" "$out"
        exit 1
    fi
    for w in "${wants[@]}"; do
        if [[ "$out" != *"$w"* ]]; then
            printf 'not ok: %s: the output does not say "%s":\n%s\n' "$what" "$w" "$out"
            exit 1
        fi
    done
    printf 'ok: %s\n' "$what"
}

files() {   # files NAME PATH...: writes the changed paths to $tmp/NAME and prints that file's path
    local name="$1"
    shift
    printf '%s\n' "$@" > "$tmp/$name"
    printf '%s' "$tmp/$name"
}

# --- (1) Titles ----------------------------------------------------------------------------------

for t in 'server-prep.sh: add vim' 'server-audit.sh: detect Openship' 'firewall: keep the old rules' \
    'docs: fix a link' 'lint.yml, release.yml, scripts/check.sh: run check.sh' 'release: v1.2.3' \
    'ci: bump actions/checkout from 7.0.0 to 7.0.1' '.claude/settings.json, .claude/hooks: guard Bash' \
    'docs: café — naïve'; do
    expect "title \"$t\" passes" 0 "ok: title \"$t\"" 'PR hygiene: 3 checks pass' -- --title "$t" --label enhancement
done
for t in 'Update stuff' 'fix(cloudflared): keep the token off sudo' 'build(deps): bump x' 'Revert "docs: x"' \
    'docs:no space' 'docs: ' 'docs:  ' 'docs:  x' 'docs,scripts: x' ' docs: x'; do
    expect "title \"$t\" fails and shows the form" 1 "fail: title \"$t\"" "$TITLE_FORM" "$TITLE_EXAMPLE" \
        'PR hygiene: 1 of 3 checks fail' -- --title "$t" --label enhancement
done
# A title set through the API can hold a line break, a carriage return or a tab: each one fails, and the
# title is shown with a space in its place.
for t in $'docs: x\ny' $'docs: x\r' $'docs: x\ty' $'docs: x\x7f' $'docs:\tx'; do
    expect "title $(printf '%q' "$t") fails and says to keep it on one line" 1 "fail: title \"${t//[[:cntrl:]]/ }\"" \
        "$TITLE_CNTRL" "$TITLE_FORM" 'PR hygiene: 1 of 3 checks fail' -- --title "$t" --label enhancement
done

# --- (2) Labels ----------------------------------------------------------------------------------

expect 'no label fails' 1 "fail: labels: $LABEL_HINT" -- --title 'docs: x'
expect 'only an area label fails' 1 "fail: labels: $LABEL_HINT" -- --title 'docs: x' --label 'area: ci'
expect 'a label that differs in case fails' 1 "fail: labels: $LABEL_HINT" -- --title 'docs: x' --label 'Bug'
for l in security enhancement bug documentation skip-changelog; do
    expect "the $l label alone passes" 0 "ok: labels: $l" -- --title 'docs: x' --label 'area: docs' --label "$l"
done

# --- (3) Changelog -------------------------------------------------------------------------------

changelog() {   # changelog NAME UNRELEASED_LINES RELEASED_LINES: writes a CHANGELOG.md copy to $tmp/NAME
    {
        printf '# Changelog\n\nHighlights of each release.\n\n## [Unreleased]\n\n'
        [[ -z "$2" ]] || printf '%s\n\n' "$2"
        printf '## [1.0.0] - 2026-01-01\n\n'
        [[ -z "$3" ]] || printf '%s\n' "$3"
        printf -- '- An old line.\n'
    } > "$tmp/$1"
}
changelog base.md '' ''
changelog added.md '- A new line.' ''
# Blank lines and a line of spaces under [Unreleased]: no line added.
sed 's/^## \[Unreleased\]$/## [Unreleased]\n\n  \n/' "$tmp/base.md" > "$tmp/blank.md"
changelog released.md '' '- A line under the old version.'
changelog heading.md '### Fixed' ''
changelog heading-plus.md $'### Fixed\n\n- A new line.' ''
changelog heading-empty.md '#' ''
changelog issue-ref.md '#123: a line that starts with an issue reference.' ''
changelog moved-base.md '- A line the release moved.' ''
changelog moved-head.md '- A line the release moved.' ''
changelog moved-plus.md $'- A line the release moved.\n- A new line.' ''
sed 's/^## \[Unreleased\]$/## Next/' "$tmp/added.md" > "$tmp/no-heading.md"
with_cl() {   # with_cl BASE HEAD: the options of two CHANGELOG.md copies
    printf '%s\n' --changelog-base "$tmp/$1" --changelog-head "$tmp/$2"
}

expect 'docs and scripts alone need no line, and no copy' 0 'ok: changelog: not needed' -- \
    --title 'docs: x' --label documentation --files "$(files f-docs docs/x.md scripts/x.sh)"
expect 'server-prep.sh without CHANGELOG.md fails' 1 \
    "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$(files f-prep server-prep.sh docs/x.md)"
expect 'server-prep.sh with the skip-changelog label passes' 0 'ok: changelog: skip-changelog label' -- \
    --title 'server-prep.sh: x' --label enhancement --label skip-changelog --files "$tmp/f-prep"
expect 'two paths that need a line are named as one and 1 more' 1 \
    "changes server-prep.sh and 1 more: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$(files f-two server-prep.sh extras/x.sh)"

files f-cl server-prep.sh CHANGELOG.md >/dev/null
mapfile -t opts < <(with_cl base.md added.md)
expect 'a line added under [Unreleased] passes' 0 'ok: changelog: a line under ## [Unreleased]' \
    'PR hygiene: 3 checks pass' -- --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl base.md blank.md)
expect 'only a blank line added fails' 1 "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl base.md heading.md)
expect 'only a heading added (### Fixed) fails' 1 "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl base.md heading-plus.md)
expect 'a heading and a line under it pass' 0 'ok: changelog: a line under ## [Unreleased]' -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl base.md heading-empty.md)
expect 'only an empty heading added (#) fails' 1 "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl base.md issue-ref.md)
expect 'a line that starts with an issue reference (#123: ...) passes' 0 'ok: changelog: a line under ## [Unreleased]' -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl base.md released.md)
expect 'a line added under [1.0.0] fails' 1 "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl moved-base.md moved-head.md)
expect 'a line the merge base already had (branch opened before a release) fails' 1 \
    "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl moved-base.md moved-plus.md)
expect 'the same plus one new line passes' 0 'ok: changelog: a line under ## [Unreleased]' -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
mapfile -t opts < <(with_cl base.md no-heading.md)
expect 'a head without an [Unreleased] heading fails' 1 'CHANGELOG.md has no ## [Unreleased] heading' \
    "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT" -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" "${opts[@]}"
expect 'CHANGELOG.md among the files without its copies is a wrong option' 2 'needs --changelog-base' -- \
    --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl"
# That wrong option exits before any result line.
out="$(GITHUB_ACTIONS="" bash "$CHECK" --title 'server-prep.sh: x' --label enhancement --files "$tmp/f-cl" 2>/dev/null)"
if [[ -n "$out" ]]; then
    printf 'not ok: the wrong option without the CHANGELOG.md copies prints result lines first:\n%s\n' "$(sed 's/^/  | /' <<<"$out")"
    exit 1
fi
printf 'ok: the wrong option without the CHANGELOG.md copies comes before any result line\n'
expect 'CHANGELOG.md among the files with the skip-changelog label needs no copy' 0 'ok: changelog: skip-changelog label' -- \
    --title 'server-prep.sh: x' --label enhancement --label skip-changelog --files "$tmp/f-cl"
expect 'CHANGELOG.md alone (no path needs a line) needs no copy' 0 'ok: changelog: not needed' -- \
    --title 'docs: x' --label documentation --files "$(files f-cl-only CHANGELOG.md docs/x.md)"

for p in server-audit.sh server-preconfig.sh server-prep.conf.example extras/github-runners/x.sh; do
    expect "$p needs a line" 1 "fail: changelog: this pull request changes $p: $CHANGELOG_HINT" -- \
        --title 'docs: x' --label bug --files "$(files f-one "$p")"
done
expect 'the old name of a rename needs a line' 1 \
    "fail: changelog: this pull request changes server-old.sh: $CHANGELOG_HINT" -- \
    --title 'docs: x' --label bug --files "$(files f-rename docs/old.sh server-old.sh)"
expect 'a server-*.sh in tests/, docs/ or a server-* folder needs no line' 0 'ok: changelog: not needed' -- \
    --title 'docs: x' --label bug --files "$(files f-nested tests/server-x.sh docs/server-x.sh server-x/y.sh)"

# --- (4) What reaches the workflow log -----------------------------------------------------------

gha_case() {   # gha_case WHAT TITLE: three failed checks; the title stays out of ::error and off the start of a line
    local what="$1" title="$2" out rc line errors=0
    out="$(GITHUB_ACTIONS=true bash "$CHECK" --title "$title" --files "$tmp/f-prep" 2>&1)"
    rc=$?
    if (( rc != 1 )) || [[ "$out" != *'PR hygiene: 3 of 3 checks fail'* ]]; then
        printf 'not ok: %s: exit %d, want 1 and three failed checks. Output:\n%s\n' "$what" "$rc" "$(sed 's/^/  | /' <<<"$out")"
        exit 1
    fi
    while IFS= read -r line; do
        if [[ "$line" == '::error title=pr-hygiene::'* ]]; then
            errors=$((errors + 1))
            if [[ "$line" == *stuff* ]]; then
                printf 'not ok: %s: an ::error line holds the title: %s\n' "$what" "$line"
                exit 1
            fi
        elif [[ "$line" =~ ^[[:space:]]*:: || "$line" == *'##['* ]]; then
            printf 'not ok: %s: the runner would read this line as a command: %s\n' "$what" "$line"
            exit 1
        fi
    done <<<"$out"
    if (( errors != 3 )); then
        printf 'not ok: %s: %d ::error lines, want 3. Output:\n%s\n' "$what" "$errors" "$(sed 's/^/  | /' <<<"$out")"
        exit 1
    fi
    printf 'ok: %s\n' "$what"
}
gha_case 'with GITHUB_ACTIONS=true, one ::error per failed check, without the title' 'Update ::stuff'
gha_case 'a title with a line break cannot start a line' $'Update\n::warning::stuff\n  ::error::stuff'
gha_case 'a title with ##[ (the old command form) is broken up' 'Update ##[error]stuff'
out="$(GITHUB_ACTIONS="" bash "$CHECK" --title 'Update ::stuff' --files "$tmp/f-prep" 2>&1)"
if [[ "$out" == *'::error'* ]]; then
    printf 'not ok: without GITHUB_ACTIONS=true, ::error lines are printed:\n%s\n' "$(sed 's/^/  | /' <<<"$out")"
    exit 1
fi
printf 'ok: without GITHUB_ACTIONS=true, no ::error line\n'

# --- (5) Options ---------------------------------------------------------------------------------

expect 'no option exits 2' 2 'give --pr NUMBER' --
expect '--pr abc exits 2' 2 'needs a pull request number' -- --pr abc
expect '--pr without a value exits 2' 2 '--pr needs a value' -- --pr
# An option right after one that takes a value is never taken as that value: --title --help took
# "--help" as the title, and --files --help read a file named --help.
for opt in --pr --title --label --files --changelog-base --changelog-head; do
    expect "$opt followed by another option exits 2" 2 "$opt needs a value" -- --title 'docs: x' "$opt" --help
done
expect 'an unknown option exits 2' 2 'unknown option: --nope' -- --nope
expect '--help exits 0' 0 'Usage:' -- --help
expect '--pr with --title exits 2' 2 'not both' -- --pr 7 --title 'docs: x'
expect '--pr with --label exits 2' 2 'go with --title' -- --pr 7 --label bug
expect '--changelog-base alone exits 2' 2 'go together' -- --title 'docs: x' --changelog-base "$tmp/base.md"
expect 'a --files file that is not there exits 1' 1 'cannot read' -- --title 'docs: x' --files "$tmp/none"

# --- (6) --pr against a fake gh ------------------------------------------------------------------

if ! command -v jq >/dev/null; then
    if [[ "${CI:-}" == true ]]; then
        printf 'not ok: the --pr test needs jq, which GitHub-hosted runners have\n'
        exit 1
    fi
    printf 'skip: the --pr test (scripts/check-pr.sh --pr) needs jq\n'
else
    BASE=$(printf 'a%.0s' {1..40})   # base.sha, the base branch's tip
    HEAD=$(printf 'b%.0s' {1..40})   # head.sha
    MB=$(printf 'c%.0s' {1..40})     # the merge base, older than BASE
    mkdir -p "$tmp/bin"
    # Answers only the calls the script must make, with these exact arguments; any other call exits 3.
    # It answers the contents call at BASE too, so a script that compared with the base branch's tip
    # instead of the merge base would read it.
    cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
raw='api -H Accept: application/vnd.github.raw repos/{owner}/{repo}/contents/CHANGELOG.md?ref='
case "$*" in
    'api repos/{owner}/{repo}/pulls/7') cat "$FAKE_PR" ;;
    'api --paginate repos/{owner}/{repo}/pulls/7/files?per_page=100') cat "$FAKE_FILES" ;;
    "api repos/{owner}/{repo}/compare/$FAKE_BASE...$FAKE_HEAD?per_page=1")
        printf '{"merge_base_commit":{"sha":"%s"},"commits":[]}\n' "$FAKE_MB" ;;
    "$raw$FAKE_MB"|"$raw$FAKE_BASE"|"$raw$FAKE_HEAD")
        all="$*"
        ref="${all##*ref=}"
        [[ "$ref" != "${FAKE_FAIL_REF:-}" ]] || { printf 'gh: Not Found (HTTP 404)\n' >&2; exit 1; }
        case "$ref" in
            "$FAKE_MB") cat "$FAKE_CL_MB" ;;
            "$FAKE_BASE") cat "$FAKE_CL_BASE" ;;
            *) cat "$FAKE_CL_HEAD" ;;
        esac ;;
    *) printf 'fake gh: unexpected call: gh %s\n' "$*" >&2; exit 3 ;;
esac
EOF
    chmod +x "$tmp/bin/gh"

    pr_json() {   # pr_json TITLE LABELS_JSON CHANGED_FILES: writes the pull request to $tmp/pr.json
        jq -n --arg t "$1" --argjson l "$2" --argjson n "$3" --arg b "$BASE" --arg h "$HEAD" \
            '{number: 7, title: $t, body: "::warning::never read", labels: ($l | map({name: .})),
              base: {sha: $b, ref: "main"}, head: {sha: $h}, changed_files: $n}' > "$tmp/pr.json"
    }
    # Two pages printed back to back, as gh api --paginate does; the second holds a rename.
    printf '%s' '[{"filename":"server-prep.sh","status":"modified"},{"filename":"CHANGELOG.md","status":"modified"}]' > "$tmp/pages-cl.json"
    printf '%s\n' '[{"filename":"extras/new.sh","previous_filename":"extras/old.sh","status":"renamed"}]' >> "$tmp/pages-cl.json"
    printf '%s' '[{"filename":"docs/x.md","status":"modified"}]' > "$tmp/pages-nocl.json"
    printf '%s\n' '[{"filename":"docs/server-x.sh","previous_filename":"server-prep.sh","status":"renamed"}]' >> "$tmp/pages-nocl.json"
    printf '%s\n' '[{"filename":"docs/x.md","status":"modified"}]' > "$tmp/pages-docs.json"

    # pr_case WHAT STATUS FILES_JSON CL_MB CL_BASE CL_HEAD WANT [NOT_WANT]: runs check-pr.sh --pr 7
    pr_case() {
        local what="$1" want_rc="$2" out rc
        out="$(PATH="$tmp/bin:$PATH" FAKE_PR="$tmp/pr.json" FAKE_FILES="$tmp/$3" FAKE_BASE="$BASE" \
            FAKE_HEAD="$HEAD" FAKE_MB="$MB" FAKE_CL_MB="$tmp/$4" FAKE_CL_BASE="$tmp/$5" FAKE_CL_HEAD="$tmp/$6" \
            FAKE_FAIL_REF="${FAKE_FAIL_REF:-}" GITHUB_ACTIONS='' bash "$CHECK" --pr 7 2>&1)"
        rc=$?
        if (( rc != want_rc )) || [[ "$out" != *"$7"* ]] || [[ -n "${8:-}" && "$out" == *"$8"* ]]; then
            printf 'not ok: --pr %s: exit %d (want %d), output:\n%s\nwant "%s"%s\n' "$what" "$rc" "$want_rc" \
                "$out" "$7" "${8:+, never \"$8\"}"
            exit 1
        fi
        printf 'ok: --pr %s\n' "$what"
    }

    pr_json 'server-prep.sh: add vim' '["enhancement", "area: prep"]' 3
    pr_case 'of a pull request with a line passes' 0 pages-cl.json moved-base.md base.md moved-plus.md \
        'PR hygiene: 3 checks pass' 'fake gh'
    pr_case 'compares with the merge base, never the base tip' 1 pages-cl.json moved-base.md base.md moved-head.md \
        "fail: changelog: this pull request changes server-prep.sh and 2 more: $CHANGELOG_HINT" 'cannot read'
    pr_case 'of a line under another version fails' 1 pages-cl.json base.md base.md released.md \
        "changes server-prep.sh and 2 more: $CHANGELOG_HINT"

    pr_json 'Update server-prep.sh' '["area: prep"]' 2
    pr_case 'of a pull request whose server-prep.sh change has no line fails' 1 pages-nocl.json base.md base.md added.md \
        'PR hygiene: 3 of 3 checks fail' 'fake gh'
    pr_case 'counts the old name of a rename' 1 pages-nocl.json base.md base.md added.md \
        "fail: changelog: this pull request changes server-prep.sh: $CHANGELOG_HINT"
    pr_case 'never prints the body' 1 pages-nocl.json base.md base.md added.md 'PR hygiene' 'never read'

    pr_json 'server-prep.sh: add vim' '["area: prep", "skip-changelog"]' 2
    pr_case 'reads the labels live: skip-changelog added later passes' 0 pages-nocl.json base.md base.md added.md \
        'ok: changelog: skip-changelog label'

    pr_json 'docs: fix a link' '["documentation"]' 3001
    pr_case 'with more changed files than GitHub lists counts the line as needed' 1 pages-docs.json base.md base.md added.md \
        'GitHub lists 1 of the 3001 changed files'
    pr_json 'docs: fix a link' '["documentation"]' 1
    pr_case 'of docs alone passes without reading CHANGELOG.md' 0 pages-docs.json base.md base.md added.md \
        'ok: changelog: not needed'
    # $(...) would drop a line break at the end of the title: it fails as one in the middle does.
    pr_json $'docs: fix a link\n' '["documentation"]' 1
    pr_case 'of a title that ends with a line break fails' 1 pages-docs.json base.md base.md added.md \
        "fail: title \"docs: fix a link \": $TITLE_CNTRL"

    pr_json 'server-prep.sh: add vim' '["enhancement"]' 3
    FAKE_FAIL_REF="$HEAD" pr_case 'that cannot read CHANGELOG.md exits 1' 1 pages-cl.json base.md base.md added.md \
        'cannot read CHANGELOG.md at the head'
    # Pull request 8 is not one the fake gh knows: the call fails, as when GitHub cannot be read.
    out="$(PATH="$tmp/bin:$PATH" GITHUB_ACTIONS="" bash "$CHECK" --pr 8 2>&1)"
    rc=$?
    if (( rc != 1 )) || [[ "$out" != *'cannot read pull request #8'* ]]; then
        printf 'not ok: --pr of a pull request gh cannot read: exit %d (want 1), output:\n%s\n' "$rc" "$out"
        exit 1
    fi
    printf 'ok: --pr of a pull request gh cannot read exits 1\n'
fi

# --- (7) The release-notes labels in step ------------------------------------------------------

script_line="$(grep '^RELEASE_LABELS=' "$CHECK")"
test_line="$(grep '^RELEASE_LABELS=' "$SCRIPT_DIR/tests/labels.sh")"
if [[ -z "$script_line" || "$script_line" != "$test_line" ]]; then
    printf 'not ok: the RELEASE_LABELS lines differ:\n  scripts/check-pr.sh: %s\n  tests/labels.sh: %s\n' \
        "$script_line" "$test_line"
    exit 1
fi
printf 'ok: scripts/check-pr.sh and tests/labels.sh list the same release-notes labels\n'
# .github/release.yml also gives breaking a group of its own. Like release-blocker, it is a label of the release
# workflow (TRAIN_LABELS in tests/labels.sh), not one of the five, so those labels are left out here.
read -ra train_labels <<<"$(sed -n 's/^TRAIN_LABELS=(\(.*\))$/\1/p' "$SCRIPT_DIR/tests/labels.sh")"
not_release=(-e '*')
for l in "${train_labels[@]}"; do
    not_release+=(-e "$l")
done
from_release="$(sed -n 's/^ *labels: \[\(.*\)\]$/\1/p' "$SCRIPT_DIR/.github/release.yml" \
    | tr ',' '\n' | sed "s/^ *//; s/ *\$//; s/^['\"]//; s/['\"]\$//" | grep -vxF "${not_release[@]}" | sort -u)"
from_script="$(printf '%s\n' security enhancement bug documentation skip-changelog | sort -u)"
if [[ "$from_release" != "$from_script" ]]; then
    printf 'not ok: .github/release.yml uses other labels than scripts/check-pr.sh:\n%s\n' \
        "$(diff <(printf '%s\n' "$from_script") <(printf '%s\n' "$from_release"))"
    exit 1
fi
printf 'ok: .github/release.yml sorts the release notes by the same five labels, besides the release workflow'"'"'s\n'

# --- (8) .github/labeler.yml ---------------------------------------------------------------------

end_labeler_label() {   # end_labeler_label: the label check_labeler has just read (its locals) needs a glob
    if [[ -n "$label" ]] && (( globs == 0 )); then
        printf 'not ok: label "%s" has no glob\n' "$label"
        bad=1
    fi
}

check_labeler() {   # check_labeler FILE: prints each problem; returns 1 on any
    # Stricter than YAML on purpose: only comments, blank lines and four line shapes, each value in
    # double quotes with no " or \ inside, so this reads exactly what YAML and the labeler read.
    local file="$1" line lineno=0 bad=0 state=none label="" globs=0 key glob seen=" "
    local key_re='^"([^"\\]+)":$' glob_re='^          - "([^"\\]+)"$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        [[ -z "$line" || "$line" == '#'* ]] && continue
        if [[ "$line" =~ $key_re ]]; then
            end_labeler_label
            key="${BASH_REMATCH[1]}" label="${BASH_REMATCH[1]}" globs=0 state=key
            if [[ "$key" != 'area: '* ]]; then
                printf 'not ok: line %d: label "%s" does not start with "area: "\n' "$lineno" "$key"
                bad=1
            fi
            if ! grep -qxF -- "- name: \"$key\"" "$LABELS"; then
                printf 'not ok: line %d: label "%s" is not in .github/labels.yml (same name, case and spaces)\n' \
                    "$lineno" "$key"
                bad=1
            fi
            if [[ "$seen" == *" $key "* ]]; then
                printf 'not ok: line %d: label "%s" is there twice\n' "$lineno" "$key"
                bad=1
            fi
            seen="$seen$key "
        elif [[ "$line" == '  - changed-files:' && "$state" == key ]]; then
            state=changed
        elif [[ "$line" == '      - any-glob-to-any-file:' && "$state" == changed ]]; then
            state=any
        elif [[ "$line" =~ $glob_re && ( "$state" == any || "$state" == glob ) ]]; then
            glob="${BASH_REMATCH[1]}"
            if [[ "$glob" == *' '* ]]; then
                printf 'not ok: line %d: glob "%s" holds a space\n' "$lineno" "$glob"
                bad=1
            fi
            globs=$((globs + 1)) state=glob
        else
            printf 'not ok: line %d: want a comment, a blank line, "<label>":, "  - changed-files:", "      - any-glob-to-any-file:" or a glob in double quotes, in that order: %s\n' \
                "$lineno" "$line"
            bad=1
        fi
    done < "$file"
    end_labeler_label
    if [[ "$seen" == ' ' ]]; then
        printf 'not ok: no label in %s\n' "$file"
        bad=1
    fi
    return "$bad"
}

if ! check_labeler "$LABELER"; then
    printf 'not ok: .github/labeler.yml has problems (see above)\n'
    exit 1
fi
printf 'ok: .github/labeler.yml: %d labels, all in .github/labels.yml, each with a glob\n' "$(grep -c '^"' "$LABELER")"

labeler_broken() {   # labeler_broken WHAT FILE WANT: check_labeler must fail on FILE and say WANT
    local out
    if out="$(check_labeler "$2" 2>&1)"; then
        printf 'not ok: %s passes, want a failure\n' "$1"
        exit 1
    fi
    if [[ "$out" != *"$3"* ]]; then
        printf 'not ok: %s fails without saying "%s":\n%s\n' "$1" "$3" "$out"
        exit 1
    fi
    printf 'ok: %s fails\n' "$1"
}

{ cat "$LABELER"; printf '%s\n' '' '"area: tests":' '  - changed-files:' '      - any-glob-to-any-file:' '          - "tests/**"'; } \
    > "$tmp/labeler-missing.yml"
labeler_broken 'a labeler label missing from labels.yml' "$tmp/labeler-missing.yml" \
    'label "area: tests" is not in .github/labels.yml'
sed 's/^"area: ci":$/"area:ci":/' "$LABELER" > "$tmp/labeler-nospace.yml"
labeler_broken 'a labeler label without the space after the colon' "$tmp/labeler-nospace.yml" \
    'label "area:ci" is not in .github/labels.yml'
sed 's/^"area: prep":$/area: prep:/' "$LABELER" > "$tmp/labeler-unquoted.yml"
labeler_broken 'an unquoted labeler label' "$tmp/labeler-unquoted.yml" 'want a comment, a blank line'
sed 's/^          - "server-prep.sh"$/          - server-prep.sh/' "$LABELER" > "$tmp/labeler-glob.yml"
labeler_broken 'an unquoted glob' "$tmp/labeler-glob.yml" 'want a comment, a blank line'
sed 's/any-glob-to-any-file:/any-glob-to-all-files:/' "$LABELER" > "$tmp/labeler-key.yml"
labeler_broken 'another matcher than any-glob-to-any-file' "$tmp/labeler-key.yml" 'want a comment, a blank line'
sed '/^          - "site\/\*\*"$/d' "$LABELER" > "$tmp/labeler-noglob.yml"
labeler_broken 'a labeler label without a glob' "$tmp/labeler-noglob.yml" 'label "area: site" has no glob'

printf 'ok: the pull request hygiene checks and .github/labeler.yml\n'
