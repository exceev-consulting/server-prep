#!/usr/bin/env bash
# Tests the matchers of the audit's ANSSI BP-028 checks (docs/anssi-bp028.md) on sample files: session_timeout_seconds
# (acc.session_timeout), service_login_shells (acc.service_accounts), sensitive_file_modes (acc.sensitive_files),
# weak_password_hashes (acc.password_hash), sysctl_off (kern.sysctl, kern.sysctl_anssi) and fs_walk_issues
# (kern.sticky_dirs; kern.unowned_files needs files of an unknown user, which only root can make). No root needed and
# nothing on the host changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AUDIT="$SCRIPT_DIR/server-audit.sh"
PREP="$SCRIPT_DIR/server-prep.sh"

# server-audit.sh runs its checks on load, so it cannot be sourced: load only the matchers.
for fn in session_timeout_seconds service_login_shells sensitive_file_modes weak_password_hashes sysctl_off fs_walk_issues; do
    eval "$(sed -n "/^${fn}() {/,/^}/p" "$AUDIT")"
    if ! declare -F "$fn" >/dev/null; then
        printf 'not ok: %s not found in server-audit.sh\n' "$fn"
        exit 1
    fi
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { printf 'not ok: %s\n' "$*"; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
same() {   # same LABEL GOT WANT
    [[ $2 == "$3" ]] || fail "$1: got '$2', want '$3'"
    ok "$1"
}

# --- session_timeout_seconds (acc.session_timeout, R32) -------------------------------------------------
# The file the auth step writes (session_timeout in server-prep.sh), from its own heredoc.
body="$(sed -n '/^session_timeout() {/,/^}/p' "$PREP" | sed -n '/<<EOF$/,/^EOF$/p' | sed '1d;$d')"
[[ $body == *TMOUT* ]] || fail "the heredoc of session_timeout() not found in server-prep.sh"
SESSION_TIMEOUT=900   # read by the eval below, which fills ${SESSION_TIMEOUT} in the heredoc
export SESSION_TIMEOUT
eval "printf '%s\n' \"$(printf '%s' "$body" | sed 's/"/\\"/g')\"" > "$tmp/server-prep-timeout.sh"
printf '# /etc/profile\nif [ "$PS1" ]; then\n  PS1="$ "\nfi\n' > "$tmp/profile"
printf '# /etc/bash.bashrc\n[ -z "$PS1" ] && return\nshopt -s checkwinsize\n' > "$tmp/bash.bashrc"
same "no file sets TMOUT: nothing" "$(session_timeout_seconds "$tmp/profile" "$tmp/bash.bashrc")" ""
same "the auth step's file: its number" "$(session_timeout_seconds "$tmp/profile" "$tmp/bash.bashrc" "$tmp/server-prep-timeout.sh")" 900
printf 'readonly TMOUT=600\nexport TMOUT\n' > "$tmp/cis.sh"
same "readonly TMOUT=600 (another tool)" "$(session_timeout_seconds "$tmp/profile" "$tmp/cis.sh")" 600
printf 'declare -r TMOUT="300"\n' > "$tmp/declare.sh"
same "declare -r with a quoted number" "$(session_timeout_seconds "$tmp/declare.sh")" 300
printf '# TMOUT=900 is too short here\n#TMOUT=60\necho ok # TMOUT=5\n' > "$tmp/comment.sh"
same "a comment, or text after a #, sets nothing" "$(session_timeout_seconds "$tmp/comment.sh")" ""
printf 'TMOUT=0\n' > "$tmp/off.sh"
same "a later TMOUT=0 turns it off" "$(session_timeout_seconds "$tmp/server-prep-timeout.sh" "$tmp/off.sh")" 0
printf 'TMOUT=$T\n' > "$tmp/var.sh"
same "a TMOUT with no number counts as 0" "$(session_timeout_seconds "$tmp/var.sh")" 0
same "a missing file is skipped" "$(session_timeout_seconds "$tmp/missing" "$tmp/server-prep-timeout.sh")" 900

# --- service_login_shells (acc.service_accounts, R34) ---------------------------------------------------
cat > "$tmp/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/bash
daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
sync:x:4:65534:sync:/bin:/bin/sync
_chrony:x:105:107:Chrony daemon,,,:/var/lib/chrony:/usr/sbin/nologin
telegraf:x:998:998::/etc/telegraf:/bin/false
lxd:x:999:100::/var/snap/lxd/common/lxd:/usr/bin/false
postgres:x:110:118:PostgreSQL administrator,,,:/var/lib/postgresql:/bin/bash
backup:x:34:34:backup:/var/backups:
nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
admin:x:1000:1000::/home/admin:/bin/bash
runner:x:1001:1001::/home/runner:/bin/bash
EOF
same "service accounts with a login shell" "$(service_login_shells "$tmp/passwd" 1000 | tr '\n' '|')" "postgres /bin/bash|backup /bin/sh|"
same "UID_MIN from login.defs moves the line" "$(service_login_shells "$tmp/passwd" 100 | tr '\n' '|')" "backup /bin/sh|"
printf 'nobody:x:65534:65534:nobody:/nonexistent:/bin/sh\n' > "$tmp/passwd-nobody"
same "nobody with a shell counts" "$(service_login_shells "$tmp/passwd-nobody" 1000)" "nobody /bin/sh"

# --- sensitive_file_modes (acc.sensitive_files, R50) -----------------------------------------------------
me="$(id -u)"; grp="$(id -gn)"
mkdir -p "$tmp/root/etc/ssh" "$tmp/root/etc/sudoers.d"
mkfile() {   # mkfile MODE PATH (under the sample root)
    : > "$tmp/root$2"
    chmod "$1" "$tmp/root$2"
}
mkfile 640 /etc/shadow; mkfile 600 /etc/shadow-; mkfile 640 /etc/gshadow; mkfile 600 /etc/gshadow-
mkfile 600 /etc/ssh/ssh_host_ed25519_key; mkfile 644 /etc/ssh/ssh_host_ed25519_key.pub
mkfile 440 /etc/sudoers; mkfile 440 /etc/sudoers.d/README
same "Debian's modes: nothing to report" "$(sensitive_file_modes "$tmp/root" "$me" "$grp")" ""
mkfile 644 /etc/shadow
same "a shadow file others can read" "$(sensitive_file_modes "$tmp/root" "$me" "$grp")" "/etc/shadow 644 $(id -un):$grp"
mkfile 640 /etc/shadow
same "group read, group not root or shadow (/etc/shadow and /etc/gshadow)" \
    "$(sensitive_file_modes "$tmp/root" "$me" "root shadow" | tr '\n' '|')" "/etc/shadow 640 $(id -un):$grp|/etc/gshadow 640 $(id -un):$grp|"
mkfile 660 /etc/gshadow
same "a gshadow file the group can write" "$(sensitive_file_modes "$tmp/root" "$me" "$grp")" "/etc/gshadow 660 $(id -un):$grp"
mkfile 640 /etc/gshadow
mkfile 640 /etc/ssh/ssh_host_ed25519_key
same "an SSH host key the group can read" "$(sensitive_file_modes "$tmp/root" "$me" "$grp")" \
    "/etc/ssh/ssh_host_ed25519_key 640 $(id -un):$grp"
mkfile 600 /etc/ssh/ssh_host_ed25519_key
mkfile 666 /etc/sudoers.d/90-cloud-init-users
same "a sudoers file everyone can write" "$(sensitive_file_modes "$tmp/root" "$me" "$grp")" \
    "/etc/sudoers.d/90-cloud-init-users 666 $(id -un):$grp"
rm "$tmp/root/etc/sudoers.d/90-cloud-init-users"
same "every file mode right again, but another owner than root" "$(sensitive_file_modes "$tmp/root" 0 "$grp" | wc -l | tr -d ' ')" 7
ln -s /etc/hostname "$tmp/root/etc/sudoers.d/link"
same "a symlink is skipped" "$(sensitive_file_modes "$tmp/root" "$me" "$grp")" ""

# --- weak_password_hashes (acc.password_hash, R68) -------------------------------------------------------
cat > "$tmp/shadow" <<'EOF'
root:*:20000:0:99999:7:::
daemon:*:20000:0:99999:7:::
locked:!$1$abc$def:20000:0:99999:7:::
empty::20000:0:99999:7:::
yes:$y$j9T$salt$hash:20000:0:99999:7:::
gost:$gy$j9T$salt$hash:20000:0:99999:7:::
bcrypt:$2b$12$abcdefghijklmnopqrstuuhash:20000:0:99999:7:::
sha512strong:$6$rounds=65536$salt$hash:20000:0:99999:7:::
sha512:$6$salt$hash:20000:0:99999:7:::
sha512few:$6$rounds=10000$salt$hash:20000:0:99999:7:::
sha256:$5$salt$hash:20000:0:99999:7:::
md5:$1$salt$hash:20000:0:99999:7:::
des:abJnggxhB/yWI:20000:0:99999:7:::
nt:$3$$hash:20000:0:99999:7:::
nodollar:$sometext:20000:0:99999:7:::
longid:$averyveryverylongid$salt$hash:20000:0:99999:7:::
EOF
same "weak hashes and their scheme" "$(weak_password_hashes "$tmp/shadow" | tr '\n' '|')" \
    'sha512 sha512-5000|sha512few sha512-10000|sha256 sha256|md5 md5|des des|nt $3$|nodollar unknown|longid unknown|'

# --- sysctl_off (kern.sysctl, kern.sysctl_anssi) ---------------------------------------------------------
sysctl() {   # a fake sysctl -n KEY: the values of a sample server
    case $2 in
        kernel.sysrq) echo 176 ;;
        kernel.kptr_restrict) echo 2 ;;
        kernel.perf_event_paranoid) echo 4 ;;
        net.ipv4.conf.all.rp_filter) echo 2 ;;
        net.ipv4.ip_local_port_range) printf '32768\t65535\n' ;;
        net.ipv4.tcp_rfc1337) echo 0 ;;
        *) echo "sysctl: cannot stat /proc/sys/${2//.//}: No such file or directory" >&2; return 255 ;;
    esac
}
same "values at their want, >= and any-of" \
    "$(sysctl_off "kernel.kptr_restrict >=1" "kernel.perf_event_paranoid >=2" "net.ipv4.conf.all.rp_filter 1|2")" ""
