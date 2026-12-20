#!/usr/bin/env bash
# guard-bash.sh - PreToolUse hook on Bash (Claude Code: .claude/settings.json, Codex: .codex/hooks.json).
# It reads the hook's JSON on stdin and blocks the command (exit 2, one line on stderr: the agent
# sees it) when it would:
#   - push to main: `git push origin main`, `HEAD:main`, `:main`, `--delete main`, `git push origin HEAD`
#     or a plain `git push` while on main (or a branch whose push target is main), `--all`, `--mirror`;
#   - force-push: --force, -f, --force-with-lease, --force-if-includes, a +refspec;
#   - force a gitignored file in: `git add -f` / `--force` (CLAUDE.local.md, a filled config, a key);
#   - run sudo;
#   - read a filled config or a Telegraf secret file (see protected_path for the rule).
# It reads the command as Bash runs it on this machine: text in quotes, heredocs, here-strings and
# comments is data, not a command, so a commit message or a PR body may name all of the above. The
# commands of `bash -c`, `sh -c`, `eval`, `$(...)`, backticks, `<(...)`, pipelines and wrappers
# (timeout, xargs, flock, watch...) are checked, and a cd inside a subshell stays there; a
# command sent to another machine (`ssh host '...'`) or run by a script is not. A branch, folder or
# file given through a variable cannot be checked, and goes through. It is a guardrail against
# mistakes, not a security boundary.
# No jq, or bash older than 4: the command goes through with a warning. Any other failure of this
# script lets the command through too: only a rule above blocks it. Test: tests/claude-hooks.sh.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    printf '%s\n' '{"systemMessage":"guard-bash: bash 4 or later is needed, so this command was not checked (install a newer bash)."}'
    exit 0
fi
export LC_ALL=C
if ! command -v jq >/dev/null 2>&1; then
    printf '%s\n' '{"systemMessage":"guard-bash: jq is not installed, so this command was not checked (install jq)."}'
    exit 0
fi

