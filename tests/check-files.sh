#!/usr/bin/env bash
# Runs scripts/check-files.sh, the committed-file guard (issue #40), on this repository first:
# tests/exit-status.sh runs this test, so CI fails when a report, filled config, key or
# CLAUDE.local.md is tracked, or when an IPv4 address is not an example. Then it tests the guard on
# throwaway git repos built in a temp folder: tracked reports, filled configs, keys and
# CLAUDE.local.md fail, the forbidden list stays in step with .gitignore (and lychee.toml skips its
# Markdown names), and an IPv4 address that is not an example fails with its file and line. Last,
# it checks that `scripts/check.sh --only security` runs the guard: OK on a clean repo, FAIL with
# the guard's output on a tracked report or an address that is not an example, and without .git
# SKIP on your machine but FAIL with CI=true.
# The same goes for `--only docs` without yamllint and markdownlint-cli2, which also prints how to
# install them. Neither section downloads a pinned tool when it does not run. `--skip`, which CI
# uses (`--skip docs`), leaves a section out with a SKIP line, with CI=true too.
# No root needed and nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! command -v git >/dev/null 2>&1; then
    printf 'skip: committed-file guard (git not found)\n'
    exit 0
fi

# 0. This repository. A release tarball has no .git: skip then, and never check an outer repository
# the tarball was unpacked in.
top="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null)" || top=""
if [[ -n $top && $top -ef $SCRIPT_DIR ]]; then
    if ! bash "$SCRIPT_DIR/scripts/check-files.sh"; then
        printf 'not ok: check-files on this repository (it reads the staged copy: fix the file and git add it, or git rm --cached a forbidden file)\n'
        git -C "$SCRIPT_DIR" diff --quiet 2>/dev/null || printf 'note: some tracked files have changes that are not staged yet: git add them, then run this again\n'
        exit 1
    fi
    printf 'ok: check-files on this repository\n'
else
    printf 'skip: check-files on this repository (not a git work tree)\n'
fi

# Stop before any path is built if mktemp fails: an empty $tmp would put the test repos in /.
if ! tmp="$(mktemp -d)" || [[ -z $tmp || ! -d $tmp ]]; then
    printf 'not ok: mktemp -d failed, no temporary directory for the test repos\n'
    exit 1
fi
trap 'rm -rf "$tmp"' EXIT

# Keep git away from the user's and the system's settings, and from any outer repository.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CEILING_DIRECTORIES="$tmp"

repo="$tmp/repo"

ip() {   # ip A B C D: prints A.B.C.D, so this file holds no dotted address the guard would flag
    local IFS=.
    printf '%s' "$*"
}

new_repo() {   # a fresh repo holding the guard and the real .gitignore (ls-files and git grep read the index: no commit needed)
    rm -rf "$repo"
    mkdir -p "$repo/scripts"
    cp "$SCRIPT_DIR/scripts/check-files.sh" "$repo/scripts/"
    cp "$SCRIPT_DIR/.gitignore" "$repo/"
    git -C "$repo" -c init.defaultBranch=main init -q
    git -C "$repo" add -- .gitignore scripts/check-files.sh
}

add_file() {   # add_file PATH [CONTENT]: writes PATH in the repo and tracks it, even when .gitignore ignores it
    mkdir -p "$(dirname "$repo/$1")"
    printf '%s\n' "${2-x}" >"$repo/$1"
    git -C "$repo" add -f -- "$1"
}