same "a value off, and a missing key skipped" \
    "$(sysctl_off "kernel.sysrq 0" "net.ipv6.conf.all.accept_source_route 0" "net.ipv4.tcp_rfc1337 1" | tr '\n' '|')" \
    "kernel.sysrq=176|net.ipv4.tcp_rfc1337=0|"
same "a tab between two numbers reads as one space" "$(sysctl_off "net.ipv4.ip_local_port_range 32768 65535")" ""
same "another range is reported with one space" "$(sysctl_off "net.ipv4.ip_local_port_range 32768 60999")" \
    "net.ipv4.ip_local_port_range=32768 65535"
unset -f sysctl

# --- fs_walk_issues (kern.sticky_dirs, R54) --------------------------------------------------------------
w="$tmp/walk"
mkdir -p "$w/tmp" "$w/open" "$w/shared/inner" "$w/var/lib/docker/volumes/x" "$w/var/lib/containerd/y" "$w/closed"
chmod 1777 "$w/tmp"; chmod 0777 "$w/open"; chmod 0777 "$w/shared/inner"; chmod 0755 "$w/closed"
chmod 0777 "$w/var/lib/docker/volumes/x" "$w/var/lib/containerd/y"
walk() {   # walk UID: the S lines of a walk of $w, sorted, one per line
    fs_walk_issues "$w" "$1" "$w" | tr '\0' '\n' | sed -n 's/^S //p' | sort
}
same "world-writable folders without the sticky bit; Docker and containerd data left out" "$(walk "$me" | tr '\n' '|')" \
    "$w/open|$w/shared/inner|"