# The lexer: prints one line per simple command, its words separated by \037, each word led by its
# kind: w (a word), g (a word with an unquoted glob character), < (the file of an input redirection),
# > (an output redirection), h (a here-string), x (an fd duplication). Quotes are removed, a newline
# inside a word becomes \035, and a command substitution leaves "$()" in its word. A line "\036("
# comes before the commands of a subshell, $(...), backticks or <(...), and a line "\036)" after them.
read -r -d '' LEXER <<'AWK'
BEGIN { US = sprintf("%c", 31); GS = sprintf("%c", 29); MK = sprintf("%c", 30) }
{ src = (NR == 1) ? $0 : src "\n" $0 }
END { lex(src) }
function add(str, quoted) {
    gsub(/\n/, GS, str)
    word = word str; started = 1
    if (quoted) wq = 1
}
# cmdpos: the next word is in command position (after keywords such as if). dbr: inside [[ ... ]],
# where && || < > ( ) are part of the test, not separators or redirections.
function flush_word(   kind) {
    if (!started) return
    if (pend == "d") { nhd++; hd[nhd] = word; hdash[nhd] = pdash }
    else {
        kind = (pend != "") ? pend : (glob ? "g" : "w")
        cmd = (cmd == "") ? kind word : cmd US kind word
        if (pend == "" && !wq) {
            if (cmdpos && word == "[[") dbr = 1
            else if (dbr && word == "]]") dbr = 0
        }
        if (pend == "") cmdpos = cmdpos && !wq && (word == "if" || word == "then" || word == "elif" || word == "else" || word == "while" || word == "until" || word == "do" || word == "!" || word == "{" || word == "time")
    }
    pend = ""; word = ""; started = 0; glob = 0; wq = 0
}
function flush_cmd() {
    flush_word()
    pend = ""
    if (cmd != "") print cmd
    cmd = ""; cmdpos = 1; dbr = 0
}
function push(type, ret) {
    print MK "("
    depth++
    s_cmd[depth] = cmd; s_word[depth] = word; s_started[depth] = started; s_glob[depth] = glob
    s_wq[depth] = wq; s_pend[depth] = pend; s_type[depth] = type; s_ret[depth] = ret
    s_cmdpos[depth] = cmdpos; s_dbr[depth] = dbr
    paren[depth] = 0
    cmd = ""; word = ""; started = 0; glob = 0; wq = 0; pend = ""; cmdpos = 1; dbr = 0
}
function pop() {
    flush_cmd()
    for (; paren[depth] > 0; paren[depth]--) print MK ")"
    print MK ")"
    cmd = s_cmd[depth]; word = s_word[depth]; started = s_started[depth]; glob = s_glob[depth]
    wq = s_wq[depth]; pend = s_pend[depth]; mode = s_ret[depth]
    cmdpos = s_cmdpos[depth]; dbr = s_dbr[depth]
    depth--
    word = word "$()"; started = 1
}
function skip_heredocs(s, n,    k, j, line, rest) {
    for (k = 1; k <= nhd; k++) {
        while (pos <= n) {
            rest = substr(s, pos)
            j = index(rest, "\n")
            if (j) { line = substr(rest, 1, j - 1); pos += j } else { line = rest; pos = n + 1 }
            if (hdash[k]) sub(/^\t+/, "", line)
            if (line == hd[k]) break
        }
    }
    nhd = 0
}
function braces(s, n,    lvl, c, start) {
    start = pos; lvl = 0
    while (pos <= n) {
        c = substr(s, pos, 1); pos++
        if (c == "{") lvl++
        else if (c == "}" && --lvl == 0) break
    }
    add(substr(s, start, pos - start), 0)
}
function ansi(s, n,    start, c) {
    pos += 2; start = pos
    while (pos <= n) {
        c = substr(s, pos, 1)
        if (c == "\\") { pos += 2; continue }
        if (c == "'") break
        pos++
    }
    add(substr(s, start, pos - start), 1); pos++
}
function redir(s, n, c, c2,    c3) {
    if (started && !wq && word ~ /^[0-9]+$/) { word = ""; started = 0; glob = 0 }
    else flush_word()
    c3 = substr(s, pos + 2, 1)
    if (c == "<") {
        if (c2 == "<" && c3 == "<") { pend = "h"; pos += 3 }
        else if (c2 == "<") { pos += 2; pdash = 0; if (substr(s, pos, 1) == "-") { pdash = 1; pos++ }; pend = "d" }
        else if (c2 == "(") { push("(", "N"); pos += 2 }
        else if (c2 == "&") { pend = "x"; pos += 2 }
        else if (c2 == ">") { pend = "<"; pos += 2 }
        else { pend = "<"; pos++ }
    } else {
        if (c2 == "(") { push("(", "N"); pos += 2 }
        else if (c2 == ">" || c2 == "|" || c2 == "&") { pend = ">"; pos += 2 }
        else { pend = ">"; pos++ }
    }
}
function lex(s,    n, c, c2, j, lvl) {
    n = length(s); pos = 1; mode = "N"; depth = 0; paren[0] = 0; nhd = 0
    cmd = ""; word = ""; started = 0; glob = 0; wq = 0; pend = ""; cmdpos = 1; dbr = 0
    while (pos <= n) {
        c = substr(s, pos, 1); c2 = substr(s, pos + 1, 1)
        if (mode == "D") {
            if (c == "\"") { mode = "N"; pos++ }
            else if (c == "\\") {
                if (c2 == "\n") pos += 2
                else if (c2 == "$" || c2 == "`" || c2 == "\"" || c2 == "\\") { add(c2, 1); pos += 2 }
                else { add(c, 1); pos++ }
            }
            else if (c == "$" && c2 == "(") { push("(", "D"); mode = "N"; pos += 2 }
            else if (c == "$" && c2 == "{") braces(s, n)
            else if (c == "`") { push("`", "D"); mode = "N"; pos++ }
            else { add(c, 1); pos++ }
            continue
        }
        if (c == "\\") {
            if (c2 != "\n" && pos < n) add(c2, 1)
            pos += 2
        }
        else if (c == "'") {
            j = index(substr(s, pos + 1), "'")
            if (j) { add(substr(s, pos + 1, j - 1), 1); pos += j + 1 }
            else { add(substr(s, pos + 1), 1); pos = n + 1 }
        }
        else if (c == "$" && c2 == "'") ansi(s, n)
        else if (c == "\"") { started = 1; wq = 1; mode = "D"; pos++ }
        else if (c == "$" && c2 == "(") { push("(", "N"); pos += 2 }
        else if (c == "$" && c2 == "{") braces(s, n)
        else if (c == "`") {
            if (depth > 0 && s_type[depth] == "`") pop()
            else push("`", "N")
            pos++
        }
        else if (c == "#" && !started) {
            j = index(substr(s, pos), "\n")
            pos = j ? pos + j - 1 : n + 1
        }
        else if (c == " " || c == "\t") { flush_word(); pos++ }
        else if (c == "\n") { flush_cmd(); pos++; if (nhd) skip_heredocs(s, n) }
        else if (dbr && index("&|<>()", c)) { add(c, 0); pos++ }
        else if (c == ";" || c == "|") { flush_cmd(); pos++ }
        else if (c == "&") {
            if (c2 == ">") { flush_word(); pos += 2; if (substr(s, pos, 1) == ">") pos++; pend = ">" }
            else { flush_cmd(); pos++ }
        }
        else if (c == "(") {
            if (started && word ~ /=$/) {   # an array assignment: a=(x y)
                lvl = 0
                for (j = pos; j <= n; j++) {
                    c = substr(s, j, 1)
                    if (c == "(") lvl++
                    else if (c == ")" && --lvl == 0) break
                }
                add(substr(s, pos, j - pos + 1), 1); pos = j + 1
            }
            else { flush_cmd(); paren[depth]++; print MK "("; pos++ }
        }
        else if (c == ")") {
            if (paren[depth] > 0) { flush_cmd(); paren[depth]--; print MK ")" }
            else if (depth > 0 && s_type[depth] == "(") pop()
            else flush_cmd()
            pos++
        }
        else if (c == "<" || c == ">") redir(s, n, c, c2)
        else { if (c == "*" || c == "?" || c == "[") glob = 1; add(c, 0); pos++ }
    }
    while (depth > 0) pop()
    flush_cmd()
}
AWK

