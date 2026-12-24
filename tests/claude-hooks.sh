#!/usr/bin/env bash
# Tests the agent hooks of .claude/hooks (issue #36), as Claude Code and Codex call them: JSON on
# stdin. guard-bash.sh must block each command of BLOCKED below with a one-line reason (exit 2) and
# let each command of ALLOWED through (exit 0): the scheduled routines' own commands (pushes to their
# branch, bot-gh and gh calls, the tests and checks), and text in quotes, heredocs and comments that
# names what is blocked. lint-sh.sh must report ShellCheck's SC2034 and a syntax error after a .sh
# edit (exit 2), lint nothing after a .md edit, never run a cached ShellCheck that fails its pinned
# SHA-256, and let everything through with a warning when jq or ShellCheck is missing.
# Needs jq and git. No root, no network, and nothing on the host changes: the git repositories are
# built in a temp folder.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD="$SCRIPT_DIR/.claude/hooks/guard-bash.sh"
LINT="$SCRIPT_DIR/.claude/hooks/lint-sh.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0

if ! command -v jq >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
    printf 'skip: claude-hooks (jq or git not found)\n'
    exit 0
fi

ok() { printf 'ok: %s\n' "$1"; }
not_ok() { printf 'not ok: %s\n' "$1"; fails=$((fails + 1)); }

# --- Repositories ------------------------------------------------------------
# remote.git: the remote. main: a clone on main. wt: a worktree of it on branch feature, with a
# filled config at its root. tracks: a clone on branch fix whose push target is main.
G=(git -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false -c init.defaultBranch=main)
"${G[@]}" init -q --bare "$tmp/remote.git"
"${G[@]}" init -q "$tmp/main"
touch "$tmp/main/server-prep.conf.example"
mkdir -p "$tmp/main/tests/fixtures/sshd_config.d"
"${G[@]}" -C "$tmp/main" add -A
"${G[@]}" -C "$tmp/main" commit -q -m init
"${G[@]}" -C "$tmp/main" branch -M main
"${G[@]}" -C "$tmp/main" remote add origin "$tmp/remote.git"
"${G[@]}" -C "$tmp/main" push -q origin main 2>/dev/null
"${G[@]}" -C "$tmp/main" worktree add -q -b feature "$tmp/wt" 2>/dev/null
mkdir -p "$tmp/wt/tests"
printf 'TAILSCALE_AUTHKEY=example\n' > "$tmp/wt/client-a.conf"
"${G[@]}" clone -q "$tmp/remote.git" "$tmp/tracks" 2>/dev/null
"${G[@]}" -C "$tmp/tracks" checkout -q -b fix origin/main
"${G[@]}" -C "$tmp/tracks" config push.default upstream
mkdir -p "$tmp/other"
printf 'Port 22\n' > "$tmp/other/00-server-prep.conf"

# --- guard-bash.sh -------------------------------------------------------------

guard() {   # guard CWD COMMAND: runs the guard; sets RC and ERR
    local json
    json="$(jq -cn --arg c "$2" --arg d "$1" '{hook_event_name: "PreToolUse", tool_name: "Bash", cwd: $d, tool_input: {command: $c}}')"
    ERR="$(CLAUDE_PROJECT_DIR="$tmp/wt" "$GUARD" <<<"$json" 2>&1 >/dev/null)"
    RC=$?
}

