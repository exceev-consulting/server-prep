#!/usr/bin/env bash
# check-pr.sh - the pull request hygiene checks of CONTRIBUTING.md (issue #41).
#
#   scripts/check-pr.sh --pr N
#       reads the pull request's title, labels, changed files and CHANGELOG.md copies from GitHub
#   scripts/check-pr.sh --title TEXT [--label NAME]... [--files FILE] [--changelog-base FILE --changelog-head FILE]
#       the same checks offline (tests, local runs). FILE lists one changed path per line, both names of
#       a renamed file. The two CHANGELOG.md copies are needed only when the changelog check reads them.
#
# Three checks, one result line each (ok: or fail:), then "PR hygiene: 3 checks pass" or
# "PR hygiene: N of 3 checks fail":
# - title: <script or area>: <what changes>, for example "server-audit.sh: detect Openship" or
#   "lint.yml, release.yml, scripts/check.sh: ...", on one line with no control character (a title set
#   through the API can hold a line break or a tab). It becomes the release note line.
# - labels: at least one of the release-notes labels of .github/release.yml (RELEASE_LABELS below).
# - changelog: a pull request that changes server-*.sh at the repo root, server-prep.conf.example or a
#   file under extras/ (added, modified, removed or renamed, old name included) adds a line under
#   ## [Unreleased] in CHANGELOG.md that is neither blank nor a heading (### Fixed alone does not count),
#   unless it has the skip-changelog label. Only lines the head has and the merge base had not count: a
#   line under another version, or one already there when the branch was opened (before a release moved
#   it), does not.
#
# With --pr it reads the live labels, so a label added after the pull request was opened counts on the
# next run, and compares CHANGELOG.md at the merge base (GitHub's compare API, three dots) and at the
# head, never at the base branch's tip. It never reads the pull request's body. The pr-hygiene workflow
# of #41, still to be added (.github/AGENTS.md), is to run it from the base commit's copy, so that a pull
# request's own copy of this script never judges it. That workflow runs on pull_request, where GitHub
# takes the workflow file from the pull request's merge commit: a pull request that changes the workflow
# runs its own version, so its result proves nothing until that diff is reviewed. The title and paths it
# prints never start a line and lose their control characters and any ##[, so the runner reads no
# workflow command in them. With GITHUB_ACTIONS=true it also prints one ::error line per failed check, in
# its own words only.
#
# --pr needs gh (logged in, or GH_TOKEN in the environment; GH_REPO names the repository when the
# current folder is not a clone of it) and jq. It only reads, and writes nothing on the machine.
# Exit status: 0 when the three checks pass, 1 when one fails or GitHub cannot be read, 2 on a wrong
# option.
set -uo pipefail
# The character ranges of the title check stay ASCII.
export LC_ALL=C

# The release notes sort pull requests by these (.github/release.yml). tests/check-pr.sh checks that
# this line is the same as the one in tests/labels.sh.
RELEASE_LABELS=(security enhancement bug documentation skip-changelog)
# After ": ", the text starts with a character that is not a space, so "docs:  " (spaces only) fails.
# The regex alone lets a line break through (. matches it), so the check also refuses control characters.
TITLE_RE='^[A-Za-z0-9._/-]+(, [A-Za-z0-9._/-]+)*: [^[:space:]].*'
TITLE_HINT='write it as <script or area>: <what changes>, for example "server-audit.sh: detect Openship" or "docs: fix a link"'
TITLE_CNTRL_HINT="keep it on one line, with no tab or other control character, and $TITLE_HINT"
CHANGELOG_HINT='add a line under ## [Unreleased] in CHANGELOG.md, or the skip-changelog label'

usage() {
    printf 'Usage: %s --pr NUMBER\n' "${0##*/}"
    printf '       %s --title TEXT [--label NAME]... [--files FILE] [--changelog-base FILE --changelog-head FILE]\n' "${0##*/}"
    printf '  --pr NUMBER            check that pull request, read from GitHub with gh (read only)\n'
    printf '  --title TEXT           the title to check (offline)\n'
    printf '  --label NAME           a label of the pull request; repeat it for each one (offline)\n'
    printf '  --files FILE           the changed paths, one per line, both names of a renamed file (offline)\n'
    printf '  --changelog-base FILE  CHANGELOG.md at the merge base (offline)\n'
    printf '  --changelog-head FILE  CHANGELOG.md at the head (offline)\n'
    printf 'Checks the title form, a release-notes label (%s) and, when\n' "$(label_list)"
    printf 'server-*.sh, server-prep.conf.example or extras/ change, a line under ## [Unreleased] in CHANGELOG.md.\n'
}