MAIN_BRANCH=main
US=$'\037'
GS=$'\035'
RS=$'\036'   # the lexer's line "\036(" opens a subshell or substitution, "\036)" closes it
FS=$'\034'
PUSHED=""    # the pushd stack: entries "<DIR_KNOWN><DIR>" joined by FS, the top first

dir_pop() {   # dir_pop: the folder goes back to the top of the pushd stack, which loses it
    local top="${PUSHED%%"$FS"*}"
    if [[ $PUSHED == *"$FS"* ]]; then PUSHED="${PUSHED#*"$FS"}"; else PUSHED=""; fi
    DIR_KNOWN="${top:0:1}"; DIR="${top:1}"
}

block() {   # block REASON: the verdict, read by the caller of analyse
    printf 'BLOCK:%s\n' "$1"
    exit 0
}

# --- Paths -------------------------------------------------------------------

norm_path() {   # norm_path PATH BASE: sets NORM to PATH made absolute under BASE, . and .. resolved by name
    local p="$1" part out=() parts
    [[ $p == /* ]] || p="$2/$p"
    IFS=/ read -r -a parts <<<"$p"
    for part in "${parts[@]}"; do
        case $part in
            ''|.) ;;
            ..) [[ ${#out[@]} -gt 0 ]] && unset "out[$((${#out[@]} - 1))]" ;;
            *) out+=("$part") ;;
        esac
    done
    NORM="/$(IFS=/; printf '%s' "${out[*]}")"
}

expand_word() {   # expand_word WORD: sets EXP to WORD with ~, $HOME, $PWD and $CLAUDE_PROJECT_DIR expanded; 1 when it holds another expansion
    local w="$1" name value
    case $w in
        \~) w="$HOME" ;;
        \~/*) w="$HOME/${w#\~/}" ;;
    esac
    for name in CLAUDE_PROJECT_DIR HOME PWD; do
        case $name in
            PWD) [[ $DIR_KNOWN == 1 ]] || continue; value="$DIR" ;;
            *) value="${!name:-}"; [[ -n $value ]] || continue ;;
        esac
        while [[ $w == *"\${$name}"* ]]; do w="${w%%"\${$name}"*}$value${w#*"\${$name}"}"; done
        while [[ $w =~ \$$name([^A-Za-z0-9_]|$) ]]; do w="${w%%"\$$name"*}$value${w#*"\$$name"}"; done
    done
    [[ $w == *'$'* || $w == *'`'* ]] && return 1
    EXP="$w"
}

# protected_path PATH: 0 when PATH (absolute, normalized) is a file the agents must never read:
#   - a *.conf file in a folder that holds server-prep.conf.example: a filled config at the root of
#     a checkout of this repository (a worktree too), such as client-a.conf;
#   - /etc/server-prep itself or a *.conf file in it (the saved answers);
#   - /etc/default/telegraf, /etc/telegraf/telegraf.d and the files in it (the Telegraf secrets).
# Other .conf files (an sshd drop-in in a test fixture, /etc/ssh/sshd_config.d/00-server-prep.conf)
# are not protected.
protected_path() {
    local p="$1"
    case $p in
        /etc/default/telegraf|/etc/telegraf/telegraf.d|/etc/telegraf/telegraf.d/*|/etc/server-prep|/etc/server-prep/*.conf)
            return 0 ;;
        *.conf) [[ -f ${p%/*}/server-prep.conf.example ]] ;;
        *) return 1 ;;
    esac
}

why_protected() {   # why_protected PATH: the reason for a protected path
    case $1 in
        /etc/default/telegraf|/etc/telegraf/telegraf.d*)
            printf 'reads %s, a Telegraf secret file (InfluxDB token): ask the operator for the one line you need, without its secret value (AGENTS.md, Safety rules).' "$1" ;;
        *)
            printf 'reads %s, a filled server-prep config that can hold keys and tokens: ask the operator for the one line you need, without any secret value (AGENTS.md, Safety rules).' "$1" ;;
    esac
}

# check_file WORD KIND: blocks when WORD names a protected file. KIND g: an unquoted glob, checked
# through the files it matches in the command's folder. A quoted glob (find -name '*.conf', grep
# --include='*.conf') is a pattern for the command, not a file, and so is a word with a variable.
check_file() {
    local word="$1" kind="$2" m
    [[ -n $word ]] || return 0
    expand_word "$word" || return 0
    word="$EXP"
    if [[ $kind == g ]]; then
        if [[ $word != /* ]]; then
            [[ $DIR_KNOWN == 1 ]] || return 0
            word="$DIR/$word"
        fi
        # a glob can match thousands of files: grep keeps the names protected_path may accept
        while IFS= read -r m; do
            norm_path "$m" /
            protected_path "$NORM" && block "$(why_protected "$NORM")"
        done < <(compgen -G "$word" 2>/dev/null |
                 grep -E '(\.conf|/etc/default/telegraf|/etc/telegraf/telegraf\.d(/.*)?|/etc/server-prep)$')
        return 0
    fi
    [[ $word == *[\*\?\[]* ]] && return 0
    # a relative path after cd "$VAR": the folder is unknown, so is the file
    [[ $word == /* || $DIR_KNOWN == 1 ]] || return 0
    norm_path "$word" "$DIR"
    protected_path "$NORM" && block "$(why_protected "$NORM")"
    return 0
}

# --- Commands ----------------------------------------------------------------

# Commands whose arguments are names, not files they read: their words are not checked as files.
# ssh: the remote command runs on another machine.
NAME_ONLY=" git ls echo printf find test [ [[ cd pushd popd mkdir rmdir rm touch chmod chown chgrp stat realpath readlink dirname basename file du df type which whereis hash command true false : case for select export local declare typeset readonly unset ssh "
# grep-like commands: the first word that is not an option is the pattern (not a file), unless -e
# or -f gives it. GREP_ARG_SHORT/LONG: their options that take the next word as their value.
declare -A GREP_ARG_SHORT=([grep]=efmABCdD [egrep]=efmABCdD [fgrep]=efmABCdD [zgrep]=efmABCdD [rg]=efgtTmABCjMEr [ag]=GgABCm [ack]=ABCmg)
GREP_ARG_LONG=" --regexp --file --max-count --after-context --before-context --context --devices --directories --binary-files --label --include --exclude --exclude-dir --exclude-from --glob --iglob --type --type-not --type-add --replace --max-depth --encoding --max-columns --threads --sort --sortr --pre --pre-glob --ignore-file --max-filesize --engine --file-search-regex --ignore --depth "

current_branch() {   # current_branch DIR: prints the branch checked out in DIR, nothing when detached or unknown
    git -C "$1" symbolic-ref --short -q HEAD 2>/dev/null
}

git_push() {   # git_push GITDIR KNOWN ARGS...: the push rules
    local gdir="$1" known="$2" w j c rest dst src branch target
    shift 2
    local -a pos=() a=("$@")
    local force="" all="" del=0 opts=1 n=$#
    for ((j = 0; j < n; j++)); do
        w="${a[j]}"
        if [[ $opts == 1 ]]; then
            case $w in
                --) opts=0; continue ;;
                --force|--force-with-lease|--force-with-lease=*|--force-if-includes) force="$w"; continue ;;
                --mirror|--all|--branches) all="$w"; continue ;;
                --delete) del=1; continue ;;
                --repo|--receive-pack|--exec|--push-option|--recurse-submodules) ((j++)); continue ;;
                --*) continue ;;
                -?*)
                    rest="${w#-}"
                    while [[ -n $rest ]]; do
                        c="${rest:0:1}"; rest="${rest:1}"
                        case $c in
                            f) force="-f" ;;
                            d) del=1 ;;
                            o) [[ -z $rest ]] && ((j++)); break ;;
                        esac
                    done
                    continue ;;
            esac
        fi
        pos+=("$w")
    done
    [[ -n $force ]] && block "force push ($force): never force-push; add a commit and push again."
    [[ -n $all ]] && block "git push $all also pushes main: push your branch alone (git push -u origin <branch>)."
    if [[ ${#pos[@]} -le 1 ]]; then   # no refspec: the current branch goes to its push target
        [[ $known == 1 ]] || return 0
        branch="$(current_branch "$gdir")"
        [[ $branch == "$MAIN_BRANCH" ]] && block "git push while on $MAIN_BRANCH: every change goes on a branch and into a PR (git push -u origin <branch>)."
        target="$(git -C "$gdir" rev-parse --abbrev-ref --symbolic-full-name '@{push}' 2>/dev/null)"
        [[ $target == */"$MAIN_BRANCH" ]] && block "git push from $branch goes to $target: push to a branch of its own (git push -u origin HEAD:<branch>)."
        return 0
    fi
    for w in "${pos[@]:1}"; do
        [[ $w == +* ]] && block "force push (+$w): never force-push; add a commit and push again."
        if [[ $del == 1 ]]; then
            dst="$w"
        elif [[ $w == *:* ]]; then
            src="${w%%:*}"; dst="${w#*:}"
        else
            src="$w"; dst="$w"
            if [[ $src == HEAD || $src == @ ]]; then
                [[ $known == 1 ]] || continue
                dst="$(current_branch "$gdir")"
            fi
        fi
        [[ $dst == *'$'* || $dst == *'`'* ]] && continue   # a variable: cannot tell
        dst="${dst#refs/heads/}"
        [[ $dst == "$MAIN_BRANCH" ]] && block "git push to $MAIN_BRANCH ($w): every change goes on a branch and into a PR (git push -u origin <branch>)."
        [[ $dst == *\** ]] && block "git push with a pattern ($w) can push $MAIN_BRANCH: push your branch alone."
    done
    return 0
}

