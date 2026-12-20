#!/usr/bin/env bash
# sync-labels.sh - make the labels on GitHub match .github/labels.yml, their source of truth (issue #24).
#
#   scripts/sync-labels.sh            print what a sync would add or update; changes nothing
#   scripts/sync-labels.sh --apply    add and update those labels on GitHub
#
# A label is added when GitHub has none with its name, and updated when its color or description differs
# there (colors compare ignoring case: GitHub stores them in lower case). Both run
#   gh label create --color <hex> --description "<text>" --force -- "<name>"
# and --apply ends with "N added, M updated". It never deletes a label: one on GitHub that the file does not
# list is only named, and there is no option to delete it (.github/AGENTS.md). GitHub matches label names
# ignoring case, and so does this script: a name whose case differs there is a rename, which it only names,
# with the gh label edit command that does it.
#
# The labels workflow (.github/workflows/labels.yml) runs it without --apply on pull requests and with
# --apply on main. It does not check the file's rules: tests/labels.sh does, so run that first.
#
# Needs gh (logged in, or GH_TOKEN in the environment; GH_REPO names the repository when the current folder
# is not a clone of it), jq and mikefarah yq (both on GitHub-hosted Ubuntu runners). Writes nothing on the
# machine. Exit status: 0 when everything to do was listed (and, with --apply, done), 1 when the file or the
# labels on GitHub cannot be read or a change failed, 2 on a wrong option.
set -uo pipefail

# gh label list returns 30 labels unless told otherwise. When GitHub lists this many, some may be left out:
# the script stops rather than add a label that is there.
LIMIT=200   # the fake gh of tests/labels.sh answers only --limit 200: change it there too
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
file="$ROOT/.github/labels.yml"
apply=0

usage() {
    printf 'Usage: %s [--apply] [--file PATH]\n' "${0##*/}"
    printf '  (no option)   print what a sync would add or update on GitHub; changes nothing\n'
    printf '  --apply       add the missing labels and update the ones that differ (never deletes a label)\n'
    printf '  --file PATH   the labels file (default: .github/labels.yml)\n'
}

fail() {
    printf 'sync-labels: %s\n' "$*" >&2
    exit 1
}

while (( $# )); do
    case "$1" in
        --apply) apply=1 ;;
        --file)
            if (( $# < 2 )); then
                usage >&2
                exit 2
            fi
            file="$2"
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'sync-labels: unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

for tool in gh jq yq; do
    command -v "$tool" >/dev/null || fail "$tool not found"
done
yq --version 2>&1 | grep -q mikefarah || fail "yq is not mikefarah yq (https://github.com/mikefarah/yq)"

[[ -f "$file" ]] || fail "$file not found"
want="$(yq -o=json '.' "$file")" || fail "yq cannot read $file"
want="$(jq -c 'if type == "array" and all(.[]; type == "object"
                   and ([.name, .color, .description] | all(type == "string" and . != "")))
               then . else error("not a list of labels with a name, a color and a description") end' \
        <<<"$want")" || fail "$file: run tests/labels.sh"
have="$(gh label list --limit "$LIMIT" --json name,color,description)" || fail "gh label list failed"
count="$(jq 'length' <<<"$have")" || fail "gh label list did not return JSON"
(( count < LIMIT )) || fail "GitHub lists $count labels, the most this script reads: raise LIMIT in $0"

# One line per label of the file: action, name, color, description, then GitHub's name, color and description.
# Fields are split on the unit separator (0x1f): a tab would merge the empty fields of an added label.
# A description set on GitHub through the API may hold a line break or a 0x1f, which would cut the line:
# they are written as \n, \r and \u001f, so that label shows as an update and the sync repairs it.
plan="$(jq -r --argjson have "$have" '
    ($have | map({key: (.name | ascii_downcase), value: .}) | from_entries) as $on
    | .[]
    | . as $w
    | $on[$w.name | ascii_downcase] as $g
    | if $g == null then ["add", $w.name, $w.color, $w.description, "", "", ""]
      else [(if ($g.color | ascii_downcase) == ($w.color | ascii_downcase) and ($g.description // "") == $w.description
             then "same" else "update" end),
            $w.name, $w.color, $w.description, $g.name, $g.color,
            ($g.description // "" | gsub("\r"; "\\r") | gsub("\n"; "\\n") | gsub("\u001f"; "\\u001f"))]
      end
    | join("\u001f")' <<<"$want")" || fail "cannot compare the file with the labels on GitHub"
extra="$(jq -r --argjson want "$want" '($want | map(.name | ascii_downcase)) as $names
    | .[] | select((.name | ascii_downcase) | IN($names[]) | not) | .name' <<<"$have")" \
    || fail "cannot compare the labels on GitHub with the file"

added=0 updated=0 failed=0
while IFS=$'\x1f' read -r action name color desc gh_name gh_color gh_desc; do
    [[ -n "$action" ]] || continue
    # The sync never renames: gh label create --force keeps GitHub's name and its case.
    if [[ "$action" != add && "$gh_name" != "$name" ]]; then
        printf 'rename by hand: GitHub names "%s" "%s": gh label edit "%s" --name "%s"\n' \
            "$name" "$gh_name" "$gh_name" "$name"
    fi
    case "$action" in
        same) continue ;;
        add) printf 'add: "%s" (color %s, description "%s")\n' "$name" "$color" "$desc" ;;
        update)
            what=""
            [[ "${gh_color,,}" == "${color,,}" ]] || what="color $gh_color -> $color"
            [[ "$gh_desc" == "$desc" ]] || what="${what:+$what; }description \"$gh_desc\" -> \"$desc\""
            printf 'update: "%s": %s\n' "$name" "$what"
            ;;
        *)
            printf 'error: cannot read this line of the plan: %s\n' "$action"
            failed=$((failed + 1))
            continue
            ;;
    esac
    if (( ! apply )); then
        if [[ "$action" == add ]]; then added=$((added + 1)); else updated=$((updated + 1)); fi
        continue
    fi
    # GitHub's own name, so the update reaches that label whatever the case of the file's name.
    target="$name"
    [[ "$action" == update ]] && target="$gh_name"
    # -- ends the options, so a name that starts with - is still read as the name.
    if gh label create --color "$color" --description "$desc" --force -- "$target" >/dev/null; then
        if [[ "$action" == add ]]; then added=$((added + 1)); else updated=$((updated + 1)); fi
    else
        printf 'error: gh label create "%s" failed (see above)\n' "$target"
        failed=$((failed + 1))
    fi
done <<<"$plan"

if [[ -n "$extra" ]]; then
    while IFS= read -r name; do
        printf 'on GitHub only, left as is (the sync never deletes a label): "%s"\n' "$name"
    done <<<"$extra"
fi

if (( ! apply )); then
    printf 'Dry run, nothing changed: %d to add, %d to update\n' "$added" "$updated"
else
    printf '%d added, %d updated\n' "$added" "$updated"
fi
if (( failed )); then
    printf '%d failed\n' "$failed"
    exit 1
fi