# One case per line: the folder (main, wt, tracks, other) and the command. <NL> is a newline,
# @T@ the temp folder.
BLOCKED="$(cat <<'EOF'
wt	git push origin main
wt	git push --force-with-lease
wt	git add -f CLAUDE.local.md
wt	sudo ./server-prep.sh
wt	cat client-a.conf
wt	git push origin HEAD:main
wt	git push origin HEAD:refs/heads/main
wt	git push upstream main
wt	git push origin :main
wt	git push origin --delete main
wt	git push -d origin main
wt	git push origin main:main
wt	git push origin 'refs/heads/*:refs/heads/*'
main	git push
main	git push origin
main	git push origin HEAD
main	git push -u origin @
tracks	git push
wt	git -C @T@/main push
wt	cd @T@/main && git push
wt	cd @T@/main && git push origin HEAD
wt	git push --force origin feature
wt	git push -f origin feature
wt	git push -uf origin feature
wt	git push origin +feature
wt	git push origin +HEAD:refs/heads/feature
wt	git push --force-if-includes origin feature
wt	git push --mirror origin
wt	git push --all origin
wt	git push --branches origin
wt	git -c core.quotepath=off push origin main
wt	git push origin main # a comment does not hide it
wt	git status && git push origin main
wt	git add --force secrets.key
wt	git add -Af .
wt	git add -n -f server-audit-web-01.json
wt	cd /tmp && sudo ls
wt	ls | sudo tee /etc/x
wt	(sudo id)
wt	{ sudo id; }
wt	echo "$(sudo id)"
wt	echo `sudo id`
wt	bash -c 'sudo id'
wt	sh -c "cd /tmp && sudo id"
wt	bash -lc 'git push origin main'
wt	eval sudo id
wt	env FOO=1 sudo id
wt	FOO=1 sudo id
wt	timeout 10 sudo id
wt	nohup sudo id &
wt	xargs -n1 sudo rm < /dev/null
wt	/usr/bin/sudo id
wt	sudo-rs id
wt	if true; then sudo id; fi
wt	true || sudo id
wt	command sudo id
wt	exec sudo id
wt	cat ./client-a.conf
wt	cat @T@/wt/client-a.conf
wt	cat "$CLAUDE_PROJECT_DIR/client-a.conf"
wt	cat ${CLAUDE_PROJECT_DIR}/client-a.conf
wt	cat 'client-a.conf'
wt	cat *.conf
wt	cat client-*
wt	less client-a.conf
wt	head -n1 < client-a.conf
wt	grep TOKEN client-a.conf
wt	grep -e TOKEN -- client-a.conf
wt	source client-a.conf
wt	. ./client-a.conf
wt	cp client-a.conf /tmp/x
wt	cd tests && cat ../client-a.conf
wt	[[ -f client-a.conf && -n $X ]] && cat client-a.conf
wt	if [[ -n $X || -z $Y ]]; then sudo id; fi
wt	bash -c 'cat client-a.conf'
wt	X=$(cat client-a.conf)
wt	diff <(cat client-a.conf) server-prep.conf.example
wt	./server-prep.sh --config=client-a.conf --validate
wt	./server-prep.sh --config client-a.conf --validate
wt	gh issue create --title x --body-file client-a.conf
wt	cat /etc/server-prep/server-prep.conf
wt	grep -r PANEL /etc/server-prep
wt	cat /etc/default/telegraf
wt	cat /etc/telegraf/telegraf.d/influxdb.conf
wt	grep -r token /etc/telegraf/telegraf.d/
wt	X=$(cat /etc/default/telegraf)
wt	git commit -m "$(cat <<'EOM'<NL>message<NL>EOM<NL>)" && git push origin main
wt	flock -n /tmp/l sudo id
wt	flock -n /tmp/l git push origin main
wt	flock -w 5 /tmp/l sudo id
wt	flock /tmp/l -c 'sudo id'
wt	taskset -c 0 sudo id
wt	taskset 0x3 sudo id
wt	chrt -f 10 sudo id
wt	xargs -o sudo x < /dev/null
wt	xargs -I {} sudo cp {} /tmp/x < /dev/null
wt	watch -d sudo id
wt	watch -n 5 'sudo id'
wt	watch -x sudo id
wt	timeout -s KILL 5 sudo id
wt	nice -n 10 sudo id
wt	ionice -c3 sudo id
wt	stdbuf -oL sudo id
wt	X=$(cd tests && pwd); cat client-a.conf
wt	X=`cd tests`; cat client-a.conf
wt	(cd tests && ls); cat client-a.conf
wt	diff <(cd tests; ls) client-a.conf
wt	bash -c 'cd tests'; cat client-a.conf
wt	pushd tests; popd; cat client-a.conf
wt	pushd tests && pushd /tmp && popd && popd && cat client-a.conf
wt	popd; cat client-a.conf
wt	cd "$X"; cd @T@/wt; cat client-a.conf
main	X=$(cd @T@/wt && git rev-parse HEAD); git push
main	(cd @T@/wt); git push
EOF
)"