git_add() {   # git_add ARGS...: blocks -f / --force before --
    local w
    for w in "$@"; do
        case $w in
            --) return 0 ;;
            --force) block "git add $w: a gitignored file (CLAUDE.local.md, a filled config, a report, a key) never goes into git; leave it untracked." ;;
            --*) ;;
            -*f*) block "git add $w: a gitignored file (CLAUDE.local.md, a filled config, a report, a key) never goes into git; leave it untracked." ;;
        esac
    done
    return 0
}

git_rules() {   # git_rules ARGS...: the arguments of git
    local -a a=("$@")
    local n=$# i=0 gdir="$DIR" known="$DIR_KNOWN" w
    while ((i < n)); do
        w="${a[i]}"
        case $w in
            -C)
                w="${a[i + 1]:-}"
                if [[ $known == 1 ]] && expand_word "$w"; then norm_path "$EXP" "$gdir"; gdir="$NORM"; else known=0; fi
                ((i += 2)) ;;
            -c|--git-dir|--work-tree|--namespace|--config-env|--super-prefix) ((i += 2)) ;;
            -*) ((i++)) ;;
            *) break ;;
        esac
    done
    w="${a[i]:-}"
    ((i++))
    case $w in
        push) git_push "$gdir" "$known" "${a[@]:i}" ;;
        add|stage) git_add "${a[@]:i}" ;;
    esac
    return 0
}

