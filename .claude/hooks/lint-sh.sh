#!/usr/bin/env bash
# lint-sh.sh - PostToolUse hook after a file edit (Claude Code: Edit, Write, MultiEdit in
# .claude/settings.json; Codex: apply_patch in .codex/hooks.json). For each edited file that ends in
# .sh and lies in a checkout of this repository (a folder up the path holds scripts/check.sh and
# server-prep.conf.example), it runs `bash -n` and `shellcheck -S warning` on that file alone, as
# CI does. On a finding it exits 2 with the output on stderr, so the agent sees it right away and
# fixes it (the edit is already made). Other files are not linted.
# ShellCheck: the version scripts/check.sh pins, from PATH when it is that version, otherwise the
# release archive check.sh caches in ${XDG_CACHE_HOME:-~/.cache}/server-prep/, checked against the
# SHA-256 that check.sh pins and unpacked into a temporary folder; else any shellcheck on PATH. It
# never downloads anything: with no ShellCheck it runs bash -n alone and prints a hint
# (`./scripts/check.sh --only lint` downloads the pinned one). No jq: nothing is linted, with a
# warning. Test: tests/claude-hooks.sh.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    printf '%s\n' '{"systemMessage":"lint-sh: bash 4 or later is needed, so the edited file was not linted."}'
    exit 0
fi
export LC_ALL=C
if ! command -v jq >/dev/null 2>&1; then
    printf '%s\n' '{"systemMessage":"lint-sh: jq is not installed, so the edited file was not linted (install jq)."}'
    exit 0
fi

WORK=""
trap '[[ -n $WORK ]] && rm -rf "$WORK"' EXIT

checkout_root() {   # checkout_root FILE: prints the checkout of this repository that holds FILE
    local d="${1%/*}"
    while [[ -n $d ]]; do
        if [[ -f $d/scripts/check.sh && -f $d/server-prep.conf.example ]]; then
            printf '%s\n' "$d"
            return 0
        fi
        d="${d%/*}"
    done
    return 1
}

platform() {   # the key of check.sh's pinned hashes (same as its platform())
    local os arch
    case "$(uname -s)" in
        Linux) os=linux ;;
        Darwin) os=darwin ;;
        *) os="$(uname -s)" ;;
    esac
    case "$(uname -m)" in
        x86_64|amd64) arch=x86_64 ;;
        aarch64|arm64) arch=aarch64 ;;
        *) arch="$(uname -m)" ;;
    esac
    printf '%s.%s\n' "$os" "$arch"
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{ print $1 }'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{ print $1 }'
    fi
}