ALLOWED="$(cat <<'EOF'
wt	git push -u origin my-branch
wt	git push -u origin feature
wt	git push
wt	git push origin HEAD
wt	git push origin HEAD:refs/heads/claude/fix-x
wt	git push origin main:my-branch
wt	git push origin v1.2.3
wt	git push --dry-run origin feature
wt	[[ "${HEADREF:?}" != main && "${HEADREF}" != release/* ]] && git -C "${WT:?}" push origin "HEAD:refs/heads/${HEADREF}"
wt	git push origin "HEAD:$BRANCH"
wt	git -C "$MAIN" worktree remove --force "${WT:?}" && git -C "$MAIN" worktree prune
wt	git -C "$MAIN" fetch -q origin && git -C "$MAIN" worktree add -q -b claude/x "$WT" origin/main
wt	git add site/data.json site/data.js
wt	git add -A
wt	git add -u
wt	git add -- -f
wt	git commit --no-edit
wt	git commit -m "$(cat <<'EOM'<NL>fix: never git push origin main, never sudo<NL>cat client-a.conf; git add -f x<NL>EOM<NL>)"
wt	git commit -m 'docs: sudo ./server-prep.sh --dry-run; git push --force is never used'
wt	git checkout "${MAINSHA:?}" -- site/data.json site/data.js
wt	git grep -nE '^(<<<<<<<|>>>>>>>)( |$)'
wt	git diff --name-only --diff-filter=U
wt	git diff -- client-a.conf
wt	git log -p -- '*.conf'
wt	git show HEAD:server-prep.conf.example
wt	git worktree remove --force @T@/old
wt	"$R/bin/bot-gh" pr create -R exceev-consulting/server-prep --base main --title "x: y" --body-file "$R/tmp/body.md" --label enhancement --milestone 'Phase 0: Foundation'
wt	"$R/bin/bot-gh" api -X POST repos/exceev-consulting/server-prep/pulls/12/requested_reviewers -f 'reviewers[]=octocat'
wt	"$R/bin/bot-gh" issue comment 12 -R exceev-consulting/server-prep --body "Run sudo ./server-prep.sh --dry-run first; never git push origin main"
wt	gh pr view 12 -R exceev-consulting/server-prep --json title,body
wt	timeout 900 gh pr checks 12 -R exceev-consulting/server-prep --watch
wt	timeout 540 gh pr checks 12 -R exceev-consulting/server-prep --required --watch
wt	gh api -X PATCH repos/exceev-consulting/server-prep/pulls/12 -f body="sudo ./server-prep.sh"
wt	cat > "$R/tmp/body.md" <<'EOM'<NL>## Test<NL>sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ssh<NL>git push origin main<NL>cat /etc/default/telegraf<NL>EOM
wt	bash tests/exit-status.sh
wt	bash tests/claude-hooks.sh
wt	./scripts/check.sh
wt	./scripts/check.sh --only lint
wt	scripts/check-consistency.sh && scripts/gen-data.sh --check
wt	tests/e2e/run.sh --os debian-13 --only prep-run
wt	bash -n server-prep.sh
wt	./server-prep.sh --help
wt	./server-prep.sh --list-steps
wt	./server-audit.sh --no-network --json audit.json
wt	grep -rn 'server-prep.conf' --include='*.conf' .
wt	grep -rn PANEL --include=*.conf .
wt	grep -rn --include '*.conf' PANEL .
wt	grep -n 00-server-prep.conf server-prep.sh
wt	grep -n client-a.conf server-prep.sh
wt	grep -e client-a.conf -n server-prep.sh
wt	rg -n 'jail.d/zz-server-prep.local|00-server-prep.conf' tests/
wt	grep -c sudo server-prep.sh | head -1
wt	cat tests/fixtures/sshd_config.d/00-server-prep.conf
wt	cat "$tmp/sshd_config.d/00-server-prep.conf"
wt	cat /etc/ssh/sshd_config.d/00-server-prep.conf
wt	cat /etc/resolv.conf
wt	cat /etc/telegraf/telegraf.conf
other	cat 00-server-prep.conf
other	cat *.conf
wt	find . -name '*.conf'
wt	find "$R/locks" -maxdepth 1 -type d -name 'pr-*.lock' -mmin +180
wt	ls *.conf
wt	ls -la /etc/server-prep/
wt	stat /etc/default/telegraf
wt	test -f client-a.conf && echo yes
wt	[ -f client-a.conf ] || echo missing
wt	cat server-prep.conf.example
wt	diff server-prep.conf.example /tmp/x
wt	echo "cat client-a.conf"
wt	printf '%s\n' 'sudo id' 'git push origin main'
wt	echo sudo
wt	# sudo id
wt	command -v sudo
wt	type sudo
wt	which sudo
wt	ssh -p 2222 debian@127.0.0.1 'sudo journalctl -u ssh'
wt	systemctl status ssh
wt	journalctl -u ssh --since today
wt	bash -c 'echo sudo'
wt	jq . .claude/settings.json
wt	cd tests && bash exit-status.sh
wt	FOO=sudo env | grep FOO
wt	sudoku --help
wt	cat <<< "sudo id"
wt	cd "$WT" && cat client-a.conf
wt	for f in sshd_config sshd_config.d/*.conf; do [[ -f $E/$f && ${f##*/} != 00-server-prep.conf ]] || continue; sed -n 1p "$E/$f"; done
wt	if [[ -f x && $y != client-a.conf ]]; then echo ok; fi
wt	[[ $a < $b || ( -n $c ) ]] && echo ok
wt	cd "$S/run" && sed -e 's|^A=.*|A=1|' "$S/wt/server-prep.conf.example" > b.conf; timeout 120 bash "$S/wt/server-prep.sh" --config b.conf --only firewall --dry-run --yes > dry.out 2>&1
wt	V=$(cd @T@/main && git rev-parse HEAD); git push
wt	(cd @T@/main && git log -1); git push
wt	pushd tests && cat client-a.conf
wt	pushd tests; pushd /tmp; popd; cat client-a.conf
wt	flock -n /tmp/l echo hi
wt	flock /tmp/l -c 'echo hi'
wt	watch -n 5 git status
wt	taskset -c 0 ./scripts/check.sh
wt	xargs -0 rm -f < /dev/null
EOF
)"