same "a sticky folder not owned by root (UID 0) counts too" "$(walk 0 | tr '\n' '|')" "$w/open|$w/shared/inner|$w/tmp|"
same "every name ends with a NUL (a newline in a name stays one entry)" \
    "$(mkdir "$w/new"$'\n'"line" && chmod 0777 "$w/new"$'\n'"line" && fs_walk_issues "$w" "$me" "$w" | tr -cd '\0' | wc -c | tr -d ' ')" 3

# --- fs_walk_issues (kern.unowned_files, R53) ------------------------------------------------------------
owned() {   # the O lines of a walk of $w, sorted, joined with |
    fs_walk_issues "$w" 0 "$w" | tr '\0' '\n' | sed -n 's/^O //p' | sort | tr '\n' '|'
}
same "files of known users and groups: no O line" "$(owned)" ""
# find looks up only the IDs that getent does not list: one it does not list but the system knows is still known
getent() { case $1 in passwd) echo 'root:x:0:0:root:/root:/bin/sh' ;; group) echo 'root:x:0:' ;; esac; }
same "an ID getent does not list but the system knows: no O line" "$(owned)" ""
getent() { return 2; }
same "getent lists nothing: find looks up every file, no O line" "$(owned)" ""
unset -f getent
# A file whose owner or group has no name, made in a user namespace (ID 5 there is a subordinate ID here), and a folder
# with no owner that holds such a file (a container's bind mount). Skipped where unprivileged user namespaces or
# subordinate IDs are not available. That folder belongs to a subordinate ID: only the namespace's root can empty it.
trap 'unshare --map-auto --map-root-user rm -rf -- "$w/ghostdir" 2>/dev/null; rm -rf "$tmp"' EXIT
if unshare --map-auto --map-root-user sh -c 'touch "$1/ghost" "$1/ghostgrp" && chown 5:5 "$1/ghost" && chown 0:5 "$1/ghostgrp" &&
    mkdir -p "$1/ghostdir/sub" && touch "$1/ghostdir/sub/file" && chown -R 5:5 "$1/ghostdir"' \
    x "$w" 2>/dev/null && ! getent passwd "$(stat -c %u "$w/ghost")" >/dev/null &&
    ! getent group "$(stat -c %g "$w/ghostgrp")" >/dev/null; then
    same "an owner with no name, or only a group with no name: one O line each; a folder with no owner once, not what it holds" \
        "$(owned)" "$w/ghost|$w/ghostdir|$w/ghostgrp|"
    getent() { case $1 in passwd) echo 'root:x:0:0:root:/root:/bin/sh' ;; group) echo 'root:x:0:' ;; esac; }
    same "the same with getent listing only root" "$(owned)" "$w/ghost|$w/ghostdir|$w/ghostgrp|"
    unset -f getent
else
    printf 'skip: no user namespace with subordinate IDs here, so no file without an owner to walk\n'
fi

printf 'ok: the ANSSI BP-028 matchers of server-audit.sh\n'