expect() {   # expect WANT_STATUS LABEL [TEXT [ARG...]]: runs the guard from outside the repo
    local want="$1" label="$2" text="${3-}" status=0
    shift 2
    (( $# > 0 )) && shift
    (cd "$tmp" && bash "$repo/scripts/check-files.sh" "$@") >"$tmp/out" 2>&1 || status=$?
    if [[ $status -ne $want ]] || { [[ -n $text ]] && ! grep -qF -- "$text" "$tmp/out"; }; then
        printf 'not ok: check-files %s (status %s, want %s)\n' "$label" "$status" "$want"
        cat "$tmp/out"
        exit 1
    fi
    printf 'ok: check-files %s\n' "$label"
}

forbidden=(
    CLAUDE.local.md .claude/settings.local.json web-01.conf docs/web-01.conf
    server-audit-web-01-20260101.txt server-audit-web-01-20260101.md server-prep-report-web-01-2026-01-01.md
    server-prep-report-web-01-2026-01-01.json server-prep-report-web-01-2026-01-01.md.bak
    x-report-1.md x-report-1.txt
    audit.md audit.json audit.tsv sub/audit.json .env deploy.pem id.key run.log
    tests/e2e/fixtures/passed/sub/boot.log
)
allowed=(
    server-prep.conf.example extras/telegraf/telegraf.conf.example tests/e2e/fixtures/passed/boot.log
    tests/e2e/ci.cfg CLAUDE.local.md.example tests/e2e-report.sh
)

# 1. A repo with nothing to flag
new_repo
expect 0 'clean repo passes' 'none forbidden, every IPv4 address is an example'

# 2. Every forbidden name, force-added, fails and names the file
for name in "${forbidden[@]}"; do
    new_repo
    add_file "$name"
    expect 1 "flags $name" "check-files: $name: must not be committed"
done
expect 1 'tells how to untrack it' "Untrack it: git rm --cached -- 'tests/e2e/fixtures/passed/sub/boot.log'"

# 3. Names that look close but are allowed
new_repo
for name in "${allowed[@]}"; do add_file "$name"; done
expect 0 'allows the example config, the fixtures and the report scripts' 'none forbidden'

# 4. A forbidden file deleted from the work tree but still in the index
new_repo
add_file web-01.conf
rm -f "$repo/web-01.conf"
expect 1 'flags a deleted file still in the index' 'check-files: web-01.conf: must not be committed (filled config)'

# 5. The forbidden list stays in step with .gitignore
new_repo
for name in "${forbidden[@]}"; do
    if ! git -C "$repo" check-ignore -q --no-index -- "$name"; then
        printf 'not ok: check-files forbids %s but .gitignore does not ignore it\n' "$name"
        exit 1
    fi
done
for name in "${allowed[@]}"; do
    status=0
    git -C "$repo" check-ignore -q --no-index -- "$name" || status=$?
    if [[ $status -ne 1 ]]; then
        printf 'not ok: check-files allows %s but .gitignore ignores it (status %s)\n' "$name" "$status"
        exit 1
    fi
done
printf 'ok: check-files forbidden list in step with .gitignore\n'

# 5b. lychee reads the Markdown through a glob, which does not follow .gitignore: the exclude_path of
# lychee.toml must skip every forbidden Markdown name (a report holds server details, and one written
# with sudo is unreadable), at the root and in a folder, and must not skip the docs.
lychee_skips() {   # lychee_skips PATH: true when an exclude_path pattern of lychee.toml matches PATH
    printf '%s\n' "$1" | grep -qEf "$tmp/lychee-exclude"
}
sed -n "/^exclude_path = \[/,/^\]/s/^ *'\([^']*\)'.*/\1/p" "$SCRIPT_DIR/lychee.toml" >"$tmp/lychee-exclude"
if [[ ! -s $tmp/lychee-exclude ]]; then
    printf 'not ok: no exclude_path pattern read from lychee.toml\n'
    exit 1
fi
for name in "${forbidden[@]}"; do
    [[ $name == *.md ]] || continue
    for path in "$name" "./$name" "docs/$name"; do
        if ! lychee_skips "$path"; then
            printf 'not ok: lychee.toml exclude_path does not skip %s, a gitignored report or private file\n' "$path"
            exit 1
        fi
    done
done
for path in README.md ./CONTRIBUTING.md docs/e2e-tests.md docs/report.md .claude/skills/audit-review/SKILL.md; do
    if lychee_skips "$path"; then
        printf 'not ok: lychee.toml exclude_path skips %s, which lychee must check\n' "$path"
        exit 1
    fi
done
printf 'ok: lychee.toml exclude_path skips every forbidden Markdown name, and only those\n'

# 6. Every allowed form of address, and numbers that are not addresses
new_repo
add_file docs/examples.md "Loopback 127.0.0.1, 127.0.1.1 and 127.0.0.1/8.
Any interface: 0.0.0.0 and 0.0.0.0/0.
Private examples: 10.0.0.0/8, 10.1.2.3 and 192.168.1.50/24.
Documentation: 192.0.2.10, 198.51.100.7, 203.0.113.10 and 203.0.113.0/24.
Tailscale 100.64.0.0/10, MagicDNS 100.100.100.100, Cloudflare 1.1.1.1, Docker 172.16.0.0/12.
Not addresses: 203.0.113.300, 256.1.2.3, 1000.1.1.1 and the versions 1.2.3.4.5, v1.2.3.4.5 and 1.2.3.4.5.6.7.8.
Example host names: app.192.168.1.50.sslip.io, web-01.10.0.0.1.nip.io and abc1.203.0.113.10.sslip.io.
Leading zeros: 010.0.0.1, 192.168.001.050 and 192.168.1.0/024."
expect 0 'allows the example addresses' 'every IPv4 address is an example'

# 7. Addresses that are not examples fail with the file and the line
bad="$(ip 100 64 1 2)"
new_repo
add_file 'docs/my notes.md' "# Notes

Connect to $bad over Tailscale."
expect 1 'flags a single Tailscale address' "check-files: docs/my notes.md:3: $bad is not an example IPv4 address"
for addr in "$(ip 172 16 5 4)" "$(ip 1 1 1 2)" "$(ip 11 0 0 1)" "$(ip 100 101 102 103)" "$(ip 100 64 0 0)/11" "$(ip 1 1 1 1)/0"; do
    new_repo
    add_file docs/a.md "Server: $addr"
    expect 1 "flags $addr" "check-files: docs/a.md:1: $addr is not an example IPv4 address"
done
new_repo
add_file docs/a.md "The server is $bad."
expect 1 'flags an address before a full stop' "docs/a.md:1: $bad is not"
new_repo
add_file docs/a.md "From $bad to $(ip 1 1 1 2)"
expect 1 'flags each address of a line' 'check-files: 2 problem(s)'
# An address inside a host name, like the app URLs of sslip.io and nip.io: the label before it is
# not a version, even when it ends with digits.
for url in "http://x8k4gs0c8w0ksgo4kc4s0w4w.$bad.sslip.io" "https://app.$bad.nip.io/" \
    "http://x8k4gs0c8w0ksgo4kc4s0w40.$bad.sslip.io" "https://web-01.$bad.nip.io" "https://1.$bad.nip.io"; do
    new_repo
    add_file docs/a.md "Open $url to see the app."
    expect 1 "flags the address in $url" "check-files: docs/a.md:1: $bad is not an example IPv4 address"
done

# 8. Only tracked text files are searched
new_repo
printf 'Server: %s\n' "$bad" >"$repo/untracked.md"
printf 'binary\0%s\n' "$bad" >"$repo/data.bin"
printf 'Server: %s\n' "$bad" >"$tmp/outside.md"
ln -s "$tmp/outside.md" "$repo/link.md"
git -C "$repo" add -- data.bin link.md
expect 0 'skips untracked files, binary files and symlinks' 'every IPv4 address is an example'

# 9. The staged copy is what counts: an address staged, then removed from the work tree only
new_repo
add_file docs/a.md "Server: $bad"
printf 'Server: %s\n' "$(ip 203 0 113 10)" >"$repo/docs/a.md"
expect 1 'flags an address that is staged but no longer in the work tree' "check-files: docs/a.md:1: $bad is not"
# ... and the other way round: an address only in the work tree is not part of a commit yet
new_repo
add_file docs/a.md "Server: $(ip 203 0 113 10)"
printf 'Server: %s\n' "$bad" >"$repo/docs/a.md"
expect 0 'reads the staged copy, not the work tree' 'every IPv4 address is an example'

# 10. Outside a git work tree
mkdir -p "$tmp/plain/scripts"
cp "$SCRIPT_DIR/scripts/check-files.sh" "$tmp/plain/scripts/"
status=0
(cd "$tmp" && bash "$tmp/plain/scripts/check-files.sh") >"$tmp/out" 2>&1 || status=$?
if [[ $status -ne 2 ]] || ! grep -qF 'check-files: not a git work tree' "$tmp/out"; then
    printf 'not ok: check-files outside a git work tree (status %s, want 2)\n' "$status"
    cat "$tmp/out"
    exit 1
fi
printf 'ok: check-files outside a git work tree\n'
# ... and a copy with no .git of its own inside another repository: the outer one is not scanned
new_repo
mkdir -p "$repo/vendor/server-prep/scripts"
cp "$SCRIPT_DIR/scripts/check-files.sh" "$repo/vendor/server-prep/scripts/"
add_file docs/a.md "Server: $bad"
status=0
(cd "$tmp" && bash "$repo/vendor/server-prep/scripts/check-files.sh") >"$tmp/out" 2>&1 || status=$?
if [[ $status -ne 2 ]] || ! grep -qF 'is not the top of a git work tree' "$tmp/out"; then
    printf 'not ok: check-files inside another repository (status %s, want 2)\n' "$status"
    cat "$tmp/out"
    exit 1
fi
printf 'ok: check-files inside another repository\n'

# 11. It takes no arguments
new_repo
expect 2 'rejects an argument' 'Usage: scripts/check-files.sh' --help

# 12. scripts/check.sh --only security runs the guard. check.sh cds to its own parent, so it sits
# beside check-files.sh in the test repo. It needs bash 5 and exits 2 on an older bash. CI is set
# on each run: GitHub Actions exports CI=true, and check.sh turns a missing tool or .git into a FAIL then.
section=security   # the section expect_check runs
check_path="$PATH"   # the PATH it runs check.sh with
check_args=()        # when set, the arguments expect_check gives check.sh instead of --only $section
check_desc=""        # and how its lines name them
expect_check() {   # expect_check WANT_STATUS LABEL CI TEXT...: runs check.sh --only $section from outside the repo, with CI=<CI> ("" for your machine)
    local want="$1" label="$2" ci="$3" status=0 text missing="" args=(--only "$section") desc="${check_desc:---only $section}"
    shift 3
    [[ ${#check_args[@]} -eq 0 ]] || args=("${check_args[@]}")
    (cd "$tmp" && PATH="$check_path" CI="$ci" XDG_CACHE_HOME="$tmp/cache" "$BASH" "$repo/scripts/check.sh" "${args[@]}") >"$tmp/out" 2>&1 || status=$?
    for text in "$@"; do
        grep -qF -- "$text" "$tmp/out" || missing+="${missing:+, }$text"
    done
    if [[ $status -ne $want || -n $missing ]]; then
        printf 'not ok: check.sh %s %s (status %s, want %s%s)\n' "$desc" "$label" "$status" "$want" \
            "${missing:+; missing: $missing}"
        cat "$tmp/out"
        exit 1
    fi
    # a section that does not run its checks must never reach a download (ShellCheck, actionlint, lychee)
    if [[ -e $tmp/cache ]]; then
        printf 'not ok: check.sh %s %s created %s (pinned tool download)\n' "$desc" "$label" "$tmp/cache"
        exit 1
    fi
    printf 'ok: check.sh %s %s\n' "$desc" "$label"
}

new_check_repo() {   # new_repo, plus scripts/check.sh
    new_repo
    cp "$SCRIPT_DIR/scripts/check.sh" "$repo/scripts/"
    git -C "$repo" add -- scripts/check.sh
}

if (( BASH_VERSINFO[0] >= 5 )); then
    new_check_repo
    expect_check 0 'passes on a clean repo' '' 'OK    security' 'Summary: 1 OK, 0 FAIL'

    new_check_repo
    add_file server-audit-web-01-20260101.txt
    expect_check 1 'fails on a force-added report' '' 'FAIL  security' \
        'check-files: server-audit-web-01-20260101.txt: must not be committed' 'It reads the staged copy'

    new_check_repo
    add_file docs/a.md "Server: $bad"
    expect_check 1 'fails on an address that is not an example' true 'FAIL  security' \
        "check-files: docs/a.md:1: $bad is not"

    # No .git, as in a release tarball or a CI checkout made without git (the REST tarball of
    # actions/checkout): SKIP on your machine, FAIL in CI, where the guard must never pass unseen.
    rm -rf "$repo"
    mkdir -p "$repo/scripts"
    cp "$SCRIPT_DIR/scripts/check.sh" "$SCRIPT_DIR/scripts/check-files.sh" "$repo/scripts/"
    expect_check 0 'skips without .git on your machine' '' 'SKIP  security' '.git not found' \
        'Summary: 0 OK, 0 FAIL, 1 skipped'
    expect_check 1 'fails without .git with CI=true' true 'FAIL  security' '.git not found (CI needs it)' \
        'Summary: 0 OK, 1 FAIL, 0 skipped (failed: security)'

    # 13. The docs section without yamllint and markdownlint-cli2. PATH holds only the commands
    # check.sh runs before a section, so a yamllint the runner ships is not found: SKIP with how to
    # install both on your machine, FAIL with CI=true, and no ShellCheck, actionlint or lychee download.
    mkdir -p "$tmp/bin"
    for cmd in dirname mktemp rm; do
        ln -s "$(command -v "$cmd")" "$tmp/bin/$cmd"
    done
    section=docs
    check_path="$tmp/bin"
    new_check_repo
    expect_check 0 'skips without yamllint and markdownlint-cli2 on your machine' '' 'SKIP  docs' \
        'needs yamllint markdownlint-cli2 (install them; no CI job runs it yet)' 'yamllint: pipx install yamllint==' \
        'markdownlint-cli2: npm install -g markdownlint-cli2@' 'Summary: 0 OK, 0 FAIL, 1 skipped'
    expect_check 1 'fails without yamllint and markdownlint-cli2 with CI=true' true 'FAIL  docs' \
        'needs yamllint markdownlint-cli2' 'yamllint: pipx install yamllint==' \
        'markdownlint-cli2: npm install -g markdownlint-cli2@' 'Summary: 0 OK, 1 FAIL, 0 skipped (failed: docs)'

    # 14. --skip: the lint job and the release Lint step run `./scripts/check.sh --skip docs`. Each
    # section left out gets a SKIP line, with CI=true too (docs adds that no CI job runs it yet), and
    # a section left out never downloads its pinned tool. Here every section but security is left
    # out. With --only, or with a name that is no section, --skip is a usage error.
    check_path="$PATH"
    new_check_repo
    check_args=()
    check_desc=--skip
    while read -r name _; do
        [[ $name == security ]] || check_args+=(--skip "$name")
    done < <("$BASH" "$repo/scripts/check.sh" --list)
    expect_check 0 'leaves out every section but security, with CI=true' true 'SKIP  syntax' \
        'SKIP  lint' 'left out with --skip' 'left out with --skip (no CI job runs it yet)' 'OK    security' \
        "Summary: 1 OK, 0 FAIL, $(( ${#check_args[@]} / 2 )) skipped"
    check_args=(--only security --skip docs)
    expect_check 2 'rejects --only beside it' '' '--only and --skip cannot be used together'
    check_args=(--skip nope)
    expect_check 2 'rejects a section that does not exist' '' 'Unknown section: nope'
    check_args=()
    check_desc=""
else
    printf 'skip: check.sh --only security, --only docs and --skip (bash %s, check.sh needs 5)\n' "$BASH_VERSION"
fi