run_cases() {   # run_cases WANT CASES
    local want="$1" dir cmd label
    while IFS=$'\t' read -r dir cmd; do
        [[ -n $dir ]] || continue
        cmd="${cmd//<NL>/$'\n'}"
        cmd="${cmd//@T@/$tmp}"
        label="${cmd//$'\n'/ \\n }"
        label="${label//$tmp/<tmp>}"
        guard "$tmp/$dir" "$cmd"
        if [[ $want == block ]]; then
            if [[ $RC -eq 2 && $ERR == "guard-bash: blocked: "* && $ERR != *$'\n'* ]]; then
                ok "guard blocks ($dir) $label"
            else
                not_ok "guard should block ($dir) $label: exit $RC, stderr: $ERR"
            fi
        else
            if [[ $RC -eq 0 && -z $ERR ]]; then
                ok "guard allows ($dir) $label"
            else
                not_ok "guard should allow ($dir) $label: exit $RC, stderr: $ERR"
            fi
        fi
    done <<<"$2"
}
run_cases block "$BLOCKED"
run_cases allow "$ALLOWED"

# The reason names the rule.
guard "$tmp/wt" "git push origin main"
[[ $ERR == *"every change goes on a branch and into a PR"* ]] && ok "guard reason for a push to main" ||
    not_ok "guard reason for a push to main: $ERR"
guard "$tmp/wt" "cat client-a.conf"
[[ $ERR == *"$tmp/wt/client-a.conf, a filled server-prep config"* ]] && ok "guard reason names the config" ||
    not_ok "guard reason names the config: $ERR"

# Not JSON, or no command: nothing to check.
out="$("$GUARD" <<<"not json" 2>&1)"; rc=$?
[[ $rc -eq 0 && -z $out ]] && ok "guard lets a non-JSON input through" || not_ok "guard on non-JSON input: exit $rc, $out"
out="$(jq -cn '{tool_name: "Bash", tool_input: {}}' | "$GUARD" 2>&1)"; rc=$?
[[ $rc -eq 0 && -z $out ]] && ok "guard lets an empty command through" || not_ok "guard on an empty command: exit $rc, $out"