label_list() {   # the release-notes labels, comma-separated
    local out="" l
    for l in "${RELEASE_LABELS[@]}"; do
        out="${out:+$out, }$l"
    done
    printf '%s' "$out"
}

wrong() {   # wrong MESSAGE: a wrong option, exit 2
    printf 'check-pr: %s\n' "$*" >&2
    usage >&2
    exit 2
}

fail() {   # fail MESSAGE: GitHub or a file cannot be read, exit 1
    printf 'check-pr: %s\n' "$*" >&2
    exit 1
}

clean() {   # clean TEXT: TEXT safe to print in a workflow log
    # The runner reads a line that starts with :: as a command, and ##[ anywhere in a line (the old
    # form): every control character (line breaks included) becomes a space, and ##[ becomes ## [.
    # The callers never print TEXT at the start of a line.
    local text="$1"
    text="${text//[[:cntrl:]]/ }"
    printf '%s' "${text//'##['/'## ['}"
}

needs_changelog() {   # needs_changelog PATH: true when a change to PATH needs a CHANGELOG.md line
    case "$1" in
        server-prep.conf.example|extras/*) return 0 ;;
        */*) return 1 ;;   # a server-*.sh in another folder (tests/, docs/) is not a server script
        server-*.sh) return 0 ;;
        *) return 1 ;;
    esac
}

unreleased_section() {   # reads CHANGELOG.md on stdin, prints the lines under ## [Unreleased] (release.yml reads it the same way)
    awk '/^## \[/ { if (found) exit; found = ($0 ~ /^## \[Unreleased\]/); next } found'
}

changelog_added() {   # changelog_added BASE_TEXT HEAD_TEXT: true when the head adds a line under ## [Unreleased], not blank, not a heading
    local base="$1" head="$2" added lines
    if ! grep -q '^## \[Unreleased\]' <<<"$head"; then
        printf 'note: CHANGELOG.md has no ## [Unreleased] heading: put it back above the first version\n'
        return 1
    fi
    # diff exits 1 when the sections differ: keep its output, never its status, under pipefail.
    added="$(diff <(unreleased_section <<<"$base") <(unreleased_section <<<"$head"))"
    # A heading such as ### Fixed is not a changelog line: an added line counts when it is neither
    # blank nor a Markdown heading (one to six # then a space or the end of the line), so a line that
    # starts with an issue reference (#123: ...) counts. Two greps on a variable, not a pipe: under
    # pipefail, grep -q could end the first grep with SIGPIPE and fail a line that counts.
    lines="$(grep -Ev '^> [[:space:]]*#{1,6}([[:space:]]|$)' <<<"$added")"
    grep -q '^> [[:space:]]*[^[:space:]]' <<<"$lines"
}

# --- Options -------------------------------------------------------------------------------------

pr="" title="" have_pr=0 have_title=0 files_file="" cl_base="" cl_head="" offline_opts=0
labels=()
while (( $# )); do
    case "$1" in
        --pr|--title|--label|--files|--changelog-base|--changelog-head)
            # A value that starts with - is the next option, not a value: without this, "--title --label bug"
            # took --label as the title. A file whose name starts with - is still reachable as ./-name.
            if (( $# < 2 )) || [[ "$2" == -* ]]; then
                wrong "$1 needs a value"
            fi
            case "$1" in
                --pr) pr="$2" have_pr=1 ;;
                --title) title="$2" have_title=1 ;;
                --label) labels+=("$2") offline_opts=1 ;;
                --files) files_file="$2" offline_opts=1 ;;
                --changelog-base) cl_base="$2" offline_opts=1 ;;
                --changelog-head) cl_head="$2" offline_opts=1 ;;
            esac
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) wrong "unknown option: $(clean "$1")" ;;
    esac
    shift
done

if (( have_pr )); then
    (( ! have_title )) || wrong "--pr reads the title from GitHub: give --pr or --title, not both"
    (( ! offline_opts )) || wrong "--pr reads the labels, files and CHANGELOG.md from GitHub: --label, --files and --changelog-* go with --title"
    [[ "$pr" =~ ^[0-9]+$ ]] || wrong "--pr needs a pull request number"
