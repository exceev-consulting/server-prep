#!/usr/bin/env bats
# ONLY, SKIP, DRY_RUN and STEP_NOTES are set here and read by the server-prep.sh functions under test,
# which ShellCheck does not follow:
# shellcheck disable=SC2034
#
# Unit tests of the server-prep.sh helpers: the source guard, --list-steps, yes_, split_steps, step_selected,
# valid_pubkey, extra_ports_sensitive, write_file, set_kv, compute_root_sources, add_key, apt_update,
# apt_get (pkg_install), rkhunter_ssh_root_user and the config loading. No root:
# every file they write is under $BATS_TEST_TMPDIR, and nothing on the host changes (helpers.bash).
#
# Run: ./scripts/check.sh --only tests   (with the pinned bats-core), or bats tests/unit
#
# Plain [[ ]] checks and the helpers of helpers.bash, no bats-support or bats-assert. Calls that change
# files go through as_script (errexit off, as in the script) in the test's own shell, never in $(...)
# or on the left of a pipe, so CHANGED_FILES, NEW_FILES and STEP_CHANGED keep their changes.
# Only example addresses: 127.0.0.1, ::1, 100.64.0.0/10, fd7a:115c:a1e0::/48 and 203.0.113.x.

setup() {
    load helpers
    load_prep
}

reset_bookkeeping() {
    STEP_CHANGED=0
    CHANGED_FILES=()
    NEW_FILES=()
    STEP_NOTES=""
}

# --- Loading ------------------------------------------------------------------