# shell_c ARGS...: prints the script of `bash -c SCRIPT` (the first word that is not an option, when
# an option holds c); returns 1 when there is no -c.
shell_c() {
    local w has_c=0 skip=0
    for w in "$@"; do
        if [[ $skip == 1 ]]; then skip=0; continue; fi
        case $w in
            --rcfile|--init-file|-o|+o) skip=1 ;;
            --) ;;
            --*) ;;
            -*|+*) [[ $w == *c* ]] && has_c=1 ;;
            *) [[ $has_c == 1 ]] || return 1; printf '%s' "$w"; return 0 ;;
        esac
    done
    return 1
}

# check_command LINE DEPTH: the rules for one simple command from the lexer.
check_command() {
    local line="$1" depth="$2" t kind word name i=0 n j c rest
    local -a toks=() words=() kinds=()
    IFS="$US" read -r -a toks <<<"$line"
    for t in "${toks[@]}"; do
        kind="${t:0:1}"
        word="${t:1}"
        word="${word//$GS/$'\n'}"
        case $kind in
            '<') check_file "$word" w ;;
            w|g) words+=("$word"); kinds+=("$kind") ;;
        esac
    done
    n=${#words[@]}
    # skip assignments, keywords and the commands that run the next word as a command
    while ((i < n)); do
        word="${words[i]}"
        if [[ $word =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]]; then ((i++)); continue; fi
        case $word in
            '!'|'{'|'}'|'if'|'then'|'else'|'elif'|'do'|'while'|'until'|'fi'|'done'|'esac'|nohup|setsid|builtin) ((i++)) ;;
            time) ((i++)); [[ ${words[i]:-} == -p ]] && ((i++)) ;;
            command)
                ((i++))
                case ${words[i]:-} in
                    -v|-V|-pv|-pV|-vp|-Vp) return 0 ;;   # a lookup, nothing runs
                    -p) ((i++)) ;;
                esac ;;
            env)
                ((i++))
                while ((i < n)); do
                    case ${words[i]} in
                        -u|-C|--unset|--chdir) ((i += 2)) ;;
                        -S|--split-string) ((i++)) ;;
                        -*|*=*) ((i++)) ;;
                        *) break ;;
                    esac
                done ;;
            exec)
                ((i++))
                while ((i < n)); do
                    case ${words[i]} in
                        -a) ((i += 2)) ;;
                        -*) ((i++)) ;;
                        *) break ;;
                    esac
                done ;;
            nice|ionice|stdbuf|timeout|xargs|flock|watch|chrt|taskset)
                # their options, then (timeout, flock, chrt, taskset) one argument of their own, then
                # the command. Each has its own options: vshort and vlong take the next word as their
                # value (or the rest of a cluster: -n1), oshort takes only the rest of its cluster.
                local own="$word" vshort="" vlong="" oshort="" wexec=0 skip
                case $own in
                    nice) vshort=n; vlong=' --adjustment ' ;;
                    ionice) vshort=cnpPu; vlong=' --class --classdata --pid --pgid --uid ' ;;
                    stdbuf) vshort=ioe; vlong=' --input --output --error ' ;;
                    timeout) vshort=sk; vlong=' --signal --kill-after ' ;;
                    xargs) vshort=adEILnPs; oshort=eil
                        vlong=' --arg-file --delimiter --max-args --max-procs --max-chars --process-slot-var ' ;;
                    flock) vshort=wE; vlong=' --timeout --wait --conflict-exit-code ' ;;
                    watch) vshort=nqs; oshort=d; vlong=' --interval --equexit --shotsfile ' ;;
                    chrt) vshort=DPT; vlong=' --sched-runtime --sched-period --sched-deadline ' ;;
                    taskset) ;;   # -c (--cpu-list) is a flag: the CPU list is its own argument
                esac
                ((i++))
                while ((i < n)); do
                    word="${words[i]}"
                    case $word in
                        --) ((i++)); break ;;
                        --?*)
                            [[ $word == --exec ]] && wexec=1
                            if [[ $word != *=* && $vlong == *" $word "* ]]; then ((i += 2)); else ((i++)); fi ;;
                        -?*)
                            rest="${word#-}"; skip=0
                            while [[ -n $rest ]]; do
                                c="${rest:0:1}"; rest="${rest:1}"
                                [[ $c == x ]] && wexec=1
                                [[ -n $oshort && $oshort == *"$c"* ]] && break
                                if [[ -n $vshort && $vshort == *"$c"* ]]; then
                                    [[ -z $rest ]] && skip=1
                                    break
                                fi
                            done
                            ((i += 1 + skip)) ;;
                        *) break ;;
                    esac
                done
                case $own in
                    timeout|flock|chrt|taskset) ((i++)) ;;
                esac
                # flock FILE -c 'CMD' runs CMD with sh -c; watch runs its words with sh -c unless -x
                if [[ $own == flock && ( ${words[i]:-} == -c || ${words[i]:-} == --command ) ]]; then
                    ((depth < 4)) && check_child "${words[i + 1]:-}" $((depth + 1))
                    return 0
                fi
                if [[ $own == watch && $wexec == 0 ]]; then
                    ((i < n && depth < 4)) && check_child "${words[*]:i}" $((depth + 1))
                    return 0
                fi ;;
            *) break ;;
        esac
    done
    ((i < n)) || return 0
    name="${words[i]##*/}"
    case $name in
        sudo|sudo-rs) block "sudo: agents never run sudo here; give the operator the command to run instead (AGENTS.md, Safety rules)." ;;
        git) git_rules "${words[@]:i+1}" ;;
        cd|pushd)
            j=$((i + 1))
            [[ $name == cd && ( ${words[j]:-} == -P || ${words[j]:-} == -L ) ]] && ((j++))
            word="${words[j]:-}"
            if [[ $name == pushd ]]; then
                if [[ -z $word ]]; then   # swaps the folder and the top of the stack
                    if [[ -n $PUSHED ]]; then
                        c="$DIR_KNOWN$DIR"; dir_pop; PUSHED="$c${PUSHED:+$FS$PUSHED}"
                    fi
                    return 0
                fi
                if [[ $word == [-+]* ]]; then   # -n, +N, -N: the stack is no longer known
                    DIR_KNOWN=0; PUSHED=""
                    return 0
                fi
                PUSHED="$DIR_KNOWN$DIR${PUSHED:+$FS$PUSHED}"
            fi
            if [[ -z $word ]]; then
                DIR="$HOME"; DIR_KNOWN=1
            elif [[ ${kinds[j]} == w && $word != - ]] && expand_word "$word" &&
                    [[ $DIR_KNOWN == 1 || $EXP == /* ]]; then
                norm_path "$EXP" "$DIR"; DIR="$NORM"; DIR_KNOWN=1
            else
                DIR_KNOWN=0
            fi
            return 0 ;;
        popd)
            if [[ -n ${words[i + 1]:-} ]]; then   # -n, +N, -N
                DIR_KNOWN=0; PUSHED=""
            elif [[ -n $PUSHED ]]; then
                dir_pop
            fi
            return 0 ;;
        bash|sh|dash|zsh|ksh)
            if ((depth < 4)) && word="$(shell_c "${words[@]:i+1}")"; then
                check_child "$word" $((depth + 1))
                return 0
            fi ;;
        eval)
            ((depth < 4)) && check_text "${words[*]:i+1}" $((depth + 1))
            return 0 ;;
    esac
    [[ $NAME_ONLY == *" $name "* ]] && return 0
    # the files it reads: every word but options, the option values of --opt=FILE, and the
    # pattern of a grep-like command
    local pattern_done=1 short="" explicit=0
    if [[ -n ${GREP_ARG_SHORT[$name]:-} ]]; then
        pattern_done=0
        short="${GREP_ARG_SHORT[$name]}"
    fi
    local opts=1
    for ((j = i + 1; j < n; j++)); do
        word="${words[j]}"
        kind="${kinds[j]}"
        if [[ $opts == 1 ]]; then
            case $word in
                --) opts=0; continue ;;
                --regexp=*|--file=*) explicit=1; continue ;;
                --regexp|--file) explicit=1; ((j++)); continue ;;
                --*=*)
                    word="${word#*=}"
                    [[ -n $short ]] && continue   # grep-like: --include=GLOB and friends
                    check_file "$word" w
                    continue ;;
                --*)
                    [[ -n $short && $GREP_ARG_LONG == *" $word "* ]] && ((j++))
                    continue ;;
                -?*)
                    if [[ -n $short ]]; then
                        rest="${word#-}"
                        while [[ -n $rest ]]; do
                            c="${rest:0:1}"; rest="${rest:1}"
                            if [[ $short == *"$c"* ]]; then
                                [[ $c == e || $c == f ]] && explicit=1
                                [[ -z $rest ]] && ((j++))
                                break
                            fi
                        done
                    fi
                    continue ;;
            esac
        fi
        if [[ $pattern_done == 0 && $explicit == 0 ]]; then
            pattern_done=1
            continue
        fi
        check_file "$word" "$kind"
    done
    return 0
}

# check_text TEXT DEPTH: lexes TEXT and checks each of its commands, in order. A cd inside a
# subshell, $(...), backticks or <(...) stays there: the lexer marks where each one opens and closes,
# and the folder (with the pushd stack) is put back on the close.
check_text() {
    local line k
    local -a s_dir=() s_known=() s_pushed=()
    while IFS= read -r line; do
        case $line in
            "$RS(")
                s_dir+=("$DIR"); s_known+=("$DIR_KNOWN"); s_pushed+=("$PUSHED") ;;
            "$RS)")
                k=$((${#s_dir[@]} - 1))
                if ((k >= 0)); then
                    DIR="${s_dir[k]}"; DIR_KNOWN="${s_known[k]}"; PUSHED="${s_pushed[k]}"
                    unset "s_dir[k]" "s_known[k]" "s_pushed[k]"
                fi ;;
            *) check_command "$line" "$2" ;;
        esac
    done < <(printf '%s\n' "$1" | awk "$LEXER")
}

check_child() {   # check_child TEXT DEPTH: TEXT runs in another shell (bash -c), so its cd stays there
    local dir="$DIR" known="$DIR_KNOWN" pushed="$PUSHED"
    check_text "$1" "$2"
    DIR="$dir"; DIR_KNOWN="$known"; PUSHED="$pushed"
}

analyse() {   # prints BLOCK:<reason> for the first rule the command breaks
    local input cmd
    input="$(cat)"
    {
        IFS= read -r -d '' DIR
        IFS= read -r -d '' cmd
    } < <(jq -j '(.cwd // "" | tostring), "\u0000",
                 (.tool_input.command // "" | if type == "array" then map(@sh) | join(" ") else tostring end), "\u0000"' \
            <<<"$input" 2>/dev/null)
    DIR_KNOWN=0
    if [[ $DIR == /* ]]; then DIR_KNOWN=1; else DIR="${PWD:-/}"; [[ $DIR == /* ]] && DIR_KNOWN=1; fi
    [[ -n $cmd ]] || return 0
    check_text "$cmd" 0
}

verdict="$(analyse)"
case $verdict in
    BLOCK:*)
        printf 'guard-bash: blocked: %s\n' "${verdict#BLOCK:}" >&2
        exit 2 ;;
esac
exit 0