# Codex may give the command as a list of words.
out="$(jq -cn --arg d "$tmp/wt" '{tool_name: "Bash", cwd: $d, tool_input: {command: ["bash", "-lc", "sudo id"]}}' | "$GUARD" 2>&1)"; rc=$?
[[ $rc -eq 2 ]] && ok "guard reads a command given as a list of words" || not_ok "guard on a list of words: exit $rc, $out"

# Without jq: the command goes through with a warning. PATH holds links to every tool but jq.
nojq="$tmp/nojq-bin"
mkdir -p "$nojq"
for t in bash sh awk sed git cat tar gzip mktemp rm cp uname sha256sum shasum dirname env; do
    p="$(command -v "$t" 2>/dev/null)" && ln -s "$p" "$nojq/$t"
done
out="$(jq -cn --arg d "$tmp/wt" '{tool_name: "Bash", cwd: $d, tool_input: {command: "sudo id"}}' | PATH="$nojq" "$GUARD" 2>&1)"; rc=$?
[[ $rc -eq 0 && $out == *'"systemMessage":"guard-bash: jq is not installed'* ]] && ok "guard without jq: lets through with a warning" ||
    not_ok "guard without jq: exit $rc, $out"

# --- lint-sh.sh ----------------------------------------------------------------
# lintroot: a checkout with the real scripts/check.sh (for the pinned version and hashes).

root="$tmp/lintroot"
mkdir -p "$root/scripts" "$tmp/elsewhere"
cp "$SCRIPT_DIR/scripts/check.sh" "$root/scripts/check.sh"
touch "$root/server-prep.conf.example"
printf '#!/usr/bin/env bash\nunused=1\necho hi\n' > "$root/bad.sh"
printf '#!/usr/bin/env bash\necho "hi"\n' > "$root/good.sh"
printf '#!/usr/bin/env bash\nif true; then\necho hi\n' > "$root/syntax.sh"
printf '# notes\n' > "$root/notes.md"
cp "$root/syntax.sh" "$tmp/elsewhere/syntax.sh"

lint() {   # lint TOOL FILE [CWD]: runs the lint hook as Claude Code calls it after an edit; sets RC, ERR, OUT
    local json
    json="$(jq -cn --arg t "$1" --arg f "$2" --arg d "${3:-$root}" '{hook_event_name: "PostToolUse", tool_name: $t, cwd: $d, tool_input: {file_path: $f}}')"
    OUT="$("$LINT" <<<"$json" 2>"$tmp/lint-err")"
    RC=$?
    ERR="$(cat "$tmp/lint-err")"
}

lint Edit "$root/notes.md"
[[ $RC -eq 0 && -z $OUT && -z $ERR ]] && ok "lint: a .md edit runs no lint" || not_ok "lint on .md: exit $RC, $OUT $ERR"
lint Write "$root/syntax.sh"
[[ $RC -eq 2 && $ERR == *"bash -n syntax.sh"* ]] && ok "lint: a syntax error exits 2" || not_ok "lint on a syntax error: exit $RC, $ERR"
lint Edit "$tmp/elsewhere/syntax.sh" "$tmp/elsewhere"
[[ $RC -eq 0 && -z $ERR ]] && ok "lint: a .sh file outside a checkout is not linted" || not_ok "lint outside a checkout: exit $RC, $ERR"
lint Edit "syntax.sh"
[[ $RC -eq 2 ]] && ok "lint: a path relative to cwd" || not_ok "lint on a relative path: exit $RC, $ERR"

# Codex's apply_patch: the files are in the patch text.
patch=$'*** Begin Patch\n*** Update File: syntax.sh\n@@\n-x\n+y\n*** Add File: notes.md\n+z\n*** End Patch'
out="$(jq -cn --arg p "$patch" --arg d "$root" '{tool_name: "apply_patch", cwd: $d, tool_input: {command: $p}}' | "$LINT" 2>&1)"; rc=$?
[[ $rc -eq 2 && $out == *"bash -n syntax.sh"* ]] && ok "lint: Codex apply_patch names the files" || not_ok "lint on apply_patch: exit $rc, $out"