@test "sourcing with --yes defines the helpers and does not run main" {
    [[ $(type -t write_file) == function && $(type -t main) == function ]]
    [[ $INTERACTIVE -eq 0 && $ASSUME_YES -eq 1 ]]
    # main would have run preflight and the steps: nothing is recorded
    [[ ${#STEP_IDS[@]} -eq 0 && ${#STEP_RESULTS[@]} -eq 0 ]]
}

@test "the source guard runs main from a file, stdin and a pipe, and not when sourced" {
    local copy="$BATS_TEST_TMPDIR/prep-stub.sh" loader="$BATS_TEST_TMPDIR/loader.sh" out
    # A copy whose main only prints: the real main is renamed, so no run can start from here.
    [[ $(grep -c '^main() {$' "$PREP") -eq 1 ]]
    {
        head -n 1 "$PREP"
        printf '%s\n' 'main() { echo "stub main ran"; }'
        tail -n +2 "$PREP" | sed 's/^main() {$/main_not_called() {/'
    } >"$copy"
    refute grep -q '^main() {$' "$copy"
    grep -q '^main_not_called() {$' "$copy"

    out="$(bash "$copy" --yes 2>&1)"
    [[ $out == "stub main ran" ]]
    out="$(bash -s -- --yes <"$copy" 2>&1)"
    [[ $out == "stub main ran" ]]
    out="$(cat "$copy" | bash -s -- --yes 2>&1)"
    [[ $out == "stub main ran" ]]

    printf '%s\n' '. "$1" --yes' 'echo sourced' >"$loader"
    out="$(bash "$loader" "$copy" 2>&1)"
    [[ $out == sourced ]]
    out="$(bash -c '. "$1" --yes; echo sourced' prep "$copy" 2>&1)"
    [[ $out == sourced ]]
    out="$(bash -c 'src() { . "$1" --yes; }; src "$1"; echo sourced' prep "$copy" 2>&1)"
    [[ $out == sourced ]]
    # Not tested: bash -c "$(cat server-prep.sh)". The script is over Linux's 128 KiB limit for one
    # argument (tests/exit-status.sh skips that case for the same reason).
}

@test "--list-steps prints ALL_STEPS" {
    local out
    out="$(bash "$PREP" --list-steps)"
    [[ $out == "$ALL_STEPS" ]]
}

# --- yes_, step_selected, valid_pubkey ------------------------------------------

@test "yes_ accepts y, yes, true and 1 in any case, and nothing else" {
    local v
    for v in y Y yes YES Yes true TRUE 1; do
        yes_ "$v" || { echo "yes_ rejected: $v" >&2; return 1; }
    done
    for v in n no false 0 "" maybe yess; do
        refute yes_ "$v"
    done
}

@test "extra_ports_sensitive finds dashboard and database ports, ranges included, never over udp" {
    [[ $(extra_ports_sensitive '8000/tcp') == "8000/tcp 8000 Coolify's dashboard" ]]
    [[ $(extra_ports_sensitive '5432') == "5432 5432 PostgreSQL" ]]
    [[ $(extra_ports_sensitive '6000:6010/tcp' | awk '{print $2}' | paste -sd' ') == "6001 6002" ]]
    [[ -z $(extra_ports_sensitive '51820/udp 8000/udp 8080 9443/tcp') ]]
    [[ -z $(extra_ports_sensitive '') ]]
}

@test "step_selected follows ONLY and SKIP, and SKIP wins" {
    local s
    # neither set: every step
    ONLY=""
    SKIP=""
    for s in $ALL_STEPS; do
        step_selected "$s" || { echo "not selected: $s" >&2; return 1; }
    done

    ONLY="users ssh"
    SKIP=""
    step_selected users
    refute step_selected docker

    ONLY=""
    SKIP="ssh"
    refute step_selected ssh
    step_selected users

    ONLY="users ssh"
    SKIP="ssh"
    refute step_selected ssh
    step_selected users
    refute step_selected docker

    # whole names only: ssh is part of the name of the real step endlessh, and --only endlessh
    # must not run the ssh step (port move and rollback timer), nor --skip endlessh skip it
    ONLY="ssh"
    SKIP=""
    refute step_selected sshd
    ONLY="endlessh"
    SKIP=""
    step_selected endlessh
    refute step_selected ssh
    ONLY=""
    SKIP="endlessh"
    refute step_selected endlessh
    step_selected ssh
}

@test "valid_pubkey accepts a public key and rejects garbage and an empty string" {
    make_key admin
    valid_pubkey "$(cat "$BATS_TEST_TMPDIR/admin.pub")"
    refute valid_pubkey "not a key"
    refute valid_pubkey ""
}

@test "valid_pubkey rejects a private key" {
    # valid_pubkey gives the key to ssh-keygen -l -f /dev/stdin through a herestring. bash 5.1 and
    # later pass a short herestring through a pipe, and ssh-keygen then rejects a private key. Older
    # bash versions use a temporary file, which ssh-keygen opens again and fingerprints as a private
    # key. Every supported system has bash 5.1 or later.
    (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501 )) || skip "bash before 5.1 passes herestrings as files"
    make_key admin
    refute valid_pubkey "$(cat "$BATS_TEST_TMPDIR/admin")"
}

# --- write_file -----------------------------------------------------------------

@test "write_file: the same content changes nothing and makes no backup" {
    local f="$BATS_TEST_TMPDIR/etc/app.conf"
    mkdir -p "${f%/*}"
    printf 'a = 1\n' >"$f"
    as_script write_file "$f" 644 <<<'a = 1'
    [[ $STEP_CHANGED -eq 0 ]]
    [[ ${#CHANGED_FILES[@]} -eq 0 && ${#NEW_FILES[@]} -eq 0 ]]
    [[ ! -e $BACKUP_DIR$f ]]
    [[ $(cat "$f") == 'a = 1' ]]
}

@test "write_file: new content is written and the old file backed up" {
    local f="$BATS_TEST_TMPDIR/etc/app.conf"
    mkdir -p "${f%/*}"
    printf 'a = 1\n' >"$f"
    as_script write_file "$f" 644 <<<'a = 2'
    [[ $(cat "$f") == 'a = 2' ]]
    [[ $(cat "$BACKUP_DIR$f") == 'a = 1' ]]
    [[ ${CHANGED_FILES[*]} == "$f" && ${#CHANGED_FILES[@]} -eq 1 ]]
    [[ ${#NEW_FILES[@]} -eq 0 ]]
    [[ $STEP_CHANGED -eq 1 ]]
}

@test "write_file: a missing file is created with the mode given" {
    linux_only
    local f="$BATS_TEST_TMPDIR/new/dir/app.conf"
    as_script write_file "$f" 600 <<<'b = 1'
    [[ $(cat "$f") == 'b = 1' ]]
    [[ ${NEW_FILES[*]} == "$f" && ${#NEW_FILES[@]} -eq 1 ]]
    [[ ${#CHANGED_FILES[@]} -eq 0 ]]
    [[ $(stat -c %a "$f") == 600 ]]
    [[ $STEP_CHANGED -eq 1 ]]
}

@test "write_file with DRY_RUN=1 writes nothing and makes no backup" {
    local f="$BATS_TEST_TMPDIR/etc/app.conf" missing="$BATS_TEST_TMPDIR/etc/missing.conf"
    mkdir -p "${f%/*}"
    printf 'a = 1\n' >"$f"
    DRY_RUN=1
    as_script write_file "$f" 644 <<<'a = 2' >"$BATS_TEST_TMPDIR/dry-run.out"
    [[ $(cat "$f") == 'a = 1' ]]
    [[ ! -e $BACKUP_DIR$f ]]
    [[ ${#CHANGED_FILES[@]} -eq 0 && ${#NEW_FILES[@]} -eq 0 ]]
    # the current dry-run behaviour: the step shows WOULD CHANGE
    [[ $STEP_CHANGED -eq 1 ]]
    [[ $(cat "$BATS_TEST_TMPDIR/dry-run.out") == *"would write $f"* ]]

    reset_bookkeeping
    as_script write_file "$missing" 644 <<<'b = 1' >/dev/null
    [[ ! -e $missing ]]
    [[ ${#CHANGED_FILES[@]} -eq 0 && ${#NEW_FILES[@]} -eq 0 ]]
}

# --- set_kv (GNU sed 0,/re/ and stat -c: Linux only) ------------------------------

@test "set_kv replaces a commented line and leaves the other lines alone" {
    linux_only
    local f="$BATS_TEST_TMPDIR/sshd_config"
    printf '%s\n' '# comment' '#PermitRootLogin yes' 'Port 22' >"$f"
    as_script set_kv "$f" PermitRootLogin no " "
    [[ $(cat "$f") == $'# comment\nPermitRootLogin no\nPort 22' ]]
    [[ ${CHANGED_FILES[*]} == "$f" && $STEP_CHANGED -eq 1 ]]
}

@test "set_kv appends a missing key with the default separator" {
    linux_only
    local f="$BATS_TEST_TMPDIR/app.conf"
    printf 'A = 1\n' >"$f"
    as_script set_kv "$f" B 2
    [[ $(cat "$f") == $'A = 1\nB = 2' ]]
}

@test "set_kv keeps the file mode" {
    linux_only
    local f="$BATS_TEST_TMPDIR/app.conf"
    printf 'A = 1\n' >"$f"
    chmod 640 "$f"
    as_script set_kv "$f" A 2
    [[ $(cat "$f") == 'A = 2' ]]
    [[ $(stat -c %a "$f") == 640 ]]
}

@test "set_kv: a second identical call changes nothing" {
    linux_only
    local f="$BATS_TEST_TMPDIR/app.conf"
    printf 'A = 1\n' >"$f"
    as_script set_kv "$f" A 2
    [[ $STEP_CHANGED -eq 1 ]]
    reset_bookkeeping
    as_script set_kv "$f" A 2
    [[ $STEP_CHANGED -eq 0 && ${#CHANGED_FILES[@]} -eq 0 ]]
    [[ $(cat "$f") == 'A = 2' ]]
}

# --- rkhunter_ssh_root_user (rkhunter reads PermitRootLogin from the main sshd_config only) ----

@test "rkhunter_ssh_root_user: the last PermitRootLogin line of sshd_config, unset without one or for yes" {
    local f="$BATS_TEST_TMPDIR/sshd_config"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\n#PermitRootLogin prohibit-password\n' > "$f"
    [[ $(rkhunter_ssh_root_user "$f") == unset ]]
    # an image's own line
    printf 'PermitRootLogin no\n' >> "$f"
    [[ $(rkhunter_ssh_root_user "$f") == no ]]
    # server-prep's root access block comes last
    printf '\n# BEGIN server-prep root access\nMatch Address 203.0.113.10\n    PermitRootLogin prohibit-password\n# END server-prep root access\n' >> "$f"
    [[ $(rkhunter_ssh_root_user "$f") == prohibit-password ]]
    # yes: rkhunter must keep warning about it
    printf 'PermitRootLogin yes\n' > "$f"
    [[ $(rkhunter_ssh_root_user "$f") == unset ]]
    # no sshd_config (no openssh-server): nothing for rkhunter to compare
    [[ $(rkhunter_ssh_root_user "$BATS_TEST_TMPDIR/missing") == unset ]]
}

# --- session_timeout (ANSSI BP-028 R32: TMOUT in /etc/profile.d) -------------------

@test "session_timeout writes TMOUT for interactive bash shells, and a second run changes nothing" {
    SESSION_TIMEOUT_FILE="$BATS_TEST_TMPDIR/profile.d/server-prep-timeout.sh"
    SESSION_TIMEOUT=900
    as_script session_timeout
    [[ ${NEW_FILES[*]} == "$SESSION_TIMEOUT_FILE" && $STEP_CHANGED -eq 1 ]]
    [[ $(stat -c %a "$SESSION_TIMEOUT_FILE") == 644 ]]
    [[ $STEP_NOTES == *"idle shells close after 900 s"* ]]
    reset_bookkeeping
    as_script session_timeout
    [[ $STEP_CHANGED -eq 0 && ${#NEW_FILES[@]} -eq 0 && ${#CHANGED_FILES[@]} -eq 0 ]]
    # another value rewrites it, with a backup
    SESSION_TIMEOUT=600
    as_script session_timeout
    [[ ${CHANGED_FILES[*]} == "$SESSION_TIMEOUT_FILE" && -f $BACKUP_DIR$SESSION_TIMEOUT_FILE ]]
    [[ $(bash --norc -i -c '. "$1"; echo "$TMOUT"' x "$SESSION_TIMEOUT_FILE" 2>/dev/null) == 600 ]]
}

@test "the timeout file: interactive bash gets TMOUT, not exported, a readonly TMOUT stays, scripts and sh ignore it" {
    SESSION_TIMEOUT_FILE="$BATS_TEST_TMPDIR/server-prep-timeout.sh"
    SESSION_TIMEOUT=900
    as_script session_timeout
    local f="$SESSION_TIMEOUT_FILE" out
    # bash -i with no terminal warns about job control on stderr: only the other lines count
    ibash() { bash --norc -i -c "$@" 2>&1 | grep -v -e 'no job control' -e 'terminal process group'; }
    [[ $(ibash '. "$1"; echo "$TMOUT"' x "$f") == 900 ]]
    # not exported: a script started from that shell keeps no read timeout
    [[ $(ibash '. "$1"; bash -c "echo \${TMOUT:-none}"' x "$f") == none ]]
    # a shell that is not interactive (ssh HOST CMD, bash -lc): no TMOUT, so its reads never time out
    [[ $(bash -c '. "$1"; echo "${TMOUT:-none}"' x "$f" 2>&1) == none ]]
    # a TMOUT another tool made readonly: kept, and no error at each login
    out="$(ibash 'readonly TMOUT=60; . "$1"; echo "$TMOUT"' x "$f")"
    [[ $out == 60 ]]
    # sh (dash) reads /etc/profile.d too: nothing set, no error
    out="$(sh -c '. "$1"; echo "${TMOUT:-none}"' x "$f" 2>&1)"
    [[ $out == none ]]
}

@test "session_timeout with SESSION_TIMEOUT=0 removes the file, backed up and listed for rollback" {
    SESSION_TIMEOUT_FILE="$BATS_TEST_TMPDIR/profile.d/server-prep-timeout.sh"
    SESSION_TIMEOUT=900
    as_script session_timeout
    reset_bookkeeping
    SESSION_TIMEOUT=0
    as_script session_timeout
    [[ ! -e $SESSION_TIMEOUT_FILE && -f $BACKUP_DIR$SESSION_TIMEOUT_FILE ]]
    [[ ${CHANGED_FILES[*]} == "$SESSION_TIMEOUT_FILE" && $STEP_CHANGED -eq 1 ]]
    # nothing left to remove: no change
    reset_bookkeeping
    as_script session_timeout
    [[ $STEP_CHANGED -eq 0 && ${#CHANGED_FILES[@]} -eq 0 ]]
    [[ $STEP_NOTES == *"idle shells stay open"* ]]
}

@test "session_timeout: a value that is not a number of seconds writes nothing and fails with a to-do" {
    SESSION_TIMEOUT_FILE="$BATS_TEST_TMPDIR/profile.d/server-prep-timeout.sh"
    local v
    for v in 15m '900; touch x' -1 0900; do
        reset_bookkeeping
        MANUAL_TODO=()
        SESSION_TIMEOUT=$v
        refute as_script session_timeout
        [[ ! -e $SESSION_TIMEOUT_FILE && $STEP_CHANGED -eq 0 ]]
        [[ ${MANUAL_TODO[*]} == *"SESSION_TIMEOUT"* ]]
    done
}

# --- compute_root_sources (the from= restriction of the panel's root key) ----------

@test "compute_root_sources: one access mode at a time" {
    PANEL_IP=""
    PANEL_ACCESS=""
    compute_root_sources
    assert_sources

    PANEL_ACCESS=cloudflared
    compute_root_sources
    assert_sources 127.0.0.1 ::1

    PANEL_ACCESS=tailscale
    compute_root_sources
    assert_sources 100.64.0.0/10 fd7a:115c:a1e0::/48

    PANEL_ACCESS=public
    PANEL_IP=203.0.113.10
    compute_root_sources
    assert_sources 203.0.113.10

    # public without PANEL_IP adds nothing
    PANEL_IP=""
    compute_root_sources
    assert_sources
}

@test "compute_root_sources: combinations, in function order, without stale entries" {
    PANEL_IP=""
    PANEL_ACCESS=cloudflared,tailscale
    compute_root_sources
    assert_sources 127.0.0.1 ::1 100.64.0.0/10 fd7a:115c:a1e0::/48

    PANEL_IP=203.0.113.10
    PANEL_ACCESS=tailscale,public
    compute_root_sources
    assert_sources 100.64.0.0/10 fd7a:115c:a1e0::/48 203.0.113.10

    PANEL_ACCESS=public,tailscale,cloudflared
    compute_root_sources
    assert_sources 127.0.0.1 ::1 100.64.0.0/10 fd7a:115c:a1e0::/48 203.0.113.10

    # a second call with another value starts from an empty list
    PANEL_ACCESS=cloudflared
    compute_root_sources
    assert_sources 127.0.0.1 ::1
}

# --- add_key ------------------------------------------------------------------

@test "add_key adds a key once, and a second identical call changes nothing" {
    local user file key
    make_key panel
    user="$(id -un)"
    file="$BATS_TEST_TMPDIR/home/.ssh/authorized_keys"
    key="$(cat "$BATS_TEST_TMPDIR/panel.pub")"

    as_script add_key "$user" "$file" "$key"
    [[ $(cat "$file") == "$key" ]]
    [[ ${NEW_FILES[*]} == "$file" && ${#NEW_FILES[@]} -eq 1 ]]
    [[ $STEP_CHANGED -eq 1 ]]

    reset_bookkeeping
    as_script add_key "$user" "$file" "$key"
    [[ $STEP_CHANGED -eq 0 && ${#CHANGED_FILES[@]} -eq 0 && ${#NEW_FILES[@]} -eq 0 ]]
    [[ $(cat "$file") == "$key" ]]
}

@test "add_key adds a new key after the keys already in the file" {
    local user file key other
    make_key panel
    make_key admin
    user="$(id -un)"
    file="$BATS_TEST_TMPDIR/home/.ssh/authorized_keys"
    key="$(cat "$BATS_TEST_TMPDIR/panel.pub")"
    other="$(cat "$BATS_TEST_TMPDIR/admin.pub")"
    mkdir -p "${file%/*}"
    printf '%s\n' "$other" >"$file"

    as_script add_key "$user" "$file" "$key"
    # losing the admin's key here would lock the operator out
    [[ $(cat "$file") == "$other"$'\n'"$key" ]]
    [[ ${CHANGED_FILES[*]} == "$file" && ${#CHANGED_FILES[@]} -eq 1 ]]
    [[ ${#NEW_FILES[@]} -eq 0 ]]
    [[ $(cat "$BACKUP_DIR$file") == "$other" ]]
    [[ $STEP_CHANGED -eq 1 ]]
}

@test "add_key makes authorized_keys 600 and its folder 700" {
    linux_only
    local file key
    make_key panel
    file="$BATS_TEST_TMPDIR/home/.ssh/authorized_keys"
    key="$(cat "$BATS_TEST_TMPDIR/panel.pub")"
    as_script add_key "$(id -un)" "$file" "$key"
    [[ $(stat -c %a "$file") == 600 ]]
    [[ $(stat -c %a "${file%/*}") == 700 ]]
}

@test "add_key replaces the line of a key whose from= options change" {
    local user file key blob from='from="127.0.0.1,::1"'
    make_key panel
    user="$(id -un)"
    file="$BATS_TEST_TMPDIR/home/.ssh/authorized_keys"
    key="$(cat "$BATS_TEST_TMPDIR/panel.pub")"
    blob="$(awk '{ print $2 }' <<<"$key")"

    as_script add_key "$user" "$file" "$key"
    reset_bookkeeping
    as_script add_key "$user" "$file" "$key" "$from"
    [[ $(cat "$file") == "$from $key" ]]
    [[ $(grep -cF "$blob" "$file") -eq 1 ]]
    [[ ${CHANGED_FILES[*]} == "$file" && ${#CHANGED_FILES[@]} -eq 1 ]]
    [[ $(cat "$BACKUP_DIR$file") == "$key" ]]
    [[ $STEP_CHANGED -eq 1 ]]
}

@test "add_key keeps the other keys and puts the updated line last" {
    local user file key other from='from="127.0.0.1,::1"'
    make_key panel
    make_key admin
    user="$(id -un)"
    file="$BATS_TEST_TMPDIR/home/.ssh/authorized_keys"
    key="$(cat "$BATS_TEST_TMPDIR/panel.pub")"
    other="$(cat "$BATS_TEST_TMPDIR/admin.pub")"
    mkdir -p "${file%/*}"
    printf '%s\n' "$key" "$other" >"$file"

    as_script add_key "$user" "$file" "$key" "$from"
    [[ $(cat "$file") == "$other"$'\n'"$from $key" ]]
}

# --- apt_update ---------------------------------------------------------------
# apt-get is a function here: call N prints APT_SAYS[N] and returns APT_RCS[N] (the last entry repeats),
# and records its arguments and the LC_ALL it got. sleep records its argument and waits for nothing.

MIRROR_SYNC='E: Failed to fetch https://apt.example.com/dists/stable/main/binary-amd64/Packages.gz  File has unexpected size (34093 != 33985). Mirror sync in progress? [IP: 203.0.113.10 443]'
HASH_SUM='E: Failed to fetch https://apt.example.com/dists/stable/main/binary-amd64/by-hash/SHA256/0a1b  Hash Sum mismatch'
NO_RELEASE="E: The repository 'https://apt.example.com stable Release' does not have a Release file."
UPDATED='Hit:1 https://apt.example.com stable InRelease'

fake_apt() {
    APT_CALLS=0
    APT_ARGS=()
    APT_LOCALES=()
    SLEPT=()
    apt-get() {
        local i=$((APT_CALLS < ${#APT_RCS[@]} ? APT_CALLS : ${#APT_RCS[@]} - 1))
        APT_CALLS=$((APT_CALLS + 1))
        APT_ARGS+=("$*")
        APT_LOCALES+=("${LC_ALL:-}")
        printf '%s\n' "${APT_SAYS[i]}"
        return "${APT_RCS[i]}"
    }
    sleep() { SLEPT+=("$1"); }
}

@test "apt_update: one try when apt-get update passes" {
    fake_apt
    APT_SAYS=('Hit:1 https://apt.example.com stable InRelease') APT_RCS=(0)
    as_script apt_update >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 1 && ${#SLEPT[@]} -eq 0 ]]
    [[ -z $STEP_NOTES ]]
    grep -qF 'Hit:1 https://apt.example.com stable InRelease' "$LOG_FILE"
}

@test "apt_update: a mirror sync is tried again 30 s later, and passes" {
    fake_apt
    APT_SAYS=("$MIRROR_SYNC" 'Hit:1 https://apt.example.com stable InRelease') APT_RCS=(100 0)
    as_script apt_update >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 2 && ${SLEPT[*]} == 30 ]]
    grep -qF 'trying again in 30 s' "$BATS_TEST_TMPDIR/out"
    grep -qF 'apt-get update passed on try 2' "$BATS_TEST_TMPDIR/out"
    # a pass after a retry adds no note: the step's details stay what they were
    [[ -z $STEP_NOTES ]]
}

@test "apt_update: a Hash Sum mismatch on every try fails after 3 tries, 30 s then 60 s apart" {
    local rc=0
    fake_apt
    APT_SAYS=("$HASH_SUM") APT_RCS=(100)
    as_script apt_update >"$BATS_TEST_TMPDIR/out" || rc=$?
    [[ $rc -eq 100 ]]
    [[ $APT_CALLS -eq 3 && ${SLEPT[*]} == '30 60' ]]
    grep -qF 'still changed while it was downloaded after 3 tries' "$BATS_TEST_TMPDIR/out"
    # a warning only: the caller adds the step note (docker and cloudflared go on, so they add none)
    [[ -z $STEP_NOTES ]]
}

@test "apt_update: any other error fails at once, with no wait and no note" {
    local rc=0
    fake_apt
    APT_SAYS=("$NO_RELEASE") APT_RCS=(100)
    as_script apt_update >"$BATS_TEST_TMPDIR/out" || rc=$?
    [[ $rc -eq 100 ]]
    [[ $APT_CALLS -eq 1 && ${#SLEPT[@]} -eq 0 ]]
    [[ -z $STEP_NOTES ]]
}

@test "apt_update: a mirror sync error an earlier command left in the log does not count" {
    local rc=0
    fake_apt
    printf '%s\n' "$MIRROR_SYNC" >"$LOG_FILE"
    APT_SAYS=("$NO_RELEASE") APT_RCS=(100)
    as_script apt_update >"$BATS_TEST_TMPDIR/out" || rc=$?
    [[ $rc -eq 100 && $APT_CALLS -eq 1 && ${#SLEPT[@]} -eq 0 ]]
}

@test "apt_update: apt runs in the C locale on a server set to another language" {
    fake_apt
    APT_SAYS=("$MIRROR_SYNC" 'Hit:1 https://apt.example.com stable InRelease') APT_RCS=(100 0)
    LC_ALL=fr_FR.UTF-8
    as_script apt_update >"$BATS_TEST_TMPDIR/out"
    [[ ${APT_LOCALES[*]} == 'C C' ]]
    # the locale is apt's only: the script's own stays as it was
    [[ $LC_ALL == fr_FR.UTF-8 ]]
}

@test "apt_update with DRY_RUN=1 runs nothing and shows the command" {
    fake_apt
    APT_SAYS=("$MIRROR_SYNC") APT_RCS=(100)
    DRY_RUN=1
    as_script apt_update >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 0 && ${#SLEPT[@]} -eq 0 ]]
    grep -qF '[dry-run] apt-get -o DPkg::Lock::Timeout=600 update -q' "$BATS_TEST_TMPDIR/out"
}

# --- apt_get ------------------------------------------------------------------
# Same fake apt-get. A download that fails ends as in issue #240: the lists name a version that the mirror
# no longer serves (or does not serve yet).

FETCH_404='Err:1 https://apt.example.com stable/main amd64 libtiff6 amd64 4.5.1-2
  404  Not Found [IP: 203.0.113.10 443]
E: Failed to fetch https://apt.example.com/pool/main/t/tiff/libtiff6_4.5.1-2_amd64.deb  404  Not Found [IP: 203.0.113.10 443]
E: Unable to fetch some archives, maybe run apt-get update or try with --fix-missing?'
UPGRADED='Setting up libtiff6:amd64 (4.5.1-3) ...'
DPKG_ERROR='E: Sub-process /usr/bin/dpkg returned an error code (1)'
APT_OPTS_LINE='-y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold'

@test "apt_get: one try when apt-get passes, with APT_OPTS and in the C locale" {
    fake_apt
    APT_SAYS=("$UPGRADED") APT_RCS=(0)
    LC_ALL=fr_FR.UTF-8
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 1 && ${#SLEPT[@]} -eq 0 ]]
    [[ ${APT_ARGS[0]} == "full-upgrade $APT_OPTS_LINE" ]]
    [[ ${APT_LOCALES[*]} == C && $LC_ALL == fr_FR.UTF-8 ]]
    [[ -z $STEP_NOTES ]]
}

@test "apt_get: a package the mirror answers 404 for is tried again after apt-get update, and passes" {
    fake_apt
    APT_SAYS=("$FETCH_404" "$UPDATED" "$UPGRADED") APT_RCS=(100 0 0)
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 3 && ${SLEPT[*]} == 30 ]]
    [[ ${APT_ARGS[0]} == "full-upgrade $APT_OPTS_LINE" ]]
    [[ ${APT_ARGS[1]} == '-o DPkg::Lock::Timeout=600 update -q' ]]
    [[ ${APT_ARGS[2]} == "${APT_ARGS[0]}" ]]
    [[ ${APT_LOCALES[*]} == 'C C C' ]]
    grep -qF 'reading the package lists again in 30 s' "$BATS_TEST_TMPDIR/out"
    grep -qF 'apt-get full-upgrade passed on try 2' "$BATS_TEST_TMPDIR/out"
    [[ -z $STEP_NOTES ]]
}

@test "apt_get: a 404 on both tries fails after one retry, never with --fix-missing, and names the re-run" {
    local rc=0
    fake_apt
    APT_SAYS=("$FETCH_404" "$UPDATED" "$FETCH_404") APT_RCS=(100 0 100)
    CURRENT_STEP=update
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out" || rc=$?
    [[ $rc -eq 100 ]]
    [[ $APT_CALLS -eq 3 && ${SLEPT[*]} == 30 ]]
    [[ ${APT_ARGS[*]} != *--fix-missing* ]]
    grep -qF 'still could not be downloaded after the lists were read again' "$BATS_TEST_TMPDIR/out"
    grep -qF "re-run this step later: sudo ./server-prep.sh --config $CONF_DIR/server-prep.conf --only update" \
        "$BATS_TEST_TMPDIR/out"
    # a warning only: the caller adds the step note
    [[ -z $STEP_NOTES ]]
}

@test "apt_get: apt's Error: prefix (apt 3's apt) counts like E:" {
    fake_apt
    APT_SAYS=("${FETCH_404//$'\n'E: /$'\n'Error: }" "$UPDATED" "$UPGRADED") APT_RCS=(100 0 0)
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out"
    [[ ${APT_SAYS[0]} == *$'\n''Error: Unable to fetch some archives'* && ${APT_SAYS[0]} != *$'\n''E: '* ]]
    [[ $APT_CALLS -eq 3 && ${SLEPT[*]} == 30 ]]
    grep -qF 'apt-get full-upgrade passed on try 2' "$BATS_TEST_TMPDIR/out"
}

@test "apt_get: another error fails at once, with no update, no wait and no note" {
    local rc=0
    fake_apt
    # a 404 that a package's own script prints is not apt's: only apt's E: lines count
    APT_SAYS=("postinst: curl: (22) The requested URL returned error: 404  Not Found
$DPKG_ERROR") APT_RCS=(100)
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out" || rc=$?
    [[ $rc -eq 100 ]]
    [[ $APT_CALLS -eq 1 && ${#SLEPT[@]} -eq 0 ]]
    [[ -z $STEP_NOTES ]]
}

@test "apt_get: a 404 an earlier command left in the log does not count" {
    local rc=0
    fake_apt
    printf '%s\n' "$FETCH_404" >"$LOG_FILE"
    APT_SAYS=("$DPKG_ERROR") APT_RCS=(100)
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out" || rc=$?
    [[ $rc -eq 100 && $APT_CALLS -eq 1 && ${#SLEPT[@]} -eq 0 ]]
}

@test "apt_get: when apt-get update fails between the tries, the second try uses the lists already there" {
    fake_apt
    APT_SAYS=("$FETCH_404" "$NO_RELEASE" "$UPGRADED") APT_RCS=(100 100 0)
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 3 && ${SLEPT[*]} == 30 ]]
    grep -qF 'trying again with the lists already on the server' "$BATS_TEST_TMPDIR/out"
    grep -qF 'apt-get full-upgrade passed on try 2' "$BATS_TEST_TMPDIR/out"
}

@test "pkg_install: a 404 is tried again through apt_get, and the step is CHANGED" {
    fake_apt
    pkg_installed() { [[ $1 != vim ]]; }
    APT_SAYS=("$FETCH_404" "$UPDATED" "$UPGRADED") APT_RCS=(100 0 0)
    reset_bookkeeping
    as_script pkg_install curl vim >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 3 && $STEP_CHANGED -eq 1 ]]
    [[ ${APT_ARGS[0]} == "install $APT_OPTS_LINE --no-install-recommends vim" ]]
    [[ ${APT_ARGS[2]} == "${APT_ARGS[0]}" ]]
}

@test "apt_get with DRY_RUN=1 runs nothing and shows the command" {
    fake_apt
    APT_SAYS=("$FETCH_404") APT_RCS=(100)
    DRY_RUN=1
    as_script apt_get full-upgrade >"$BATS_TEST_TMPDIR/out"
    [[ $APT_CALLS -eq 0 && ${#SLEPT[@]} -eq 0 ]]
    grep -qF "[dry-run] apt-get full-upgrade $APT_OPTS_LINE" "$BATS_TEST_TMPDIR/out"
}

# --- Config loading -----------------------------------------------------------

@test "a config with only the old COOLIFY_* names sets PANEL=coolify and the PANEL_* values" {
    local conf="$BATS_TEST_TMPDIR/old-names.conf" pub
    make_key panel
    pub="$(cat "$BATS_TEST_TMPDIR/panel.pub")"
    write_conf "$conf" "COOLIFY_PUBKEY=$pub" COOLIFY_ACCESS=tailscale COOLIFY_IP=203.0.113.10
    load_prep --config "$conf"
    [[ $PANEL == coolify && $PANEL_LABEL == Coolify ]]
    [[ $PANEL_PUBKEY == "$pub" ]]
    [[ $PANEL_ACCESS == tailscale ]]
    [[ $PANEL_IP == 203.0.113.10 ]]
}

@test "a config with old and new names: the PANEL_* names win" {
    local conf="$BATS_TEST_TMPDIR/both-names.conf" old new
    make_key old
    make_key new
    old="$(cat "$BATS_TEST_TMPDIR/old.pub")"
    new="$(cat "$BATS_TEST_TMPDIR/new.pub")"
    write_conf "$conf" "COOLIFY_PUBKEY=$old" COOLIFY_ACCESS=tailscale COOLIFY_IP=203.0.113.10 \
        PANEL=dokploy "PANEL_PUBKEY=$new" PANEL_ACCESS=cloudflared PANEL_IP=203.0.113.20
    load_prep --config "$conf"
    [[ $PANEL == dokploy && $PANEL_LABEL == Dokploy ]]
    [[ $PANEL_PUBKEY == "$new" ]]
    [[ $PANEL_ACCESS == cloudflared ]]
    [[ $PANEL_IP == 203.0.113.20 ]]
}

@test "the command line --only replaces ONLY from the config (issue #276)" {
    local conf="$BATS_TEST_TMPDIR/only.conf"
    write_conf "$conf" "ONLY=update users"
    load_prep --config "$conf" --only telegram
    [[ $ONLY == telegram ]]
    step_selected telegram
    refute step_selected update
}

@test "the command line --skip adds to SKIP from the config (issue #276)" {
    local conf="$BATS_TEST_TMPDIR/skip.conf"
    write_conf "$conf" SKIP=endlessh
    load_prep --config "$conf" --skip ssh
    [[ $SKIP == "endlessh ssh" ]]
    refute step_selected ssh
    refute step_selected endlessh
    step_selected update
}

@test "a config without ONLY or SKIP still follows --only (issue #276)" {
    local conf="$BATS_TEST_TMPDIR/plain.conf"
    write_conf "$conf" SSH_PORT=822
    load_prep --config "$conf" --only ssh
    [[ $ONLY == ssh && -z $SKIP ]]
    step_selected ssh
    refute step_selected update
}

@test "split_steps splits at blanks and line breaks, keeps each name once and never globs" {
    [[ $(split_steps $'endlessh\n  aide\tssh endlessh') == "endlessh aide ssh" ]]
    [[ -z $(split_steps '') && -z $(split_steps $' \n\t ') ]]
    # commas separate names on the command line only, which turns them into spaces first
    [[ $(split_steps 'endlessh,aide ssh') == "endlessh,aide ssh" ]]
    [[ $(split_steps '*') == '*' ]]
}

@test "a two-line SKIP in the config keeps every line and the command line --skip (review of #276)" {
    local conf="$BATS_TEST_TMPDIR/skip-lines.conf"
    write_conf "$conf" $'SKIP=endlessh\naide'
    load_prep --config "$conf" --skip ssh
    [[ $SKIP == "endlessh aide ssh" ]]
    refute step_selected ssh
    refute step_selected endlessh
    refute step_selected aide
    step_selected update
    load_prep --config "$conf"
    [[ $SKIP == "endlessh aide" ]]
    refute step_selected aide
}

@test "an empty --only keeps ONLY from the config, and the same steps in another order replace it (review of #276)" {
    local conf="$BATS_TEST_TMPDIR/only-lines.conf"
    write_conf "$conf" $'ONLY=update\nusers'
    load_prep --config "$conf" --only ''
    [[ $ONLY == "update users" ]]
    step_selected users
    refute step_selected ssh
    load_prep --config "$conf" --only ' , '
    [[ $ONLY == "update users" ]]
    load_prep --config "$conf" --only users,update 2>"$BATS_TEST_TMPDIR/err"
    [[ $ONLY == "users update" && ! -s $BATS_TEST_TMPDIR/err ]]
}