# find_shellcheck ROOT: sets SHELLCHECK (empty when there is none) and SC_NOTE (why the pinned one
# was not used, or empty).
find_shellcheck() {
    local check="$1/scripts/check.sh" v key want archive path_v got
    SHELLCHECK=""
    SC_NOTE=""
    v="$(sed -n 's/^SHELLCHECK_VERSION="\([^"]*\)"$/\1/p' "$check")"
    # the check.sh of the edited file's checkout, maybe another branch's: a version goes into a path
    [[ $v =~ ^[0-9]+(\.[0-9]+)*$ ]] || v=""
    key="$(platform)"
    want="$(awk -v k="[$key]=\"" '
        /^declare -A SHELLCHECK_SHA256=\(/ { on = 1; next }
        on && /^\)/ { exit }
        on && index($0, k) { s = substr($0, index($0, k) + length(k)); sub(/".*/, "", s); print s; exit }' "$check")"
    if command -v shellcheck >/dev/null 2>&1; then
        path_v="$(shellcheck --version 2>/dev/null | sed -n 's/^version: //p')"
        if [[ -n $v && $path_v == "$v" ]]; then
            SHELLCHECK="$(command -v shellcheck)"
            return 0
        fi
    fi
    archive="${XDG_CACHE_HOME:-$HOME/.cache}/server-prep/shellcheck-v$v.$key.tar.gz"
    if [[ -n $v && -n $want && -f $archive ]]; then
        [[ -n $WORK ]] && rm -rf "$WORK"   # the ShellCheck of another checkout (one patch, two checkouts)
        if WORK="$(mktemp -d "${TMPDIR:-/tmp}/lint-sh.XXXXXX" 2>/dev/null)" &&
                cp "$archive" "$WORK/archive.tar.gz" 2>/dev/null; then
            got="$(sha256_of "$WORK/archive.tar.gz")"
            if [[ $got != "$want" ]]; then
                SC_NOTE="the cached $archive fails its SHA-256 check (delete it, then ./scripts/check.sh --only lint downloads it again)"
            elif tar -xzf "$WORK/archive.tar.gz" -C "$WORK" "shellcheck-v$v/shellcheck" 2>/dev/null; then
                SHELLCHECK="$WORK/shellcheck-v$v/shellcheck"
                return 0
            else
                SC_NOTE="could not unpack $archive"
            fi
        else
            SC_NOTE="could not copy $archive to a temporary folder (is ${TMPDIR:-/tmp} full?)"
        fi
    elif [[ -n $v ]]; then
        SC_NOTE="no ShellCheck $v on PATH or in the cache of scripts/check.sh (./scripts/check.sh --only lint downloads it once)"
    else
        SC_NOTE="could not read the pinned ShellCheck version in $check"
    fi
    if [[ -n $path_v ]]; then   # another version: better than nothing, but CI may disagree
        SHELLCHECK="$(command -v shellcheck)"
        SC_NOTE="$SC_NOTE; used shellcheck $path_v from PATH instead"
    fi
}

hint() {   # hint TEXT: exit 0 with TEXT for the user and the agent
    jq -cn --arg t "lint-sh: $1" \
        '{systemMessage: $t, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $t}}'
}

input="$(cat)"
cwd="$(jq -r '.cwd // empty | tostring' <<<"$input" 2>/dev/null)"
[[ $cwd == /* ]] || cwd="$PWD"
# Claude Code gives tool_input.file_path; Codex's apply_patch gives the patch in tool_input.command,
# with one "*** Add File: PATH", "*** Update File: PATH" or "*** Move to: PATH" line per file.
files=()
while IFS= read -r f; do
    [[ -n $f ]] && files+=("$f")
done < <(jq -r '
    if .tool_name == "apply_patch" then
        (.tool_input.command // .tool_input.patch // "" | tostring | split("\n")[]
         | select(test("^\\*\\*\\* (Add File|Update File|Move to): "))
         | sub("^\\*\\*\\* (Add File|Update File|Move to): "; ""))
    else
        (.tool_input.file_path // empty | tostring)
    end' <<<"$input" 2>/dev/null)

failed=0
notes=()
report=""
for f in "${files[@]}"; do
    [[ $f == *.sh ]] || continue
    [[ $f == /* ]] || f="$cwd/$f"
    [[ -f $f ]] || continue
    root="$(checkout_root "$f")" || continue
    rel="${f#"$root"/}"
    out="$(bash -n "$f" 2>&1)" || { failed=1; report+="bash -n $rel:"$'\n'"$out"$'\n'; }
    [[ -n ${SC_ROOT:-} && $SC_ROOT == "$root" ]] || { find_shellcheck "$root"; SC_ROOT="$root"; }
    if [[ -n $SHELLCHECK ]]; then
        out="$(cd "$root" && "$SHELLCHECK" -S warning "$rel" 2>&1)" ||
            { failed=1; report+="shellcheck -S warning $rel ($("$SHELLCHECK" --version 2>/dev/null | sed -n 's/^version: /ShellCheck /p')):"$'\n'"$out"$'\n'; }
    fi
    [[ -n $SC_NOTE && " ${notes[*]} " != *" $SC_NOTE "* ]] && notes+=("$SC_NOTE")
done

if [[ $failed == 1 ]]; then
    {
        printf 'lint-sh: fix these now (CI fails on them):\n%s' "$report"
        [[ ${#notes[@]} -gt 0 ]] && printf 'lint-sh: %s\n' "${notes[@]}"
    } >&2
    exit 2
fi
if [[ ${#notes[@]} -gt 0 ]]; then
    if [[ -z $SHELLCHECK ]]; then
        hint "ran bash -n only: ${notes[*]}."
    else
        hint "${notes[*]}."
    fi
fi
exit 0