elif (( ! have_title )); then
    wrong "give --pr NUMBER, or --title TEXT for an offline check"
fi
if [[ -n "$cl_base" && -z "$cl_head" ]] || [[ -z "$cl_base" && -n "$cl_head" ]]; then
    wrong "--changelog-base and --changelog-head go together"
fi

# --- Read the pull request -----------------------------------------------------------------------

files=()
listed=0 changed=0
base_sha="" head_sha=""
if (( have_pr )); then
    for tool in gh jq; do
        command -v "$tool" >/dev/null || fail "$tool not found"
    done
    pr_json="$(gh api "repos/{owner}/{repo}/pulls/$pr")" || fail "cannot read pull request #$pr"
    # $(...) drops the line breaks at the end: the x after the title keeps them, so the title check sees
    # a title that ends with one, as it does with --title.
    title="$(jq -ej '.title | strings | . + "x"' <<<"$pr_json")" || fail "cannot read the title of pull request #$pr"
    title="${title%x}"
    label_text="$(jq -r '.labels[] | .name | strings' <<<"$pr_json")" || fail "cannot read the labels of pull request #$pr"
    if [[ -n "$label_text" ]]; then
        mapfile -t labels <<<"$label_text"
    fi
    base_sha="$(jq -er '.base.sha | strings' <<<"$pr_json")" || fail "cannot read the base commit of pull request #$pr"
    head_sha="$(jq -er '.head.sha | strings' <<<"$pr_json")" || fail "cannot read the head commit of pull request #$pr"
    changed="$(jq -er '.changed_files | numbers' <<<"$pr_json")" || fail "cannot read the number of changed files of pull request #$pr"
    for sha in "$base_sha" "$head_sha"; do
        [[ "$sha" =~ ^[0-9a-f]{40,64}$ ]] || fail "cannot read pull request #$pr: a commit is not a SHA"
    done
    [[ "$changed" =~ ^[0-9]+$ ]] || fail "cannot read pull request #$pr: changed_files is not a number"
    # Each page is an array, printed one after the other: jq reads them as a stream. A renamed file
    # gives both names. Control characters in a name become ? so one name stays one line.
    files_json="$(gh api --paginate "repos/{owner}/{repo}/pulls/$pr/files?per_page=100")" \
        || fail "cannot read the changed files of pull request #$pr"
    listed="$(jq -s 'map(length) | add // 0' <<<"$files_json")" \
        || fail "cannot read the changed files of pull request #$pr"
    file_text="$(jq -r '.[] | (.filename, (.previous_filename // empty)) | gsub("[[:cntrl:]]"; "?")' <<<"$files_json")" \
        || fail "cannot read the changed files of pull request #$pr"
    if [[ -n "$file_text" ]]; then
        mapfile -t files <<<"$file_text"
    fi
else
    if [[ -n "$files_file" ]]; then
        [[ -f "$files_file" && -r "$files_file" ]] || fail "cannot read $files_file"
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            [[ -n "$line" ]] && files+=("$line")
        done < "$files_file"
    fi
    listed="${#files[@]}" changed="${#files[@]}"
fi

has_label() {   # has_label NAME: true when the pull request has that label
    local l
    for l in "${labels[@]}"; do
        [[ "$l" == "$1" ]] && return 0
    done
    return 1
}

need=()
has_changelog=0
for f in "${files[@]}"; do
    needs_changelog "$f" && need+=("$f")
    [[ "$f" == CHANGELOG.md ]] && has_changelog=1