# With a ShellCheck (the pinned one on PATH or in check.sh's cache, else any on PATH): SC2034.
sc_version="$(sed -n 's/^SHELLCHECK_VERSION="\([^"]*\)"$/\1/p' "$root/scripts/check.sh")"
lint Edit "$root/bad.sh"
if command -v shellcheck >/dev/null 2>&1 || compgen -G "${XDG_CACHE_HOME:-$HOME/.cache}/server-prep/shellcheck-v$sc_version.*.tar.gz" >/dev/null; then
    [[ $RC -eq 2 && $ERR == *SC2034* && $ERR == *"shellcheck -S warning bad.sh"* ]] && ok "lint: an unused variable gives SC2034" ||
        not_ok "lint on an unused variable: exit $RC, $ERR"
    lint Edit "$root/good.sh"
    [[ $RC -eq 0 && -z $ERR ]] && ok "lint: a clean file passes" || not_ok "lint on a clean file: exit $RC, $ERR"
else
    [[ $RC -eq 0 && $OUT == *"ran bash -n only"* ]] && ok "lint: no ShellCheck here, bash -n only with a hint" ||
        not_ok "lint without ShellCheck: exit $RC, $OUT $ERR"
    printf 'skip: lint SC2034 case (no ShellCheck on PATH or in the cache of scripts/check.sh)\n'
fi

# No ShellCheck anywhere: bash -n only, a hint, exit 0. PATH has no shellcheck, the cache is empty.
nosc="$tmp/nosc-bin"
mkdir -p "$nosc"
for t in bash sh awk sed jq cat tar gzip mktemp rm cp uname sha256sum shasum dirname env; do
    p="$(command -v "$t" 2>/dev/null)" && ln -s "$p" "$nosc/$t"
done
json="$(jq -cn --arg f "$root/bad.sh" --arg d "$root" '{tool_name: "Edit", cwd: $d, tool_input: {file_path: $f}}')"
out="$(PATH="$nosc" XDG_CACHE_HOME="$tmp/empty-cache" "$LINT" <<<"$json" 2>&1)"; rc=$?
[[ $rc -eq 0 && $out == *'"systemMessage":"lint-sh: ran bash -n only: no ShellCheck '"$sc_version"' on PATH'* && $out == *additionalContext* ]] &&
    ok "lint: without ShellCheck, a hint and no block" || not_ok "lint without ShellCheck: exit $rc, $out"

# A cached archive that fails the pinned SHA-256 is never run.
cache="$tmp/bad-cache/server-prep"
key="$(case "$(uname -s)" in Linux) printf linux ;; Darwin) printf darwin ;; *) uname -s ;; esac).$(case "$(uname -m)" in x86_64|amd64) printf x86_64 ;; aarch64|arm64) printf aarch64 ;; *) uname -m ;; esac)"
mkdir -p "$cache" "$tmp/fake/shellcheck-v$sc_version"
printf '#!/bin/sh\ntouch "%s/fake-ran"\n' "$tmp" > "$tmp/fake/shellcheck-v$sc_version/shellcheck"
chmod +x "$tmp/fake/shellcheck-v$sc_version/shellcheck"
tar -czf "$cache/shellcheck-v$sc_version.$key.tar.gz" -C "$tmp/fake" "shellcheck-v$sc_version"
out="$(PATH="$nosc" XDG_CACHE_HOME="$tmp/bad-cache" "$LINT" <<<"$json" 2>&1)"; rc=$?
[[ $rc -eq 0 && $out == *"fails its SHA-256 check"* && ! -e $tmp/fake-ran ]] &&
    ok "lint: a cached ShellCheck that fails its SHA-256 is not run" || not_ok "lint with a bad cache: exit $rc, $out"

# A pinned version that is not a version (another branch's check.sh) never goes into the cache path.
badver="$tmp/badver"
mkdir -p "$badver/scripts"
sed 's/^SHELLCHECK_VERSION=".*"$/SHELLCHECK_VERSION="..\/..\/x"/' "$root/scripts/check.sh" > "$badver/scripts/check.sh"
touch "$badver/server-prep.conf.example"
cp "$root/bad.sh" "$badver/bad.sh"
out="$(jq -cn --arg f "$badver/bad.sh" --arg d "$badver" '{tool_name: "Edit", cwd: $d, tool_input: {file_path: $f}}' |
    PATH="$nosc" XDG_CACHE_HOME="$tmp/bad-cache" "$LINT" 2>&1)"; rc=$?
[[ $rc -eq 0 && $out == *"could not read the pinned ShellCheck version"* ]] &&
    ok "lint: a pinned version that is not a version is not used" || not_ok "lint with a bad version: exit $rc, $out"

# One patch that touches .sh files of two checkouts leaves no temporary folder (the pinned archive is
# unpacked once per checkout). Needs the archive that check.sh caches.
cached="$(compgen -G "${XDG_CACHE_HOME:-$HOME/.cache}/server-prep/shellcheck-v$sc_version.$key.tar.gz" | head -1)"
if [[ -n $cached ]]; then
    root2="$tmp/lintroot2"
    mkdir -p "$root2/scripts" "$tmp/lint-tmp"
    cp "$root/scripts/check.sh" "$root2/scripts/check.sh"
    touch "$root2/server-prep.conf.example"
    cp "$root/good.sh" "$root2/good.sh"
    patch="*** Begin Patch"$'\n'"*** Update File: $root/good.sh"$'\n'"*** Update File: $root2/good.sh"$'\n'"*** End Patch"
    out="$(jq -cn --arg p "$patch" --arg d "$root" '{tool_name: "apply_patch", cwd: $d, tool_input: {command: $p}}' |
        PATH="$nosc" TMPDIR="$tmp/lint-tmp" "$LINT" 2>&1)"; rc=$?
    left="$(find "$tmp/lint-tmp" -mindepth 1 -maxdepth 1 | head -3)"
    [[ $rc -eq 0 && -z $left ]] && ok "lint: two checkouts in one patch leave no temporary folder" ||
        not_ok "lint with two checkouts: exit $rc, left: $left, $out"