done
# Offline, the changelog check reads the two CHANGELOG.md copies when it runs (a path needs a line, no
# skip-changelog label) and CHANGELOG.md is among the files: without them it is a wrong option, found
# here, before any result line. GitHub never truncates an offline list, so the check runs only then.
if (( ! have_pr && has_changelog && ${#need[@]} )) && ! has_label skip-changelog && [[ -z "$cl_base" ]]; then
    wrong "this check needs --changelog-base and --changelog-head: CHANGELOG.md is among the changed files"
fi

failed=0
errors=()
check_failed() {   # check_failed MESSAGE: counts a failed check; MESSAGE (the script's own words) goes to ::error
    failed=$((failed + 1))
    errors+=("$1")
}

# --- Title ---------------------------------------------------------------------------------------

shown="$(clean "$title")"
# A line break or a tab would break the title's line in the release notes. Under LC_ALL=C, [[:cntrl:]]
# holds only ASCII control characters: the bytes of a UTF-8 letter or dash never match it.
if [[ $title =~ $TITLE_RE && $title != *[[:cntrl:]]* ]]; then
    printf 'ok: title "%s"\n' "$shown"
else
    hint="$TITLE_HINT"
    [[ $title == *[[:cntrl:]]* ]] && hint="$TITLE_CNTRL_HINT"
    printf 'fail: title "%s": %s\n' "$shown" "$hint"
    check_failed "title: $hint"
fi

# --- Labels --------------------------------------------------------------------------------------

found=""
for l in "${RELEASE_LABELS[@]}"; do
    if has_label "$l"; then
        found="$l"
        break
    fi
done
if [[ -n "$found" ]]; then
    printf 'ok: labels: %s\n' "$found"
else
    printf 'fail: labels: add one of these labels: %s\n' "$(label_list)"
    check_failed "labels: add one of these labels: $(label_list)"
fi

# --- Changelog -----------------------------------------------------------------------------------

truncated=0
if (( listed < changed )); then
    truncated=1
    printf 'note: GitHub lists %d of the %d changed files (3000 at most): the changelog check counts a line as needed\n' \
        "$listed" "$changed"
fi

if (( ${#need[@]} )); then
    what="$(clean "${need[0]}")"
    (( ${#need[@]} == 1 )) || what="$what and $(( ${#need[@]} - 1 )) more"
else
    what="$changed files, more than GitHub lists"
fi

if (( ! ${#need[@]} && ! truncated )); then
    printf 'ok: changelog: not needed\n'
elif has_label skip-changelog; then
    printf 'ok: changelog: skip-changelog label\n'
else
    added=0
    if (( has_changelog )); then
        if (( have_pr )); then
            compare="$(gh api "repos/{owner}/{repo}/compare/$base_sha...$head_sha?per_page=1")" \
                || fail "cannot read the merge base of pull request #$pr"
            merge_base="$(jq -er '.merge_base_commit.sha | strings' <<<"$compare")" \
                || fail "cannot read the merge base of pull request #$pr"
            [[ "$merge_base" =~ ^[0-9a-f]{40,64}$ ]] || fail "cannot read the merge base of pull request #$pr: not a SHA"
            # vnd.github.raw, not raw+json: GitHub answers with the type asked for, and gh parses a +json answer as
            # JSON when it colours its output (a terminal, CLICOLOR_FORCE=1, GH_FORCE_TTY=1), so it failed on '#'.
            base_text="$(gh api -H 'Accept: application/vnd.github.raw' \
                "repos/{owner}/{repo}/contents/CHANGELOG.md?ref=$merge_base")" \
                || fail "cannot read CHANGELOG.md at the merge base $merge_base"
            head_text="$(gh api -H 'Accept: application/vnd.github.raw' \
                "repos/{owner}/{repo}/contents/CHANGELOG.md?ref=$head_sha")" \
                || fail "cannot read CHANGELOG.md at the head $head_sha"
        else
            [[ -f "$cl_base" && -r "$cl_base" ]] || fail "cannot read $cl_base"
            [[ -f "$cl_head" && -r "$cl_head" ]] || fail "cannot read $cl_head"
            base_text="$(cat "$cl_base")" || fail "cannot read $cl_base"
            head_text="$(cat "$cl_head")" || fail "cannot read $cl_head"
        fi
        changelog_added "$base_text" "$head_text" && added=1
    fi
    if (( added )); then
        printf 'ok: changelog: a line under ## [Unreleased]\n'
    else
        printf 'fail: changelog: this pull request changes %s: %s\n' "$what" "$CHANGELOG_HINT"
        check_failed "changelog: $CHANGELOG_HINT"
    fi
fi

# --- Result --------------------------------------------------------------------------------------

if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    for e in "${errors[@]}"; do
        printf '::error title=pr-hygiene::%s\n' "$e"
    done
fi
if (( failed )); then
    printf 'PR hygiene: %d of 3 checks fail\n' "$failed"
    exit 1
fi
printf 'PR hygiene: 3 checks pass\n'