else
    printf 'skip: lint temporary folder case (no ShellCheck %s in the cache of scripts/check.sh)\n' "$sc_version"
fi

# Without jq: nothing is linted, with a warning.
out="$(PATH="$nojq" "$LINT" <<<"$json" 2>&1)"; rc=$?
[[ $rc -eq 0 && $out == *'"systemMessage":"lint-sh: jq is not installed'* ]] && ok "lint without jq: a warning, no block" ||
    not_ok "lint without jq: exit $rc, $out"

# --- settings ------------------------------------------------------------------

if jq -e '
    (.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command | test("guard-bash\\.sh")) and
    (.hooks.PostToolUse[] | select(.matcher | test("Edit")) | .hooks[].command | test("lint-sh\\.sh"))' \
        "$SCRIPT_DIR/.claude/settings.json" >/dev/null &&
   jq -e '
    (.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command | test("guard-bash\\.sh")) and
    (.hooks.PostToolUse[] | select(.matcher | test("apply_patch")) | .hooks[].command | test("lint-sh\\.sh"))' \
        "$SCRIPT_DIR/.codex/hooks.json" >/dev/null; then
    ok "settings: .claude/settings.json and .codex/hooks.json run both hooks"
else
    not_ok "settings: .claude/settings.json or .codex/hooks.json does not run both hooks"
fi
for f in "$GUARD" "$LINT"; do
    [[ -x $f ]] && ok "${f#"$SCRIPT_DIR"/} is executable" || not_ok "${f#"$SCRIPT_DIR"/} is not executable"
    # scripts/check.sh (CI's lint) also runs bash -n and ShellCheck on them: this check names the hook that fails.
    bash -n "$f" && ok "${f#"$SCRIPT_DIR"/}: bash -n" || not_ok "${f#"$SCRIPT_DIR"/}: bash -n fails"
done

if [[ $fails -gt 0 ]]; then
    printf 'claude-hooks: %d failed\n' "$fails"
    exit 1
fi
printf 'claude-hooks: all passed\n'
