# shellcheck shell=bash disable=SC2034,SC2319
# The end-to-end scenarios, in the order an operator meets them on a new server.
# Sourced by tests/e2e/run.sh. Each sc_* function opens a scenario with begin, records
# assertions with check, and closes it with finish.

# id | group | title, in run order
SCENARIO_TABLE='boot|boot|Boot the official cloud image and log in over SSH
audit-fresh|audit|Audit a fresh server: the audit must catch it
preconfig|preconfig|server-preconfig.sh: check, run without Tailscale, check again
prep-dry-run|server-prep|Dry run with the CI config changes nothing
prep-interactive|server-prep|Interactive dry run: answer every question at a terminal
prep-run|server-prep|Real run with the CI config (Coolify, SSH on 822)
ssh-access|ssh|SSH as a user sees it after server-prep
docker-firewall|firewall|Docker vs firewall: a published port stays closed from outside
audit-prepared|audit|Audit the prepared server: 0 FAIL
audit-world-writable|audit|Audit flags a world-writable directory in /etc, not a sticky one, and passes once chmod o-w fixes it
prep-rerun|server-prep|Second run changes nothing
dokploy-overrides|server-prep|The files of the Dokploy Security dialog: the audit and the SSH step warn, the ips step restores the whitelist
firewall-rerun|firewall|Firewall re-run with other answers: only the rules they ask for stay
docker-log-driver|server-prep|Docker log driver journald: the docker step adds no rotation and Docker keeps running; with max-size it fails
panel-ports|firewall|A panel dashboard port in EXTRA_PORTS: the run and the audit warn
openship-paths|server-prep|PANEL=openship: AIDE skips the deploy files, auditd watches the SSH keys
reboot|reboot|Reboot: SSH comes back on 822 and the settings stay
audit-rebooted|audit|Audit after the reboot: still 0 FAIL
preconfig-after|preconfig|server-preconfig.sh --check on the finished server
rollback|ssh|rollback.sh from the console: SSH back on port 22 and allowed in UFW'
SCENARIOS=()
declare -A SC_TITLE_OF=() SC_GROUP_OF=()
while IFS='|' read -r _id _group _title; do
    SCENARIOS+=("$_id"); SC_GROUP_OF[$_id]=$_group; SC_TITLE_OF[$_id]=$_title
done <<<"$SCENARIO_TABLE"
unset _id _group _title

VM_REPO=/home/ops/server-prep   # where the operator copied the repo
VM_CFG=/home/ops/ci.cfg         # tests/e2e/ci.cfg plus the keys of this run
# Where the Openship API keeps SSH keys (OPENSHIP_KEY_DIRS in server-prep.sh, issue #54)
OPENSHIP_KEY_DIRS="/etc/openship/ssh-keys /var/lib/openship/ssh-keys /var/lib/openship/host-ssh"
OPENSHIP_PATHS=0                # 1 once openship-paths has re-run aide and auditd with PANEL=openship
UPDATE_SINCE=""                 # the VM's clock (epoch) when the last real run with the update step began (mark_update_step)
PRECONFIG_HOST=""               # set once preconfig renamed the VM: the reboot checks the name stays (issue #81)
# What Dokploy 0.31's server Security dialog writes when its SSH and Fail2ban tabs are saved on a
# prepared server (issue #204, from Dokploy's server-security.ts), with an example address for the
# Dokploy host. The SSH tab starts from sshd -T and refuses PermitRootLogin no for a root connection.
DOKPLOY_SSHD='# Managed by Dokploy
PasswordAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin prohibit-password
MaxAuthTries 3'
DOKPLOY_JAIL='# Managed by Dokploy
[DEFAULT]
bantime = 3600
findtime = 600
maxretry = 5
ignoreip = 127.0.0.1/8 ::1 203.0.113.5
banaction = nftables
banaction_allports = nftables[type=allports]

[sshd]
enabled = true
port = 822

[dokploy-manual]
enabled = true
filter =
backend = polling
logpath = /dev/null
banaction = %(banaction_allports)s
bantime = -1'

# --------------------------------------------------------------------------- helpers

wait_apt_idle() {   # boot-time apt runs make package lists move under a dry run
    # Not "unattended-upgr": that name also matches unattended-upgrade-shutdown, which waits
    # for the shutdown signal all the time. The apt-daily units cover unattended upgrades.
    SSH_LIMIT=660 as_root 'for i in $(seq 1 120); do
        systemctl is-active -q apt-daily.service apt-daily-upgrade.service ||
            pgrep -x "apt|apt-get|dpkg" >/dev/null || exit 0
        sleep 5
    done; exit 1'
}

settle_listchanges() {   # run apt-listchanges' one-time job before a dry run's first snapshot
    # Debian 13's apt-listchanges.timer fires on the hour, and its service disables the timer
    # once it has filled its database. When the hour falls inside a dry run, the unit list
    # moves and the "nothing changed" check fails. Systems without the timer skip this.
    # The service is Type=oneshot, so "systemctl start" returns only after its ExecStartPost
    # has disabled the timer: the first snapshot already sees the timer disabled.
    local st
    SSH_LIMIT=300 as_root 'systemctl is-enabled -q apt-listchanges.timer 2>/dev/null || exit 0
        systemctl start apt-listchanges.service' 2>&1 | log_to > /dev/null
    st=${PIPESTATUS[0]}
    # never fails the scenario, but a timeout leaves the job running and the race can come back
    [[ $st -eq 0 ]] || printf 'settle_listchanges: apt-listchanges.service failed or timed out (status %s)\n' "$st" | log_to > /dev/null
}

snapshot() {   # what a dry run must not change: files under /etc, packages, enabled units
    as_root 'find /etc -xdev -type f ! -name "*.cache" -print0 | sort -z | xargs -0 sha256sum
        dpkg-query -W -f "pkg \${Package} \${Version}\n"
        systemctl list-unit-files --no-legend --no-pager | awk "\$2 != \"transient\"" | sort'
}

check_unchanged() {   # check_unchanged BEFORE_FILE: compare a new snapshot with BEFORE_FILE
    local before="$1" after="$WORK/snap-after" d
    wait_apt_idle
    snapshot > "$after"
    d="$(diff "$before" "$after")"
    if [[ -n "$d" ]]; then
        printf '%s\n' "--- changes under /etc, in packages or units:" "$d" >> "$OUT/$SC_ID.log"
    fi
    [[ -z "$d" ]]
    check "nothing changed under /etc, in packages or in enabled units" $? \
        "$(grep -c '^[<>]' <<<"$d") line(s) differ, see the log"
}

report_steps() {   # report_steps FILE: the "What was done" table of a prep report as JSON
    local ids
    # step id for each title, from the run_step lines of server-prep.sh
    ids="$(sed -nE 's/^ *run_step ([a-z]+) +"([^"]+)".*/\2\t\1/p' "$REPO_DIR/server-prep.sh")"
    awk '/^## What was done/{on=1; next} on && /^## /{on=0} on && /^\| [0-9]+ \|/' "$1" |
        awk -F' \\| ' '{print $2 "\t" $3}' |
        jq -R -s --arg ids "$ids" '
            ($ids | split("\n") | map(select(length > 0) | split("\t") | {(.[0]): .[1]}) | add) as $map
            | split("\n") | map(select(length > 0) | split("\t")
            | {step: ($map[.[0]] // .[0]), label: .[0], result: .[1]})'
}

steps_moved() {   # steps_moved STEPS_JSON [STEP]: "step RESULT, ..." for each step of a report_steps list
    # that is not OK (already) or SKIPPED, leaving out STEP when it is CHANGED
    jq -r --arg allowed "${2:-}" '[.[] | select(.result != "OK (already)" and .result != "SKIPPED")
        | select(.step != $allowed or .result != "CHANGED") | "\(.step) \(.result)"] | join(", ")' "$1"
}

pkg_versions() {   # the installed packages, one "name version" line each
    as_root 'dpkg-query -W -f "\${db:Status-Abbrev} \${binary:Package} \${Version}\n"' < /dev/null 2>/dev/null |
        awk '$1 == "ii" {print $2, $3}'
}

pkg_moves() {   # pkg_moves BEFORE AFTER: what changed between two pkg_versions lists, one line each:
    # "upgraded NAME OLD NEW" (a new version: full-upgrade only goes up), "installed NAME VERSION"
    # or "removed NAME VERSION". Fails when a list is empty: it was not read. A release that adds a
    # new package (a new kernel package pulled by linux-image-generic) shows as "installed", so
    # update_upgrades_only still fails the scenario for it.
    # Versions compare as strings: as numbers, 1.1 and 1.10 (or 2.0 and 2.00) would be equal.
    [[ -s $1 && -s $2 ]] || return 1
    awk 'NR == FNR {old[$1] = $2; next}
        {seen[$1] = 1
         if (!($1 in old)) print "installed", $1, $2
         else if ((old[$1] "") != ($2 "")) print "upgraded", $1, old[$1], $2}
        END {for (p in old) if (!(p in seen)) print "removed", p, old[p]}' "$1" "$2" | LC_ALL=C sort -k2,2
}

update_upgrades_only() {   # update_upgrades_only REPORT_JSON BEFORE AFTER: true when the update step's only
    # change was upgrading packages installed before the run (BEFORE and AFTER from pkg_versions), and
    # prints them as "name old -> new, ...". "N package(s) upgraded" is the note step_update writes then;
    # a package it installs, a new timezone or a package the upgrade adds or removes makes it false.
    local moves
    jq -e '[.steps[]? | select(.name == "update")] | length == 1 and .[0].result == "changed"
        and (.[0].details | test("^[0-9]+ package\\(s\\) upgraded$"))' "$1" > /dev/null 2>&1 || return 1
    moves="$(pkg_moves "$2" "$3")" || return 1
    [[ -n $moves ]] || return 1
    grep -qv '^upgraded ' <<<"$moves" && return 1
    awk '{printf "%s%s %s -> %s", (NR > 1 ? ", " : ""), $2, $3, $4} END {print ""}' <<<"$moves"
}

run_prep() {   # run_prep NAME ARGS...: run server-prep.sh as the operator would, keep its report
    local name="$1" rc report b via="$CHANNEL"
    shift
    SSH_LIMIT=2400 as_root "cd $VM_REPO && ./server-prep.sh $*" < /dev/null 2>&1 | log_to > /dev/null
    rc=${PIPESTATUS[0]}
    # port 22 may be the tarpit now
    [[ $CHANNEL == ops ]] && use_new_port
    report="$(as_root 'ls -t /root/server-prep-reports/server-prep-report-*.md 2>/dev/null | head -1')"
    PREP_REPORT=""
    if [[ -n "$report" ]] && fetch_file "$report" "$name-report.md"; then
        PREP_REPORT="$OUT/$name-report.md"
        attach "$name-report.md"
    fi
    # the JSON copy of the report, same name ending in .json (issue #15)
    PREP_JSON="" PREP_JSON_MODE=""
    if [[ -n "$report" ]] && fetch_file "${report%.md}.json" "$name-report.json"; then
        PREP_JSON="$OUT/$name-report.json"
        PREP_JSON_MODE="$(as_root "stat -c %a $(printf '%q' "${report%.md}.json")" 2>/dev/null)"
        attach "$name-report.json"
    fi
    # through sudo, both copies also go to the operator's home, written as ops
    PREP_VIA="$via" PREP_HOME=""
    if [[ $via == ops && -n "$report" ]]; then
        b="$(printf '%q' "${report##*/}")"; b="${b%.md}"
        PREP_HOME="$(as_root "stat -c '%U %a' ~ops/$b.md ~ops/$b.json &&
            cmp -s $(printf '%q' "${report%.md}.json") ~ops/$b.json && echo same" 2>/dev/null | paste -sd' ')"
    fi
    return "$rc"
}

check_prep_json() {   # check_prep_json MODE: the JSON report of the last run_prep, MODE applied or dry-run
    local mode="$1" want got
    [[ -n "$PREP_JSON" ]]; check "the JSON report is written next to the Markdown one" $?
    [[ -n "$PREP_JSON" ]] || return
    check_eq "the JSON report is root only (mode 600)" "$PREP_JSON_MODE" 600
    if [[ $PREP_VIA == ops ]]; then
        check_eq "the report copies in ~ops belong to ops, mode 600, and the JSON one matches" \
            "$PREP_HOME" "ops 600 ops 600 same"
    fi
    jq -e . "$PREP_JSON" > /dev/null 2>&1; check "the JSON report is valid JSON" $?
    check_eq "the JSON report's mode is $mode" "$(jq -r .mode "$PREP_JSON" 2>/dev/null)" "$mode"
    jq -e '(.steps | length > 0)
        and all(.steps[].result; IN("changed", "already_ok", "skipped", "failed", "would_change"))' \
        "$PREP_JSON" > /dev/null 2>&1
    check "every step result in the JSON report is a stable value" $? \
        "$(jq -r '[.steps[].result] | unique | join(", ")' "$PREP_JSON" 2>/dev/null)"
    if [[ -n "$PREP_REPORT" ]]; then
        want="$(report_steps "$PREP_REPORT" | jq -r '[.[].step] | join(" ")')"
        got="$(jq -r '[.steps[].name] | join(" ")' "$PREP_JSON" 2>/dev/null)"
        check_eq "the JSON report lists the same steps as the Markdown one" "$got" "$want"
    fi
}

run_audit() {   # run_audit NAME: server-audit.sh as root, JSON kept as audit-NAME.json
    local name="$1" rc
    SSH_LIMIT=600 as_root "mkdir -p /var/tmp/e2e && cd $VM_REPO && bash ./server-audit.sh --no-color --no-network \
        --txt /var/tmp/e2e/audit-$name.txt --json /var/tmp/e2e/audit-$name.json" < /dev/null 2>&1 | log_to > /dev/null
    rc=${PIPESTATUS[0]}
    AUDIT_JSON=""
    [[ -s "$WORK/audits.json" ]] || echo '{}' > "$WORK/audits.json"
    if fetch_file "/var/tmp/e2e/audit-$name.json" "audit-$name.json" && jq -e .summary "$OUT/audit-$name.json" >/dev/null 2>&1; then
        AUDIT_JSON="$OUT/audit-$name.json"
        fetch_file "/var/tmp/e2e/audit-$name.txt" "audit-$name.txt"
        attach "audit-$name.txt" "audit-$name.json"
        jq --arg n "$name" --slurpfile a "$AUDIT_JSON" '.[$n] = ($a[0].summary + {score: $a[0].score})' \
            "$WORK/audits.json" > "$WORK/audits.tmp" && mv "$WORK/audits.tmp" "$WORK/audits.json"
    fi
    return "$rc"
}

audit_status() {   # audit_status ID: status of one check in the last audit, "absent" if not run
    jq -r --arg id "$1" '[.checks[] | select(.id == $id) | .status] | first // "absent"' "$AUDIT_JSON"
}

audit_message() {   # audit_message ID: message of one check in the last audit, "absent" if not run
    jq -r --arg id "$1" '[.checks[] | select(.id == $id) | .message] | first // "absent"' "$AUDIT_JSON"
}

check_audit_clean() {   # 0 FAIL, and the checks a prepared server must pass
    local id st
    [[ -n "$AUDIT_JSON" ]]; check "the audit writes a JSON report" $?
    [[ -n "$AUDIT_JSON" ]] || return
    # the documented format (issue #16): schema_version, and the schema when the host has Python's jsonschema
    check_eq "the audit JSON has schema_version 1" "$(jq .schema_version "$AUDIT_JSON")" 1
    if python3 -I -c 'import jsonschema' 2>/dev/null; then
        python3 -I -c 'import json,sys,jsonschema; jsonschema.validate(json.load(open(sys.argv[2])), json.load(open(sys.argv[1])))' \
            "$REPO_DIR/docs/schemas/server-audit.schema.json" "$AUDIT_JSON" 2>&1 | log_to > /dev/null
        check "the audit JSON matches docs/schemas/server-audit.schema.json" "${PIPESTATUS[0]}"
    else
        printf 'skip: schema validation (python3 jsonschema missing)\n' | log_to > /dev/null
    fi
    check_eq "0 FAIL" "$(jq .summary.fail "$AUDIT_JSON")" 0
    check_eq "the audit exits 0" "$1" 0
    for id in ssh.root_login ssh.password_auth ssh.port ssh.max_auth ssh.allow_users ssh.dropin_override fw.status \
        fw.docker_bypass net.exposure net.sensitive_ports ips.fail2ban ips.crowdsec ips.crowdsec_bouncer ips.f2b_sshd_jail ips.f2b_ignoreip \
        upd.unattended upd.third_party upd.repo_keys acc.sudo_log acc.password_policy acc.password_dict kern.sysctl mon.auditd \
        mon.rkhunter mon.rkhunter_config dock.log_rotation res.swap panel.root_key \
        acc.session_timeout acc.service_accounts acc.sensitive_files acc.password_hash kern.sysctl_anssi kern.sticky_dirs \
        kern.world_writable; do
        st="$(audit_status "$id")"
        check_eq "$id passes" "$st" PASS
    done
    # the VM has no battery and server-preconfig.sh masks sleep on every server, so a sys.laptop line
    # here would be the false positive its gate prevents; ci.cfg also has TELEGRAM_ENABLE=no and no cloudflared
    for id in sys.laptop mon.telegram panel.cloudflared; do
        check_eq "$id is absent (step not used in ci.cfg)" "$(audit_status "$id")" absent
    done
    # run_audit passes --no-network: the release check must skip GitHub and stay INFO
    check_eq "upd.server_prep is INFO without network" "$(audit_status upd.server_prep)" INFO
}

check_regressions() {   # the "hard-won gotchas" of AGENTS.md that a reboot or a re-run can undo
    local v
    v="$(as_root 'sysctl -n net.ipv4.conf.all.log_martians')"
    check_eq "net.ipv4.conf.all.log_martians is 1 (UFW's sysctl.conf can reset it)" "$v" 1
    v="$(as_root 'sysctl -n fs.suid_dumpable')"
    check_eq "fs.suid_dumpable is 0 (apport can reset it)" "$v" 0
    as_root '! grep -qs "log_martians=0" /etc/ufw/sysctl.conf'
    check "/etc/ufw/sysctl.conf does not turn log_martians off" $?
    as_root 'iptables -S DOCKER-USER 2>/dev/null | grep -q ufw-user-forward'
    check "the DOCKER-USER chain sends traffic through UFW (ufw-docker)" $?
    # Issue #255: Docker forwards ports published on a network with IPv6 through ip6tables, and
    # ufw-docker's IPv6 block (after6.rules) names its jumps ufw6-*. UFW loads it only with IPV6=yes.
    if as_root 'ip6tables -S DOCKER-USER >/dev/null 2>&1'; then
        as_root 'ip6tables -S DOCKER-USER | grep -q -- "-j ufw6-user-forward"'
        check "the IPv6 DOCKER-USER chain sends traffic through UFW (ufw-docker)" $?
    fi
    # Issue #70: the installed crowdsec and docker-ce come from their vendor's repository and are pinned at 900,
    # whatever their version string says (a distro crowdsec 1.4.6-10.1 has no ubuntu, deb or esm in it). apt shows a
    # package pin on the installed version's line (" *** 1.8.2 900"), not on the repository line below it.
    local installed_from='/^ \*\*\* / { i = 1; p = $3; next } /^     [^ ]/ { i = 0 } i && index($0, t) { f = 1 }
        END { exit !(f && p == 900) }'
    v="$(as_root 'dpkg-query -W -f "\${Version}" crowdsec 2>/dev/null')"
    as_root "apt-cache policy crowdsec | awk -v t=packagecloud.io/crowdsec/crowdsec/ '$installed_from'"
    check "CrowdSec comes from packagecloud, pinned at 900, not an old distro or ESM build" $? "version '$v'"
    v="$(as_root 'dpkg-query -W -f "\${Version}" docker-ce 2>/dev/null')"
    as_root "apt-cache policy docker-ce | awk -v t=download.docker.com/linux/ '$installed_from'"
    check "Docker CE comes from download.docker.com, pinned at 900" $? "version '$v'"
    # the names of Docker's guide and of CrowdSec's install script, so a source they left names the same key
    as_root 'test -s /etc/apt/keyrings/docker.asc && test -s /etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.gpg'
    check "the Docker and CrowdSec keys are checked into /etc/apt/keyrings" $?
    as_root 'ss -Hltn "sport = :8091" | grep -q LISTEN'
    check "the CrowdSec API listens on 8091, away from Traefik's 8080" $?
    as_root 'test -e /var/cache/cracklib/cracklib_dict.pwd'
    check "the cracklib dictionary exists, so passwd works" $?
    if as_root 'sudo --version 2>/dev/null | head -1 | grep -q sudo-rs'; then
        as_root '! grep -rqs "^Defaults.*logfile" /etc/sudoers /etc/sudoers.d'
        check "sudo-rs: no Defaults logfile line, which it rejects" $?
    else
        as_root 'grep -rqs "^Defaults.*logfile" /etc/sudoers /etc/sudoers.d && visudo -c >/dev/null'
        check "sudo logs to a file and visudo accepts the config" $?
    fi
    if as_root 'systemctl cat apport.service >/dev/null 2>&1'; then
        v="$(as_root 'systemctl is-active apport.service')"
        [[ "$v" != active ]]
        check "apport is not running" $? "$v"
    fi
}

wait_services() {   # what the audit needs settled: services up, AIDE's first database, a calm CPU
    SSH_LIMIT=1500 as_root 'for i in $(seq 1 60); do
        systemctl is-active -q docker crowdsec crowdsec-firewall-bouncer && break; sleep 5; done
        # [a]: the pattern must not match the command line of this very shell
        for i in $(seq 1 180); do pgrep -f "[a]ideinit|[a]ide --init" >/dev/null || break; sleep 5; done
        for i in $(seq 1 36); do
            awk -v n="$(nproc)" "{exit !(\$1 < 0.7 * n)}" /proc/loadavg && break; sleep 5; done
        true' < /dev/null
}

mark_update_step() {   # right before a real run whose update step runs: catch_up_security compares with this time
    UPDATE_SINCE="$(as_root 'date +%s' < /dev/null 2>/dev/null)"
    [[ $UPDATE_SINCE =~ ^[0-9]+$ ]] || UPDATE_SINCE=""
}

security_updates() {   # what the audit's upd.security counts: the Inst lines of apt-get -s dist-upgrade whose new
    # version comes from a security suite, read from the package lists as they are (no apt-get update)
    as_root 'LC_ALL=C apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null' < /dev/null 2>/dev/null |
        grep '^Inst ' | grep -i security
}

security_index_time() {   # when the archive published the security index the package lists hold (epoch): apt
    # gives each InRelease file the server's Last-Modified time, not the time it fetched it
    as_root 'find /var/lib/apt/lists -maxdepth 1 -type f \( -name "*security*_InRelease" -o -name "*security*_Release" \) \
        -printf "%T@\n"' < /dev/null 2>/dev/null | cut -d. -f1 | grep -E '^[0-9]+$' | sort -n | tail -1
}

inst_moves() {   # inst_moves: "name old -> new, ..." from Inst lines on stdin ("name new" for a package not installed)
    awk '{v = $3; sub(/^\[/, "", v); sub(/\]$/, "", v)
          if ($3 ~ /^\[/) { n = $4; sub(/^\(/, "", n); s = $2 " " v " -> " n } else { sub(/^\(/, "", v); s = $2 " " v }
          printf "%s%s", (NR > 1 ? ", " : ""), s} END {print ""}'
}

# Issue #246: a security update the archive publishes while the tests run (Ubuntu's python3-jwt
# between prep-run's full-upgrade and audit-prepared) shows in the audit once a later apt-get update
# (the docker, ips and telegraf steps, apt-daily) reads it, and upd.security FAILs. The audit is right,
# but server-prep never saw that update. Before an audit that must have 0 FAIL, this reads the pending
# security updates as the audit does. When the security index in the package lists was published
# after the last update step began, they may be new: it upgrades those packages only, with the same
# lists, and names them in a note. Otherwise the update step saw them: the check fails and the audit
# keeps its FAIL. The scenario log keeps both lists either way.
# Two limits. The time is the whole security index's, not each package's: once the suite publishes
# anything after the update step began, every pending security update counts as new, even one the
# update step failed to upgrade, and the scenario passes with a note naming it. And if a mirror gave
# the update step an older index than the one a later apt-get update got, published before the step
# began, the scenario fails although the step never saw the update; a second run passes.
catch_up_security() {
    local pending index since="$UPDATE_SINCE" rc after
    wait_apt_idle   # an apt-daily run may be refreshing the lists or installing the same updates
    pending="$(security_updates)"
    if [[ -z $pending ]]; then
        printf 'security updates pending before the audit: none\n' >> "$OUT/$SC_ID.log"
        check "every security update pending before the audit came out after the update step began" 0
        return 0
    fi
    index="$(security_index_time)"
    printf 'security updates pending before the audit (package lists as the runs left them):\n%s\n' "$pending" >> "$OUT/$SC_ID.log"
    printf 'the security index in the lists was published at %s, the last update step began at %s (epoch)\n' \
        "${index:-unknown}" "${since:-unknown}" >> "$OUT/$SC_ID.log"
    if [[ -z $since || -z $index ]]; then
        check "every security update pending before the audit came out after the update step began" 1 \
            "cannot tell (no update step time or no security index time): $(inst_moves <<<"$pending")"
        return 1
    fi
    if ((index <= since)); then
        check "every security update pending before the audit came out after the update step began" 1 \
            "the update step saw $(inst_moves <<<"$pending")"
        return 1
    fi
    check "every security update pending before the audit came out after the update step began" 0
    SSH_LIMIT=1200 as_root "DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -y -q -o DPkg::Lock::Timeout=600 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        install --only-upgrade $(awk '{print $2}' <<<"$pending" | paste -sd' ')" < /dev/null 2>&1 | log_to > /dev/null
    rc=${PIPESTATUS[0]}
    after="$(security_updates)"
    printf 'security updates pending after the test upgraded them: %s\n' "${after:-none}" >> "$OUT/$SC_ID.log"
    check_eq "the test's upgrade of the security updates published since then exits 0" "$rc" 0
    # An upgrade can exit 0 and still leave one pending: a held package, or one that is not
    # installed, which --only-upgrade skips. Fail here with its name rather than later on "0 FAIL".
    [[ -z $after ]]
    check "no security update is pending after the test's upgrade" $? "$(inst_moves <<<"$after")"
    [[ $rc -eq 0 && -z $after ]] || return 1
    note "security update(s) published after the update step began, upgraded by the test before the audit: $(inst_moves <<<"$pending")"
}

check_tarpit() {   # where the endlessh package exists, the tarpit must really listen on 22
    if ! as_root 'systemctl cat endlessh.service >/dev/null 2>&1'; then
        printf 'endlessh is not installed on this release\n' >> "$OUT/$SC_ID.log"
        return 0
    fi
    as_root 'systemctl is-active -q endlessh && ss -Hltn "sport = :22" | grep -q LISTEN'
    check "the endlessh tarpit is running on port 22" $? "$(as_root 'systemctl is-active endlessh; journalctl -u endlessh -n 3 --no-pager -o cat' 2>&1 | tr '\n' ' ' | head -c 300)"
}

plant_port_line() {   # an active Port line in another drop-in, as some provider images ship (issue #72)
    # One place only: the rollback scenario restores it, and two identical lines would make sshd
    # listen twice on 22. Does nothing once the file exists.
    as_root 'f=/etc/ssh/sshd_config.d/10-e2e-port.conf; test -e "$f" || printf "Port 22\n" > "$f"' < /dev/null
}

UFW_ADDED=""   # the last "ufw show added" of firewall-rerun
ufw_added_has() { grep -qxF -- "ufw $1" <<<"$UFW_ADDED"; }   # ufw_added_has RULE: UFW has that rule

no_ssh_banner() {   # no_ssh_banner PORT: true when the port gives no SSH greeting (closed or tarpit)
    local line=""
    { exec 3<>"/dev/tcp/127.0.0.1/$1"; } 2>/dev/null || return 0
    IFS= read -r -t 12 line <&3
    exec 3<&- 3>&-
    [[ "$line" != SSH-* ]]
}

# --------------------------------------------------------------------------- scenarios

sc_boot() {
    begin boot
    local img=0
    # image_get's status, not the file: after a failed download the old cached image is still there
    image_get >> "$OUT/$SC_ID.log" 2>&1 || img=1
    check "the image matches its published checksum" "$img" "${IMAGE_CHECKSUM:-none}"
    ((img == 0)) || { finish; return 1; }
    make_keys && make_seed
    vm_start >> "$OUT/$SC_ID.log" 2>&1
    vm_running; check "QEMU starts the VM ($ACCEL)" $?
    vm_running || { finish; return 1; }
    wait_ssh ops ops "$P22" "$BOOT_TIMEOUT"
    check "the cloud-init user logs in over SSH on port 22" $?
    if ! ssh_as ops ops "$P22" true 2>/dev/null; then finish; return 1; fi
    local st
    SSH_LIMIT=900 ssh_as ops ops "$P22" 'cloud-init status --wait' 2>&1 | log_to > /dev/null
    st=${PIPESTATUS[0]}
    [[ $st -eq 0 || $st -eq 2 ]]; check "cloud-init finishes" $? "exit $st"
    VM_OS_RELEASE="$(ssh_as ops ops "$P22" '. /etc/os-release && echo "$PRETTY_NAME"')"
    VM_KERNEL="$(ssh_as ops ops "$P22" 'uname -r')"
    copy_repo; check "the operator copies the repo to the server" $?
    { cat "$E2E_DIR/ci.cfg"
      printf 'ADMIN_PUBKEY="%s"\nPANEL_PUBKEY="%s"\n' "$(cat "$WORK/keys/admin.pub")" "$(cat "$WORK/keys/panel.pub")"
    } | ssh_as ops ops "$P22" "cat > $VM_CFG"
    check "the test config is on the server" $?
    VM_UP=1
    finish
}

sc_audit_fresh() {
    begin audit-fresh
    local rc id
    run_audit fresh; rc=$?
    check_eq "the audit exits 1" "$rc" 1
    [[ -n "$AUDIT_JSON" ]]; check "the audit writes a JSON report" $?
    if [[ -n "$AUDIT_JSON" ]]; then
        for id in fw.status ips.any acc.password_policy kern.sysctl ssh.password_auth; do
            check_eq "$id fails" "$(audit_status "$id")" FAIL
        done
    fi
    finish
}

# server-preconfig.sh pings 1.1.1.1. Cloud runners often block ICMP, so that one FAIL is
# accepted when the VM can't ping but reaches the internet over HTTPS.
preconfig_fails() {   # preconfig_fails LOG: the FAIL lines that are not explained by blocked ICMP
    local fails
    fails="$(ansi_strip < "$1" | grep -E '^  FAIL ' || true)"
    if [[ $NO_ICMP -eq 1 ]]; then fails="$(grep -v 'no internet (ping 1.1.1.1)' <<<"$fails" || true)"; fi
    printf '%s' "$fails"
}

sc_preconfig() {
    begin preconfig
    local rc fails host line out log="$WORK/preconfig.out"
    if as_root 'ping -c1 -W3 1.1.1.1 >/dev/null 2>&1'; then NO_ICMP=0; else NO_ICMP=1; fi
    as_root 'curl -fsS -o /dev/null --max-time 20 https://deb.debian.org/'
    check "the VM reaches the internet over HTTPS" $? "ICMP blocked: $NO_ICMP"
    as_root "cd $VM_REPO && ./server-preconfig.sh --check --user ops" < /dev/null > "$log" 2>&1
    rc=$?; log_to < "$log" > /dev/null
    grep -q '== Result ==' "$log"; check "--check on a fresh server prints its result (exit $rc)" $?
    SSH_LIMIT=900 as_root "cd $VM_REPO && ./server-preconfig.sh --hostname e2e-web-01 --user ops --no-tailscale --yes" \
        < /dev/null > "$log" 2>&1
    rc=$?; log_to < "$log" > /dev/null
    fails="$(preconfig_fails "$log")"
    [[ -z "$fails" ]]; check "a run without Tailscale reports no FAIL" $? "${fails//$'\n'/; }"
    as_root "cd $VM_REPO && ./server-preconfig.sh --check --user ops" < /dev/null > "$log" 2>&1
    rc=$?; log_to < "$log" > /dev/null
    fails="$(preconfig_fails "$log")"
    [[ -z "$fails" ]]; check "--check after the run reports no FAIL" $? "${fails//$'\n'/; }"
    host="$(as_root 'hostname')"
    check_eq "the hostname is e2e-web-01" "$host" e2e-web-01
    [[ $host == e2e-web-01 ]] && PRECONFIG_HOST=$host
    # issue #81: /etc/hosts maps the new name, and cloud-init will not put the VM's name back at boot.
    # The OK line, not the drop-in file: an image whose stock config is already safe gets no drop-in.
    line="$(as_root "awk '\$1 == \"127.0.1.1\"' /etc/hosts")"
    [[ " $line " == *[[:space:]]e2e-web-01[[:space:]]* ]]
    check "/etc/hosts maps e2e-web-01 on 127.0.1.1" $? "${line//$'\n'/; }"
    out="$(ansi_strip < "$log")"
    grep -q '^  OK    cloud-init keeps the hostname and /etc/hosts at boot' <<<"$out"
    check "--check: cloud-init keeps the hostname and /etc/hosts at boot" $? \
        "$(grep -m1 'cloud-init' <<<"$out" || true)"
    finish
}

sc_prep_dry_run() {
    begin prep-dry-run
    local rc
    wait_apt_idle
    settle_listchanges
    plant_port_line   # before the snapshot: the dry run must leave it alone
    snapshot > "$WORK/snap-before"
    run_prep dry-run --config "$VM_CFG" --yes --dry-run; rc=$?
    check_eq "the dry run exits 0" "$rc" 0
    grep -q 'WOULD CHANGE' "$OUT/$SC_ID.log"; check "the plan lists steps that would change" $?
    check_prep_json dry-run
    check_unchanged "$WORK/snap-before"
    finish
}

sc_prep_interactive() {
    begin prep-interactive
    local rc unanswered
    wait_apt_idle
    settle_listchanges
    snapshot > "$WORK/snap-before"
    interact "$OUT/prep-interactive-screen.log" ops ops "$P22" "cd $VM_REPO && sudo ./server-prep.sh --dry-run"
    rc=$?
    attach prep-interactive-screen.log
    check_eq "the interactive dry run exits 0" "$rc" 0
    grep -q '\[e2e\] answered "y" to: Proceed?' "$OUT/prep-interactive-screen.log"
    check "the plan is shown and confirmed" $?
    unanswered="$(grep -c '^\[e2e\] kept the default for' "$OUT/prep-interactive-screen.log")"
    printf 'questions left at their default: %s\n' "$unanswered" >> "$OUT/$SC_ID.log"
    grep -q 'Mode .*DRY-RUN' "$OUT/prep-interactive-screen.log"; check "the plan says DRY-RUN" $?
    check_unchanged "$WORK/snap-before"
    finish
}

sc_prep_run() {
    begin prep-run
    local rc failed v
    plant_port_line   # also here: --only ssh-access skips prep-dry-run
    mark_update_step
    run_prep first --config "$VM_CFG" --yes; rc=$?
    check_eq "server-prep.sh exits 0" "$rc" 0
    [[ -n "$PREP_REPORT" ]]; check "the report is written" $?
    if [[ -n "$PREP_REPORT" ]]; then
        report_steps "$PREP_REPORT" > "$WORK/steps-first.json"
        failed="$(jq -r '[.[] | select(.result == "FAILED") | .step] | join(", ")' "$WORK/steps-first.json")"
        [[ -z "$failed" ]]; check "no step FAILED" $? "$failed"
    fi
    check_prep_json applied
    # issue #65: with --yes, an automatic login check replaces the operator's test before the old port closes
    if [[ -n "$PREP_JSON" ]]; then
        v="$(jq -r '.steps[] | select(.name == "ssh") | .details' "$PREP_JSON" 2>/dev/null)"
        [[ $v == *'automatic login check passed'* && $v == *'old SSH port(s) 22 closed'* ]]
        check "the SSH step reports the automatic login check passed, then closes port 22" $? "${v:0:300}"
    fi
    v="$(as_root "ss -Hltnp | awk '/\"sshd\"/ {p=\$4; sub(/.*:/, \"\", p); print p}' | sort -u | paste -sd' ' -" < /dev/null)"
    check_eq "sshd listens on 822 only" "$v" 822
    v="$(as_root 'systemctl list-timers --all --no-legend "server-prep-ssh-rollback-*" && echo listed' < /dev/null 2>&1)"
    [[ $v == listed ]]; check "no SSH rollback timer is left armed" $? "${v:0:300}"
    # issue #54: the Openship paths are only for PANEL=openship (this run uses coolify)
    as_root 'f=/etc/aide/aide.conf.d/99_server-prep; r=/etc/audit/rules.d/50-server-prep.rules
        test -f "$f" && test -f "$r" && ! grep -qiE "openship|openresty|letsencrypt" "$f" "$r"' < /dev/null
    check "a Coolify run adds no Openship lines to AIDE or auditd" $?
    # ANSSI BP-028 R33 and R73: every kernel module load is logged, and on x86_64 the 32-bit admin root commands too
    v="$(as_root 'uname -m; auditctl -l' < /dev/null 2>&1)"
    [[ $v == *'finit_module'*'key=modules'* && ($v != x86_64* || $v == *'arch=b32 -S execve,execveat'*'key=admin_root_cmd'*) ]]
    check "auditd loads the kernel module syscall rules and, on x86_64, the 32-bit admin root command rule" $? "${v:0:600}"
    # ANSSI BP-028 R32: a login shell gets the idle timeout of SESSION_TIMEOUT (900 s by default)
    # bash -i with no terminal warns about job control on stderr: only stdout counts
    v="$(as_root 'bash -lic "echo \${TMOUT:-unset}" 2>/dev/null' < /dev/null)"
    check_eq "an interactive bash login shell gets TMOUT=900 from /etc/profile.d/server-prep-timeout.sh" "$v" 900
    v="$(as_root 'bash -lc "echo \${TMOUT:-unset}"' < /dev/null 2>&1)"
    check_eq "a bash login shell that is not interactive (scripts) gets no TMOUT" "$v" unset
    # issue #256: rkhunter's package scans only from cron, and Debian's cloud images have no cron
    v="$(as_root 'if test -x /usr/sbin/cron || test -x /usr/sbin/anacron; then echo cron
        else systemctl is-enabled server-prep-rkhunter.timer; fi' < /dev/null 2>&1)"
    [[ $v == cron || $v == enabled ]]
    check "rkhunter's daily scan is scheduled (cron, or server-prep-rkhunter.timer without cron)" $? "${v:0:200}"
    if [[ $v == enabled ]]; then
        v="$(SSH_LIMIT=900 as_root 'n=$(grep -cs "Start date" /var/log/rkhunter.log); systemctl start server-prep-rkhunter.service
            m=$(grep -cs "Start date" /var/log/rkhunter.log); echo $((${m:-0} - ${n:-0}))' < /dev/null 2>&1)"
        check_eq "server-prep-rkhunter.service runs one rkhunter scan (/var/log/rkhunter.log)" "$v" 1
    fi
    # issue #257: the step's settings give no warning on a clean server. rkhunter reads PermitRootLogin only from
    # /etc/ssh/sshd_config (here the panel's Match block), and systemd leaves hidden files in /etc.
    v="$(SSH_LIMIT=900 as_root 'rkhunter --check --skip-keypress --report-warnings-only --nocolors 2>&1
        echo "rkhunter exit $?"' < /dev/null 2>&1)"
    [[ $v == *'rkhunter exit '* && $v != *'Hidden file found'* && $v != *PermitRootLogin* ]]
    check "rkhunter --check gives no hidden-file or PermitRootLogin warning" $? "${v:0:400}"
    [[ $CHANNEL == root ]] && PREP_DONE=1
    [[ $PREP_DONE -eq 1 ]]; check "the panel key logs in as root on port 822" $?
    finish
}

sc_ssh_access() {
    begin ssh-access
    local out pw rc
    check_eq "the admin logs in with their key on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    pw="$(as_root 'cat /etc/server-prep/admin.initial-password 2>/dev/null')"
    [[ -n "$pw" ]]; check "the admin's first sudo password is saved for them" $?
    if [[ -n "$pw" ]]; then
        printf '%s\n' "$pw" | ssh_as admin admin "$P822" 'sudo -S -k -p "" true' > /dev/null 2>&1
        check "the admin can use sudo with that password" $?
    fi
    ! ssh_as ops ops "$P822" true 2>/dev/null
    check "the cloud-init user is refused (only the admin may log in)" $?
    out="$(timeout 30 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes \
        -o ConnectTimeout=15 -o PreferredAuthentications=none -o LogLevel=DEBUG1 \
        -p "$P822" nobody@127.0.0.1 true 2>&1 |
        tr -d '\r' | sed -n 's/.*Authentications that can continue: //p' | head -1)"
    check_eq "the server offers keys only" "$out" publickey
    ! ssh_as root admin "$P822" true 2>/dev/null
    check "root is refused with the admin's key" $?
    as_root "install -m 600 /dev/stdin /root/e2e-panel-key" < "$WORK/keys/panel"
    as_root "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes \
        -o ConnectTimeout=10 -i /root/e2e-panel-key -p 822 root@$VM_GUEST_IP true" < /dev/null > /dev/null 2>&1
    rc=$?
    as_root 'rm -f /root/e2e-panel-key'
    [[ $rc -ne 0 ]]; check "root is refused from an address that is not the panel's" $?
    no_ssh_banner "$P22"; check "port 22 gives no SSH login any more" $?
    # issue #72: sshd listens on every Port line, so the planted one must be commented out
    check_eq "sshd -T lists only port 822" \
        "$(as_root "sshd -T 2>/dev/null | awk '\$1==\"port\"{print \$2}' | sort -u | paste -sd' ' -" < /dev/null)" 822
    as_root 'grep -qx "# server-prep: Port 22" /etc/ssh/sshd_config.d/10-e2e-port.conf' < /dev/null
    check "the planted Port 22 line is commented out" $?
    check_tarpit
    finish
}

sc_docker_firewall() {
    begin docker-firewall
    local token="e2e-$RANDOM$RANDOM" got
    # Any small image with an HTTP server will do. Shared runner IPs hit registry pull limits
    # ("Data limit exceeded"), so try a few registries in turn.
    SSH_LIMIT=600 as_root "for img in mirror.gcr.io/library/busybox:stable public.ecr.aws/docker/library/busybox:stable \
            docker.io/library/busybox:stable; do docker pull -q \$img && docker tag \$img e2e-busybox && break; done
        docker run -d --name e2e-web -p $VM_DOCKER_PORT:80 e2e-busybox \
        sh -c 'mkdir -p /w && echo $token > /w/index.html && exec httpd -f -p 80 -h /w'" < /dev/null 2>&1 | log_to > /dev/null
    sleep 3
    got="$(as_root "curl -fsS --max-time 10 http://127.0.0.1:$VM_DOCKER_PORT/" 2>/dev/null)"
    check_eq "the container answers inside the server" "$got" "$token"
    got="$(curl -sS --max-time 15 "http://127.0.0.1:$PDOCK/" 2>&1)"
    [[ "$got" != *"$token"* ]]; check "the published port does not answer from outside" $? "${got:0:120}"
    # Control: once UFW allows the route, the same request must get through, which
    # shows the test above really goes through the firewall.
    as_root 'ufw route allow proto tcp from any to any port 80' 2>&1 | log_to > /dev/null
    got="$(curl -sS --max-time 15 "http://127.0.0.1:$PDOCK/" 2>&1)"
    check_eq "control: with 'ufw route allow' the port answers from outside" "$got" "$token"
    as_root 'ufw route delete allow proto tcp from any to any port 80' 2>&1 | log_to > /dev/null
    as_root 'docker rm -f e2e-web; docker image ls --format "{{.Repository}}:{{.Tag}}" | grep busybox | xargs -r docker image rm' 2>&1 | log_to > /dev/null
    # Issue #255: Coolify 4.7.7+ creates its Docker networks with IPv6. This one stays, so the audits
    # that follow check "Docker vs firewall" over IPv6 with such a network there. Created only when
    # missing, so the scenario can run again on a kept VM (--keep, then --only docker-firewall).
    # The existence test prints nothing: `docker network inspect -f` on a missing network still
    # writes an empty line to stdout, which would come before the "true" read below.
    got="$(as_root '{ docker network inspect e2e-v6 >/dev/null 2>&1 || docker network create --ipv6 e2e-v6 >/dev/null; } && docker network inspect -f "{{.EnableIPv6}}" e2e-v6' 2>&1)"
    check_eq "a Docker network with IPv6 is created, as Coolify 4.7.7 does" "$got" true
    finish
}

sc_audit_prepared() {
    begin audit-prepared
    local rc
    wait_services
    catch_up_security
    run_audit prepared; rc=$?
    check_audit_clean "$rc"
    local msg
    msg="$(audit_message fw.docker_bypass)"
    [[ $msg == *"over IPv4 and IPv6"* ]]
    check "Docker vs firewall covers IPv4 and IPv6" $? "$msg"
    check_regressions
    finish
}

# GHSA-qxjv-6cvh-32c6 (issue #211): /etc/dokploy at 0777 from Dokploy's installer before 2026-11-12.
sc_audit_world_writable() {
    begin audit-world-writable
    local rc log="$WORK/world-writable.log"
    as_root 'rm -rf /etc/server-prep-e2e-world-writable /etc/server-prep-e2e-sticky &&
        mkdir -p /etc/server-prep-e2e-world-writable /etc/server-prep-e2e-sticky &&
        chmod 777 /etc/server-prep-e2e-world-writable && chmod 1777 /etc/server-prep-e2e-sticky' < /dev/null
    check_eq "a world-writable directory and a sticky one are created in /etc" "$?" 0
    SSH_LIMIT=600 as_root "cd $VM_REPO && bash ./server-audit.sh --no-color --no-network" < /dev/null > "$log" 2>&1
    rc=$?
    log_to < "$log" > /dev/null
    check_eq "the audit exits 1" "$rc" 1
    grep -qF 'FAIL] World-writable files and directories in /etc - /etc/server-prep-e2e-world-writable' "$log"
    check "kern.world_writable FAILs and names the world-writable directory" $?
    grep -qF 'fix: sudo chmod o-w <path>' "$log"
    check "its fix is sudo chmod o-w <path>" $?
    ! grep -q 'World-writable files and directories in /etc - .*server-prep-e2e-sticky' "$log"
    check "a world-writable directory with the sticky bit is not reported" $?
    # The audit's fix on the world-writable directory (0777 becomes 0775); the sticky one stays for the next audit.
    as_root 'chmod o-w /etc/server-prep-e2e-world-writable' < /dev/null
    check_eq "chmod o-w runs on the world-writable directory" "$?" 0
    SSH_LIMIT=600 as_root "cd $VM_REPO && bash ./server-audit.sh --no-color --no-network" < /dev/null > "$log" 2>&1
    rc=$?
    log_to < "$log" > /dev/null
    check_eq "the audit exits 0 again" "$rc" 0
    grep -qF 'PASS] World-writable files and directories in /etc - None' "$log"
    check "kern.world_writable PASSes with none, the sticky directory still there" $?
    as_root 'rm -rf /etc/server-prep-e2e-world-writable /etc/server-prep-e2e-sticky' < /dev/null
    check_eq "the test directories are removed" "$?" 0
    finish
}

sc_prep_rerun() {
    begin prep-rerun
    local rc moved chain moves upgraded allowed="" detail got want
    pkg_versions > "$WORK/pkgs-before-second"
    mark_update_step
    run_prep second --config "$VM_CFG" --yes; rc=$?
    check_eq "server-prep.sh exits 0" "$rc" 0
    if [[ -n "$PREP_REPORT" ]]; then
        report_steps "$PREP_REPORT" > "$WORK/steps-second.json"
        pkg_versions > "$WORK/pkgs-after-second"
        if moves="$(pkg_moves "$WORK/pkgs-before-second" "$WORK/pkgs-after-second")"; then
            [[ -z $moves ]] || printf 'packages the second run changed:\n%s\n' "$moves" >> "$OUT/$SC_ID.log"
        else
            printf 'a package list could not be read (pkgs-before-second or pkgs-after-second is empty): update CHANGED stays strict\n' >> "$OUT/$SC_ID.log"
        fi
        # Issue #207: a third-party repo (Docker's docker-compose-plugin...) can publish a release between
        # the two runs. The update step then upgrades it and rightly says CHANGED: accept that change
        # alone and name the packages. A package installed or any other change in update still fails.
        if [[ -n "$PREP_JSON" ]] &&
            upgraded="$(update_upgrades_only "$PREP_JSON" "$WORK/pkgs-before-second" "$WORK/pkgs-after-second")"; then
            allowed=update
            note "update CHANGED only because it upgraded packages already installed (new releases since the first run): $upgraded"
        fi
        moved="$(steps_moved "$WORK/steps-second.json" "$allowed")"
        detail="$moved"
        [[ -z $moved && -n $allowed ]] && detail="update CHANGED by package upgrades only, see the note"
        [[ -z "$moved" ]]; check "every step is OK (already) or SKIPPED" $? "$detail"
    else
        check "the report is written" 1
    fi
    # The to-do for a panel that installs Docker later says to re-run the firewall step alone.
    run_prep firewall-only --config "$VM_CFG" --yes --only firewall; rc=$?
    check_eq "a firewall-only run exits 0" "$rc" 0
    chain="$(as_root 'for i in $(seq 1 15); do iptables -S DOCKER-USER | grep -q CROWDSEC && break; sleep 2; done
        iptables -S DOCKER-USER')"
    printf 'DOCKER-USER after the firewall-only run:\n%s\n' "$chain" >> "$OUT/$SC_ID.log"
    grep -q -- '-j ufw-user-forward' <<<"$chain"
    check "after it, DOCKER-USER still goes through UFW" $? "$(head -c 300 <<<"$chain")"
    grep -q CROWDSEC <<<"$chain"
    check "after it, DOCKER-USER still goes through CrowdSec" $? "$(head -c 300 <<<"$chain")"
    # A --yes re-run from the saved answers does what the first run did (issue #74). The ssh step is left
    # out: prep-run already checks it in a --yes run, where the automatic login check replaces the test
    # from a second terminal and a failed check leaves the rollback timer armed (issue #65).
    # The two values of ci.cfg, with the defaults of server-prep.sh: an empty DISABLE_SERVICES is every candidate.
    want="$(DISABLE_SERVICES="" LAPTOP_MODE=""
        # shellcheck disable=SC1091
        . "$E2E_DIR/ci.cfg"
        [[ -n "${DISABLE_SERVICES//[[:space:]]/}" ]] ||
            DISABLE_SERVICES="$(sed -n 's/^SERVICE_CANDIDATES="\(.*\)"$/\1/p' "$REPO_DIR/server-prep.sh")"
        printf '%s|%s' "$DISABLE_SERVICES" "${LAPTOP_MODE:-auto}")"
    got="$(as_root '. /etc/server-prep/server-prep.conf && printf "%s|%s" "$DISABLE_SERVICES" "$LAPTOP_MODE"' < /dev/null)"
    check_eq "the saved answers keep DISABLE_SERVICES and LAPTOP_MODE of ci.cfg" "$got" "$want"
    run_prep saved-answers --config /etc/server-prep/server-prep.conf --yes --only services,laptop,telegram; rc=$?
    check_eq "a --yes re-run from the saved answers exits 0" "$rc" 0
    if [[ -n "$PREP_REPORT" ]]; then
        report_steps "$PREP_REPORT" > "$WORK/steps-saved-answers.json"
        check_eq "the saved-answers report lists the three steps" \
            "$(jq -r 'map(.step) | join(",")' "$WORK/steps-saved-answers.json")" services,laptop,telegram
        moved="$(steps_moved "$WORK/steps-saved-answers.json")"
        [[ -z "$moved" ]]; check "from the saved answers, services, laptop and telegram are OK (already) or SKIPPED" $? "$moved"
    else
        check "the saved-answers report is written" 1
    fi
    finish
}

f2b_whitelist() {   # the sshd jail's ignoreip as fail2ban has it, one entry per line, once fail2ban answers
    SSH_LIMIT=120 as_root 'for i in $(seq 1 60); do fail2ban-client get sshd ignoreip 2>/dev/null && exit 0; sleep 1; done; exit 1' \
        < /dev/null | sed -nE 's/^[|`]- //p'
}

# Issue #204: a save in Dokploy's Security dialog on a server prepared before zz-server-prep.local
# existed. Its two files win over server-prep's: the audit must say so, the SSH step warn, and the ips
# step put the whitelist back. Dokploy's files go at the end, so later scenarios see the prepared server.
sc_dokploy_overrides() {
    begin dokploy-overrides
    local rc st msg got ip bad mode
    # sshd -T and the audit read the files, so SSH needs no reload. Dokploy restarts fail2ban.
    as_root 'install -m 644 /dev/stdin /etc/ssh/sshd_config.d/00-dokploy.conf' <<<"$DOKPLOY_SSHD"
    check "Dokploy's 00-dokploy.conf is in place" $?
    as_root 'install -m 644 /dev/stdin /etc/fail2ban/jail.d/dokploy.local' <<<"$DOKPLOY_JAIL"
    check "Dokploy's jail.d/dokploy.local is in place" $?
    as_root 'rm -f /etc/fail2ban/jail.d/zz-server-prep.local && sshd -t && systemctl restart fail2ban' < /dev/null 2>&1 | log_to > /dev/null
    check "without zz-server-prep.local, as before this fix: sshd -t passes and fail2ban restarts" "${PIPESTATUS[0]}"
    got="$(f2b_whitelist)"
    printf 'fail2ban-client get sshd ignoreip with dokploy.local:\n%s\n' "$got" >> "$OUT/$SC_ID.log"
    grep -qxF 203.0.113.5 <<<"$got" && ! grep -qxF 100.64.0.0/10 <<<"$got" && ! grep -qxF fd7a:115c:a1e0::/48 <<<"$got"
    check "control: dokploy.local replaces the whitelist (Dokploy's address in, both tailnet ranges out)" $? "$(paste -sd' ' <<<"$got")"

    run_audit dokploy
    if [[ -n "$AUDIT_JSON" ]]; then
        st="$(audit_status ssh.dropin_override)"; msg="$(audit_message ssh.dropin_override)"
        [[ $st == WARN && $msg == *"00-dokploy.conf is read first and sets PermitRootLogin prohibit-password"* ]]
        check "ssh.dropin_override warns: 00-dokploy.conf is read first and sets PermitRootLogin prohibit-password" $? "$st: ${msg:0:300}"
        st="$(audit_status ssh.root_login)"; msg="$(audit_message ssh.root_login)"
        [[ $st == WARN && $msg == *00-dokploy.conf* ]]
        check "ssh.root_login warns and names 00-dokploy.conf" $? "$st: ${msg:0:300}"
        st="$(audit_status ips.f2b_ignoreip)"; msg="$(audit_message ips.f2b_ignoreip)"
        [[ $st == WARN && $msg == *100.64.0.0/10* && $msg == *fd7a:115c:a1e0::/48* && $msg == *198.51.100.2* && $msg == *dokploy.local* ]]
        check "ips.f2b_ignoreip warns: both tailnet ranges and the admin address are missing, the list set by dokploy.local" $? "$st: ${msg:0:300}"
    else
        check "the audit writes a JSON report" 1
    fi

    # The SSH step has nothing to write: it warns and adds a to-do. The ips step adds the addresses back.
    run_prep dokploy --config "$VM_CFG" --yes --only ssh,ips; rc=$?
    check_eq "a re-run of the ssh and ips steps exits 0" "$rc" 0
    if [[ -n "$PREP_JSON" ]]; then
        got="$(jq -r '.steps[] | select(.name == "ssh") | .result' "$PREP_JSON" 2>/dev/null)"
        check_eq "the SSH step changes nothing (report only)" "$got" already_ok
        got="$(jq -r '[.todo[] | select(contains("00-dokploy.conf"))] | length' "$PREP_JSON" 2>/dev/null)"
        check_eq "the run's to-do names 00-dokploy.conf once" "$got" 1
        jq -e '.files.created | index("/etc/fail2ban/jail.d/zz-server-prep.local")' "$PREP_JSON" > /dev/null 2>&1
        check "the ips step creates /etc/fail2ban/jail.d/zz-server-prep.local, which rollback.sh deletes" $?
        got="$(jq -r '[.audit.changed[] | select(.id == "ips.f2b_ignoreip") | "\(.before) \(.after)"] | first // "unchanged"' "$PREP_JSON" 2>/dev/null)"
        check_eq "the run's own audits see ips.f2b_ignoreip go from WARN to PASS" "$got" "WARN PASS"
    else
        check "the run writes a JSON report" 1
    fi
    got="$(f2b_whitelist)"
    printf 'fail2ban-client get sshd ignoreip after the ips step:\n%s\n' "$got" >> "$OUT/$SC_ID.log"
    bad=""
    for ip in 100.64.0.0/10 fd7a:115c:a1e0::/48 198.51.100.2 203.0.113.5; do grep -qxF -- "$ip" <<<"$got" || bad+=" $ip"; done
    [[ -z $bad ]]; check "fail2ban's sshd jail ignores both tailnet ranges and the admin address again, and keeps Dokploy's" $? "missing:$bad"

    # Back to the prepared server: Dokploy's files go, zz-server-prep.local stays
    as_root 'rm -f /etc/ssh/sshd_config.d/00-dokploy.conf /etc/fail2ban/jail.d/dokploy.local && systemctl restart fail2ban' \
        < /dev/null 2>&1 | log_to > /dev/null
    check "Dokploy's files are deleted and fail2ban restarts without them" "${PIPESTATUS[0]}"
    got="$(f2b_whitelist)"
    bad=""
    for ip in 100.64.0.0/10 fd7a:115c:a1e0::/48 198.51.100.2; do grep -qxF -- "$ip" <<<"$got" || bad+=" missing $ip"; done
    grep -qxF 203.0.113.5 <<<"$got" && bad+=" still 203.0.113.5"
    [[ -z $bad ]]; check "without dokploy.local, the whitelist is server-prep's again" $? "$bad"

    # Issue #250: an Include inside a drop-in, and a sshd_config.d that only root can list. SSH is not
    # reloaded (only sshd -t, sshd -T and the audit read these files), and they go before the end.
    mode="$(as_root 'stat -c %a /etc/ssh/sshd_config.d' < /dev/null)"
    [[ $mode =~ ^[0-7]{3,4}$ ]] || mode=755   # the mode of Debian and Ubuntu
    as_root 'install -d -m 755 /etc/ssh/e2e-nested.d &&
        echo "Include /etc/ssh/e2e-nested.d/*.conf" | install -m 644 /dev/stdin /etc/ssh/sshd_config.d/00-e2e-nested.conf &&
        echo "MaxAuthTries 6" | install -m 644 /dev/stdin /etc/ssh/e2e-nested.d/max.conf && sshd -t' < /dev/null 2>&1 | log_to > /dev/null
    check "a drop-in that includes /etc/ssh/e2e-nested.d/*.conf is in place, and sshd -t passes" "${PIPESTATUS[0]}"
    run_audit nested
    if [[ -n "$AUDIT_JSON" ]]; then
        st="$(audit_status ssh.dropin_override)"; msg="$(audit_message ssh.dropin_override)"
        [[ $st == WARN && $msg == *"/etc/ssh/e2e-nested.d/max.conf is read first and sets MaxAuthTries 6"* ]]
        check "ssh.dropin_override names the file that the drop-in includes: /etc/ssh/e2e-nested.d/max.conf" $? "$st: ${msg:0:300}"
    else
        check "the audit writes a JSON report" 1
    fi
    # Without root, a sshd_config.d of mode 0711 cannot be listed: INFO, not a false "no Include line".
    # The mode goes back on its own line, whatever happens before it.
    as_root "chmod 0711 /etc/ssh/sshd_config.d && install -m 755 $VM_REPO/server-audit.sh /var/tmp/e2e/server-audit-user.sh &&
        rm -f /tmp/e2e-audit-user.json && (cd / && runuser -u nobody -- bash /var/tmp/e2e/server-audit-user.sh \
            --no-color --no-network --json /tmp/e2e-audit-user.json > /dev/null 2>&1)
        chmod $mode /etc/ssh/sshd_config.d; cat /tmp/e2e-audit-user.json" < /dev/null > "$OUT/audit-user.json" 2>> "$OUT/$SC_ID.log"
    st="$(jq -r '[.checks[] | select(.id == "ssh.dropin_override") | .status] | first // "absent"' "$OUT/audit-user.json" 2>/dev/null)"
    msg="$(jq -r '[.checks[] | select(.id == "ssh.dropin_override") | .message] | first // "absent"' "$OUT/audit-user.json" 2>/dev/null)"
    [[ $st == INFO && $msg == "Cannot list the files in /etc/ssh/sshd_config.d"* ]]
    check "an audit without root, sshd_config.d at mode 0711: ssh.dropin_override says it cannot list the drop-ins (INFO)" $? "$st: ${msg:0:300}"
    got="$(as_root 'rm -rf /etc/ssh/e2e-nested.d /etc/ssh/sshd_config.d/00-e2e-nested.conf /var/tmp/e2e/server-audit-user.sh /tmp/e2e-audit-user.json &&
        stat -c %a /etc/ssh/sshd_config.d' < /dev/null)"
    check_eq "the nested Include files are deleted, and sshd_config.d has its mode back" "$got" "$mode"
    finish
}

# Issue #67: a firewall re-run with other answers deletes the UFW rules server-prep added for the old
# ones, and only those: the operator's rule and a look-alike (a server-prep comment on another shape)
# stay. Answers A and B keep 198.51.100.2, the harness's SSH route (answers C drop it: the harness then
# keeps its own rule for it), and the CI answers come back at the end for the scenarios after this one.
# Issue #249, right after B: the operator's deny 8080/tcp in the place of B's extra port holds nothing back,
# so the SSH rule of an admin address B does not have goes. Issue #247, with a deny of the operator's on the
# SSH port: answers D (the deny comes before the new SSH rule: the old rules on the SSH port stay, an old
# extra port 9200/tcp goes (issue #249), and the to-do's commands move the new rule above the deny), E (the
# deny comes after the old tailnet rule: its delete warns once, the to-do's insert keeps those sources in)
# and F (the deny comes after an old SSH rule, which lets an address F lets in before it: that rule stays,
# 9200/tcp goes, and the to-do's command makes the old SSH rule the operator's, in its place).
sc_firewall_rerun() {
    begin firewall-rerun
    local a=/var/tmp/e2e/fw-a.cfg b=/var/tmp/e2e/fw-b.cfg c=/var/tmp/e2e/fw-c.cfg d=/var/tmp/e2e/fw-d.cfg e=/var/tmp/e2e/fw-e.cfg
    local f=/var/tmp/e2e/fw-f.cfg kept_at
    local rc sum rule tuples c_ran=0 n out deny_at new_at pair re
    local gone=() kept=()
    # A: a second admin address, 80/443 and two extra ports. B: the CI answers plus one extra port.
    as_root "mkdir -p /var/tmp/e2e && sed -e 's|^ADMIN_IPS=.*|ADMIN_IPS=\"198.51.100.2 192.0.2.4\"|' \
        -e 's|^EXPOSE_WEB=.*|EXPOSE_WEB=\"yes\"|' -e 's|^EXTRA_PORTS=.*|EXTRA_PORTS=\"8080/tcp 51820/udp\"|' $VM_CFG > $a &&
        sed 's|^EXTRA_PORTS=.*|EXTRA_PORTS=\"8080/tcp\"|' $VM_CFG > $b" < /dev/null
    check "the answers A and B are on the server" $?
    # The operator's rule, a look-alike, and two rules as a version before the tag added them: SSH from an
    # admin address the answers no longer have, and 80/tcp, which A asks for again (so it gets the tag)
    as_root "ufw allow from 192.0.2.10 to any port 9100 proto tcp comment 'node exporter' &&
        ufw allow 8443/tcp comment 'http' &&
        ufw allow from 203.0.113.4 to any port 822 proto tcp comment 'ssh admin' &&
        ufw allow 80/tcp comment 'http'" < /dev/null 2>&1 | log_to > /dev/null
    check "an operator's rule, a look-alike and two rules of an older version are in UFW" "${PIPESTATUS[0]}"

    run_prep fw-a --config "$a" --yes --only firewall; rc=$?
    check_eq "the firewall run with answers A exits 0" "$rc" 0
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after A:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    for rule in "allow from 192.0.2.4 to any port 822 proto tcp comment 'server-prep: ssh admin'" \
        "allow 80/tcp comment 'server-prep: http'" "route allow 443/udp comment 'server-prep: docker http3'" \
        "allow 51820/udp comment 'server-prep: extra'"; do
        ufw_added_has "$rule"; check "after A, UFW has: $rule" $?
    done
    ! grep -qF '203.0.113.4' <<<"$UFW_ADDED"
    check "after A, the SSH rule of the removed admin address (older version) is gone" $?

    sum="$(as_root 'cat /etc/ufw/user.rules /etc/ufw/user6.rules | sha256sum' < /dev/null)"
    run_prep fw-b-dry --config "$b" --yes --only firewall --dry-run; rc=$?
    check_eq "a dry run with answers B exits 0" "$rc" 0
    grep -qF 'allow from 192.0.2.4 to any port 822 proto tcp  # server-prep: ssh admin' "$OUT/$SC_ID.log"
    check "the plan lists the rules B deletes" $?
    grep -qF '[dry-run] ufw --force route delete allow 443/udp comment server-prep: docker http3' "$OUT/$SC_ID.log"
    check "the dry run prints the deletes" $?
    check_eq "the dry run changes no UFW rule" "$(as_root 'cat /etc/ufw/user.rules /etc/ufw/user6.rules | sha256sum' < /dev/null)" "$sum"

    run_prep fw-b --config "$b" --yes --only firewall; rc=$?
    check_eq "the firewall run with answers B exits 0" "$rc" 0
    check_eq "the admin still logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after B:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    gone=(192.0.2.4 'allow 80/tcp' 'allow 443/tcp' 'allow 443/udp' 'route allow 80/tcp' 'route allow 443/tcp'
        'route allow 443/udp' 51820/udp)
    for rule in "${gone[@]}"; do
        ! grep -qF -- "$rule" <<<"$UFW_ADDED"; check "after B, no rule for $rule (A's answers)" $?
    done
    kept=("allow from 198.51.100.2 to any port 822 proto tcp comment 'server-prep: ssh admin'"
        "allow 8080/tcp comment 'server-prep: extra'" "route allow 8080/tcp comment 'server-prep: docker extra'"
        "allow from 192.0.2.10 to any port 9100 proto tcp comment 'node exporter'" "allow 8443/tcp comment 'http'")
    for rule in "${kept[@]}"; do
        ufw_added_has "$rule"; check "after B, UFW still has: $rule" $?
    done
    if as_root 'systemctl cat endlessh.service >/dev/null 2>&1' < /dev/null; then
        grep -qF 'endlessh tarpit' <<<"$UFW_ADDED"; check "after B, the Endlessh rule (the endlessh step's) is still there" $?
    fi
    # ufw status lists each IPv6 copy on its own line: none of A's ports may be left there either
    rule="$(as_root 'ufw status' < /dev/null 2>&1 | grep -E '^(80|443|51820)/(tcp|udp)')"
    [[ -z $rule ]]; check "after B, ufw status has no IPv4 or IPv6 rule for 80, 443 or 51820" $? "$(paste -sd';' <<<"$rule")"

    # Issue #249: a rule of the operator's in the place of a rule the answers ask for on another port than
    # SSH's (deny 8080/tcp, which takes the place of B's extra port: ufw keeps one rule per key) no longer
    # holds back the cleanup. The SSH rule of an admin address B does not have goes, the deny stays, and the
    # run warns and exits 0. The deny is not on 822. Then B's extra port is put back by hand, as B left it.
    as_root "ufw allow from 192.0.2.4 to any port 822 proto tcp comment 'server-prep: ssh admin' && ufw deny 8080/tcp" \
        < /dev/null 2>&1 | log_to > /dev/null
    check "an SSH rule of earlier answers and the operator's deny 8080/tcp are in UFW" "${PIPESTATUS[0]}"
    n="$(wc -l < "$OUT/$SC_ID.log")"
    run_prep fw-b-deny --config "$b" --yes --only firewall; rc=$?
    out="$(tail -n +"$((n + 1))" "$OUT/$SC_ID.log")"
    check_eq "with the operator's deny 8080/tcp, the firewall run with answers B exits 0" "$rc" 0
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after B with the deny 8080/tcp:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ! grep -qF '192.0.2.4' <<<"$UFW_ADDED"
    check "with the operator's deny 8080/tcp, the SSH rule of an admin address B does not have is gone" $?
    ufw_added_has 'deny 8080/tcp'; check "the operator's deny 8080/tcp stays" $?
    grep -qF "the answers ask for 'allow 8080/tcp', but a UFW rule without the server-prep tag is in its place" <<<"$out"
    check "the run warns that the operator's deny 8080/tcp is in the place of B's extra port" $?
    as_root "ufw delete deny 8080/tcp && ufw allow 8080/tcp comment 'server-prep: extra'" < /dev/null 2>&1 | log_to > /dev/null
    check "the operator's deny 8080/tcp is deleted and B's extra port is back" "${PIPESTATUS[0]}"

    # Issue #248: rules of the operator for one IP version, which ufw show added prints like rules for both
    # ("limit from ::/0 to any port 822 proto tcp" as "limit 822/tcp", "allow from 0.0.0.0/0 to any port
    # 9443 proto tcp" as "allow 9443/tcp"), in the place of rules that answers C ask for: B's answers
    # without SSH sources (so limit 822/tcp), with 9443/tcp in place of 8080/tcp. The run adds each wanted
    # rule for the IP version the operator's rule leaves out, leaves the operator's rules as they are, then
    # deletes the rules of earlier answers (the tailscale0 SSH rule, B's extra port). The harness keeps its
    # own rule for 198.51.100.2 (comment 'e2e harness', so not server-prep's), above the new rate-limited
    # one: SSH stays open to it, and ufw's limit never counts its many connections, with or without the
    # fix. With IPv6 off in ufw, there is no IPv6 rule to plant: the check is skipped, with a note in the
    # report, so an image with IPv6 off in ufw does not lose this check unseen.
    if as_root "grep -qiE '^IPV6=\"?yes\"?[[:space:]]*$' /etc/default/ufw" < /dev/null; then
        c_ran=1
        as_root "sed -e 's|^ADMIN_IPS=.*|ADMIN_IPS=\"\"|' -e 's|^PANEL_ACCESS=.*|PANEL_ACCESS=\"\"|' \
            -e 's|^PANEL_IP=.*|PANEL_IP=\"\"|' -e 's|^EXTRA_PORTS=.*|EXTRA_PORTS=\"9443/tcp\"|' $b > $c &&
            ufw allow from 198.51.100.2 to any port 822 proto tcp comment 'e2e harness' &&
            ufw limit from ::/0 to any port 822 proto tcp &&
            ufw allow from 0.0.0.0/0 to any port 9443 proto tcp" < /dev/null 2>&1 | log_to > /dev/null
        check "the answers C, the harness rule and the operator's rules for one IP version are in place" "${PIPESTATUS[0]}"
        UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
        rule="$(as_root 'ufw status' < /dev/null 2>&1 | grep -E '^9443/tcp( \(v6\))? +ALLOW +Anywhere')"
        ufw_added_has 'limit 822/tcp' && ufw_added_has 'allow 9443/tcp' && [[ $(grep -c . <<<"$rule") -eq 1 ]]
        check "ufw show added prints the operator's rules as 'limit 822/tcp' and 'allow 9443/tcp', and ufw status has no IPv6 copy of 9443/tcp" $? \
            "$(paste -sd';' <<<"$rule")"
        run_prep fw-c-dry --config "$c" --yes --only firewall --dry-run; rc=$?
        check_eq "a dry run with answers C exits 0" "$rc" 0
        grep -qF '[dry-run] ufw limit from 0.0.0.0/0 to any port 822 proto tcp comment server-prep: ssh' "$OUT/$SC_ID.log"
        check "the dry run adds limit 822/tcp for IPv4 alone" $?
        grep -qF '[dry-run] ufw allow from ::/0 to any port 9443 proto tcp comment server-prep: extra' "$OUT/$SC_ID.log"
        check "the dry run adds 9443/tcp for IPv6 alone" $?
        grep -qF '[dry-run] ufw --force delete allow 8080/tcp comment server-prep: extra' "$OUT/$SC_ID.log"
        check "the dry run prints the delete of B's extra port" $?
        run_prep fw-c --config "$c" --yes --only firewall; rc=$?
        check_eq "the firewall run with answers C exits 0" "$rc" 0
        check_eq "the admin still logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
        rule="$(jq -r '.steps[] | select(.name == "firewall") | .details' "$PREP_JSON" 2>/dev/null)"
        [[ $rule == *'it covers IPv6 only: limit from ::/0 to any port 822 proto tcp.'* &&
            $rule == *'it covers IPv4 only: allow from 0.0.0.0/0 to any port 9443 proto tcp.'* && $rule != *'not applied'* ]]
        check "the firewall step notes that each rule of the operator covers one IP version" $? "$rule"
        tuples="$(as_root "grep -h '^### tuple ###' /etc/ufw/user.rules; echo '-- user6.rules'; grep -h '^### tuple ###' /etc/ufw/user6.rules" < /dev/null 2>&1)"
        printf 'tuples after C:\n%s\n' "$tuples" >> "$OUT/$SC_ID.log"
        rule="### tuple ### limit tcp 822 0.0.0.0/0 any 0.0.0.0/0 in comment=$(printf 'server-prep: ssh' | od -An -v -tx1 | tr -d ' \n')"
        grep -qxF -- "$rule" <<<"${tuples%%-- user6.rules*}"
        check "after C, user.rules has server-prep's limit 822/tcp for IPv4" $?
        grep -qxF '### tuple ### limit tcp 822 ::/0 any ::/0 in' <<<"${tuples#*-- user6.rules}"
        check "after C, user6.rules still has the operator's limit rule, without a comment" $?
        rule="### tuple ### allow tcp 9443 ::/0 any ::/0 in comment=$(printf 'server-prep: extra' | od -An -v -tx1 | tr -d ' \n')"
        grep -qxF -- "$rule" <<<"${tuples#*-- user6.rules}"
        check "after C, user6.rules has server-prep's 9443/tcp for IPv6" $?
        grep -qxF '### tuple ### allow tcp 9443 0.0.0.0/0 any 0.0.0.0/0 in' <<<"${tuples%%-- user6.rules*}"
        check "after C, user.rules still has the operator's 9443/tcp rule, without a comment" $?
        ! grep -qF 'in_tailscale0' <<<"$tuples"; check "after C, the tailscale0 SSH rule of the CI answers is gone" $?
        ! grep -qF ' 8080 ' <<<"$tuples"; check "after C, B's extra port 8080/tcp is gone" $?
        rule="$(as_root 'ufw status' < /dev/null 2>&1 | grep -E '^9443/tcp( \(v6\))? +ALLOW +Anywhere')"
        [[ $(grep -c . <<<"$rule") -eq 2 ]]
        check "after C, ufw status allows 9443/tcp for IPv4 and IPv6" $? "$(paste -sd';' <<<"$rule")"
        # the next run reads the step's halves as its own: it adds and deletes nothing
        sum="$(as_root 'cat /etc/ufw/user.rules /etc/ufw/user6.rules | sha256sum' < /dev/null)"
        run_prep fw-c2 --config "$c" --yes --only firewall; rc=$?
        check_eq "a second firewall run with answers C exits 0" "$rc" 0
        check_eq "the second run with answers C changes no UFW rule" \
            "$(as_root 'cat /etc/ufw/user.rules /etc/ufw/user6.rules | sha256sum' < /dev/null)" "$sum"
        # back: the harness rule gets server-prep's comment again. The operator's rules for one IP version stay
        # for the run with the CI answers, whose deletes of server-prep's halves (by their words and comment,
        # for both IP versions) must leave them.
        as_root "ufw allow from 198.51.100.2 to any port 822 proto tcp comment 'server-prep: ssh admin'" \
            < /dev/null 2>&1 | log_to > /dev/null
        check "the admin rule has its comment back" "${PIPESTATUS[0]}"
    else
        note "IPV6 is not yes in /etc/default/ufw: the check of rules for one IP version (issue #248) was skipped"
    fi

    # Back to the CI answers: the planted rules go by hand, the extra port of B (or C) with the run
    as_root "ufw delete allow from 192.0.2.10 to any port 9100 proto tcp && ufw delete allow 8443/tcp" \
        < /dev/null 2>&1 | log_to > /dev/null
    run_prep fw-ci --config "$VM_CFG" --yes --only firewall; rc=$?
    check_eq "the firewall run with the CI answers exits 0" "$rc" 0
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after the CI answers:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ! grep -qF '8080/tcp' <<<"$UFW_ADDED"; check "with the CI answers again, B's extra port is gone" $?
    if [[ $c_ran -eq 1 ]]; then
        ! grep -qE "^ufw (limit 822/tcp|allow 9443/tcp|route allow 9443/tcp) comment 'server-prep: " <<<"$UFW_ADDED"
        check "with the CI answers again, the rules of answers C are gone" $?
        tuples="$(as_root "grep -h '^### tuple ###' /etc/ufw/user.rules; echo '-- user6.rules'; grep -h '^### tuple ###' /etc/ufw/user6.rules" < /dev/null 2>&1)"
        printf 'tuples after the CI answers:\n%s\n' "$tuples" >> "$OUT/$SC_ID.log"
        ! grep -qF '### tuple ### limit tcp 822 ' <<<"${tuples%%-- user6.rules*}"
        check "with the CI answers again, user.rules has no limit rule for 822" $?
        grep -qxF '### tuple ### limit tcp 822 ::/0 any ::/0 in' <<<"${tuples#*-- user6.rules}"
        check "with the CI answers again, user6.rules still has the operator's limit rule (no comment)" $?
        ! grep -qF ' 9443 ' <<<"${tuples#*-- user6.rules}"
        check "with the CI answers again, user6.rules has no rule for 9443" $?
        grep -qxF '### tuple ### allow tcp 9443 0.0.0.0/0 any 0.0.0.0/0 in' <<<"${tuples%%-- user6.rules*}"
        check "with the CI answers again, user.rules still has the operator's 9443/tcp rule (no comment)" $?
        as_root "ufw delete limit from ::/0 to any port 822 proto tcp &&
            ufw delete allow from 0.0.0.0/0 to any port 9443 proto tcp" < /dev/null 2>&1 | log_to > /dev/null
        check "the operator's rules for one IP version are deleted" "${PIPESTATUS[0]}"
        UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
        ! grep -qE '(9443/tcp|limit 822/tcp)' <<<"$UFW_ADDED"; check "no rule for 9443/tcp or limit 822/tcp is left" $?
    fi

    # Issue #247: the operator's deny of a network on the SSH port, which ufw appends after the SSH rules
    # of the CI answers, and answers D (the CI answers with a second admin address in that network, and
    # without the tailnet), whose new SSH rule ufw appends after the deny. The harness comes from
    # 198.51.100.2, outside 192.0.2.0/24: the deny never refuses it, with or without the fix. The plan,
    # the dry run and the run keep the tailscale0 SSH rule of the CI answers, and the run fails with the
    # to-do. An old extra port of earlier answers (9200/tcp, before the deny) is on another port than SSH's:
    # the plan, the dry run and the run delete it (issue #249). That delete moves the deny up by one, so the
    # to-do names the deny's number after it. The to-do's own commands then put the new rule above the deny
    # on the real ufw, and a run with D deletes the tailscale0 rule. Once the deny is gone, a run with the CI
    # answers deletes D's new rule.
    as_root "sed -e 's|^ADMIN_IPS=.*|ADMIN_IPS=\"198.51.100.2 192.0.2.4\"|' -e 's|^PANEL_ACCESS=.*|PANEL_ACCESS=\"public\"|' \
        $VM_CFG > $d && ufw allow 9200/tcp comment 'server-prep: extra' && ufw deny from 192.0.2.0/24 to any port 822" \
        < /dev/null 2>&1 | log_to > /dev/null
    check "the answers D, an old extra port and the operator's deny of 192.0.2.0/24 on 822 are in place" "${PIPESTATUS[0]}"
    sum="$(as_root 'cat /etc/ufw/user.rules /etc/ufw/user6.rules | sha256sum' < /dev/null)"
    n="$(wc -l < "$OUT/$SC_ID.log")"
    run_prep fw-d-dry --config "$d" --yes --only firewall --dry-run; rc=$?
    out="$(tail -n +"$((n + 1))" "$OUT/$SC_ID.log")"
    check_eq "a dry run with answers D exits 1 (the firewall cleanup on the SSH port is held back)" "$rc" 1
    grep -qF 'Firewall cleanup .. keeps the rules of earlier answers on the SSH port(s) 822: a UFW rule the firewall step does not manage blocks allow from 192.0.2.4 to any port 822 proto tcp' <<<"$out" &&
        grep -qF "allow 9200/tcp  # server-prep: extra" <<<"$out"
    check "the plan with answers D holds back the cleanup on the SSH port and deletes the old extra port" $?
    grep -qF '[dry-run] ufw --force delete allow 9200/tcp comment server-prep: extra' <<<"$out" &&
        ! grep -qF '[dry-run] ufw --force delete allow in on tailscale0' <<<"$out"
    check "the dry run with answers D prints the delete of the old extra port alone" $?
    # the tailscale0 rule stays, so the deny of 192.0.2.0/24 refuses nothing that came in on tailscale0
    ! grep -qF 'come in on tailscale0 from' <<<"$out"
    check "the plan and the dry run with answers D say nothing of logins that come in on tailscale0 (the rule is kept)" $?
    check_eq "the dry run with answers D changes no UFW rule" "$(as_root 'cat /etc/ufw/user.rules /etc/ufw/user6.rules | sha256sum' < /dev/null)" "$sum"
    n="$(wc -l < "$OUT/$SC_ID.log")"
    run_prep fw-d --config "$d" --yes --only firewall; rc=$?
    out="$(tail -n +"$((n + 1))" "$OUT/$SC_ID.log")"
    check_eq "the firewall run with answers D exits 1 (the operator's deny comes first)" "$rc" 1
    grep -qF 'but a UFW rule without the server-prep tag comes first for IPv4 and refuses it: deny from 192.0.2.0/24 to any port 822' <<<"$out"
    check "the run with answers D warns that the operator's deny comes first" $?
    grep -qF "then sudo ufw insert " <<<"$out"; check "the to-do of the run with answers D gives the ufw insert command" $?
    ! grep -qF 'come in on tailscale0 from' <<<"$out"
    check "the run with answers D says nothing of logins that come in on tailscale0 (the rule is kept)" $?
    check_eq "the admin still logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after D:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ufw_added_has "allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"
    check "after D, the tailscale0 SSH rule of the CI answers is kept" $?
    ! grep -qF '9200/tcp' <<<"$UFW_ADDED"; check "after D, the old extra port 9200/tcp is gone" $?
    ufw_added_has "allow from 192.0.2.4 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    check "after D, UFW has the new SSH rule for 192.0.2.4" $?
    tuples="$(as_root "grep -h '^### tuple ###' /etc/ufw/user.rules" < /dev/null 2>&1)"
    printf 'user.rules tuples after D:\n%s\n' "$tuples" >> "$OUT/$SC_ID.log"
    deny_at="$(grep -nxF '### tuple ### deny any 822 0.0.0.0/0 any 192.0.2.0/24 in' <<<"$tuples" | cut -d: -f1)"
    new_at="$(grep -nF ' 192.0.2.4 in comment=' <<<"$tuples" | cut -d: -f1)"
    [[ -n $deny_at && -n $new_at && $deny_at -lt $new_at ]]
    check "after D, the deny comes before the new SSH rule in user.rules (as the warning says)" $? "deny at ${deny_at:-?}, new rule at ${new_at:-?}"
    # the to-do's delete and insert, as the operator runs them (root here, so without sudo)
    pair="$(grep -o 'or put the SSH rule above it: sudo ufw delete .*' <<<"$out" | head -1)"
    re="^or put the SSH rule above it: sudo ufw (delete allow from 192\.0\.2\.4 to any port 822 proto tcp), then sudo ufw (insert [0-9]+ allow from 192\.0\.2\.4 to any port 822 proto tcp comment 'server-prep: ssh admin')$"
    rc=1
    if [[ $pair =~ $re ]]; then
        as_root "ufw ${BASH_REMATCH[1]} && ufw ${BASH_REMATCH[2]}" < /dev/null 2>&1 | log_to > /dev/null
        rc=${PIPESTATUS[0]}
    fi
    check "the to-do's ufw delete and ufw insert of the run with answers D work" "$rc" "${pair:-no such to-do}"
    tuples="$(as_root "grep -h '^### tuple ###' /etc/ufw/user.rules" < /dev/null 2>&1)"
    printf 'user.rules tuples after the to-do of D:\n%s\n' "$tuples" >> "$OUT/$SC_ID.log"
    deny_at="$(grep -nxF '### tuple ### deny any 822 0.0.0.0/0 any 192.0.2.0/24 in' <<<"$tuples" | cut -d: -f1)"
    new_at="$(grep -nF ' 192.0.2.4 in comment=' <<<"$tuples" | cut -d: -f1)"
    [[ -n $deny_at && -n $new_at && $new_at -lt $deny_at ]]
    check "after the to-do of D, the new SSH rule comes before the deny in user.rules" $? "deny at ${deny_at:-?}, new rule at ${new_at:-?}"
    run_prep fw-d-todo --config "$d" --yes --only firewall; rc=$?
    check_eq "the firewall run with answers D after the to-do exits 0" "$rc" 0
    check_eq "the admin still logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after the to-do of D:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ! grep -qF 'in on tailscale0' <<<"$UFW_ADDED"; check "after the to-do of D, the tailscale0 SSH rule of the CI answers is gone" $?
    as_root "ufw delete deny from 192.0.2.0/24 to any port 822" < /dev/null 2>&1 | log_to > /dev/null
    check "the operator's deny of 192.0.2.0/24 is deleted" "${PIPESTATUS[0]}"
    run_prep fw-ci-again --config "$VM_CFG" --yes --only firewall; rc=$?
    check_eq "the firewall run with the CI answers after D exits 0" "$rc" 0
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after the CI answers again:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ! grep -qF '192.0.2.' <<<"$UFW_ADDED"; check "with the CI answers again, no rule for 192.0.2.4 or 192.0.2.0/24 is left" $?
    ufw_added_has "allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"
    check "with the CI answers again, the tailscale0 SSH rule is there" $?

    # The tailscale0 SSH rule of the CI answers lets in whatever comes in on tailscale0, from any address (a
    # subnet router that keeps the devices' own addresses). Answers E: the CI answers with an admin network
    # that holds the harness's address, without the tailnet; the operator denies a part of that network on
    # 822, after the tailscale0 rule. The cleanup does not wait for that deny (the tailscale0 rule counts as
    # the tailnet's range), so the run exits 0 and deletes the tailscale0 rule, but warns that what comes in
    # on tailscale0 from that part is refused from now on, with the insert that keeps it in above the deny.
    # The harness (198.51.100.2) is outside the denied part. Then the CI answers again.
    as_root "sed -e 's|^ADMIN_IPS=.*|ADMIN_IPS=\"198.51.100.0/24\"|' -e 's|^PANEL_ACCESS=.*|PANEL_ACCESS=\"public\"|' \
        $VM_CFG > $e && ufw deny from 198.51.100.128/25 to any port 822" < /dev/null 2>&1 | log_to > /dev/null
    check "the answers E and the operator's deny of 198.51.100.128/25 on 822 are in place" "${PIPESTATUS[0]}"
    n="$(wc -l < "$OUT/$SC_ID.log")"
    run_prep fw-e --config "$e" --yes --only firewall; rc=$?
    out="$(tail -n +"$((n + 1))" "$OUT/$SC_ID.log")"
    check_eq "the firewall run with answers E exits 0 (the tailscale0 rule is no exception of the deny)" "$rc" 0
    check_eq "the admin still logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    grep -qF "deleted the UFW rule server-prep added for earlier answers 'allow in on tailscale0 to any port 822 proto tcp'" <<<"$out" &&
        grep -qF 'now refuses those from 198.51.100.128/25 (IPv4) first: deny from 198.51.100.128/25 to any port 822' <<<"$out"
    check "the run with answers E warns that what comes in on tailscale0 from 198.51.100.128/25 is refused from now on" $?
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after E:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ! grep -qF "in on tailscale0 to any port 822 proto tcp comment 'server-prep: " <<<"$UFW_ADDED"
    check "after E, the tailscale0 SSH rule of the CI answers is gone" $?
    # the to-do's insert, as the operator runs it (root here, so without sudo)
    rule="$(grep -o 'keep them in with a rule of your own above it: sudo ufw insert [0-9]* allow in on tailscale0 from 198\.51\.100\.128/25 to any port 822 proto tcp' <<<"$out" | head -1)"
    rc=1
    if [[ -n $rule ]]; then
        as_root "ufw ${rule#*: sudo ufw }" < /dev/null 2>&1 | log_to > /dev/null
        rc=${PIPESTATUS[0]}
    fi
    check "the to-do's insert of the run with answers E works" "$rc" "${rule:-no such to-do}"
    tuples="$(as_root "grep -h '^### tuple ###' /etc/ufw/user.rules" < /dev/null 2>&1)"
    printf 'user.rules tuples after the to-do of E:\n%s\n' "$tuples" >> "$OUT/$SC_ID.log"
    new_at="$(grep -nxF '### tuple ### allow tcp 822 0.0.0.0/0 any 198.51.100.128/25 in_tailscale0' <<<"$tuples" | cut -d: -f1)"
    deny_at="$(grep -nxF '### tuple ### deny any 822 0.0.0.0/0 any 198.51.100.128/25 in' <<<"$tuples" | cut -d: -f1)"
    [[ -n $deny_at && -n $new_at && $new_at -lt $deny_at ]]
    check "after the to-do of E, the operator's tailscale0 rule for 198.51.100.128/25 comes before the deny" $? "rule at ${new_at:-?}, deny at ${deny_at:-?}"
    as_root "ufw delete allow in on tailscale0 from 198.51.100.128/25 to any port 822 proto tcp &&
        ufw delete deny from 198.51.100.128/25 to any port 822" < /dev/null 2>&1 | log_to > /dev/null
    check "the operator's rules for 198.51.100.128/25 are deleted" "${PIPESTATUS[0]}"
    run_prep fw-ci-e --config "$VM_CFG" --yes --only firewall; rc=$?
    check_eq "the firewall run with the CI answers after E exits 0" "$rc" 0
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after the CI answers, after E:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ! grep -qF '198.51.100.0/24' <<<"$UFW_ADDED" && ufw_added_has "allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"
    check "with the CI answers after E, the rule of E is gone and the tailscale0 SSH rule is back" $?

    # Answers F: the CI answers without SSH sources (so limit 822/tcp, which ufw appends) and without the
    # tailnet. Before the run: an old extra port of earlier answers (9200/tcp), an SSH rule of earlier answers
    # for 192.0.2.4, then the operator's deny of 192.0.2.0/24 on 822 after it. The deny only narrows limit
    # 822/tcp, but the old rule is its exception: deleting it would refuse 192.0.2.4, which F lets in. So the
    # run keeps the rules of earlier answers on the SSH port (the tailscale0 one too), deletes the old extra
    # port (issue #249) and exits 1. The to-do's command re-adds that rule with a comment of the operator's,
    # which ufw puts in its place; the next run with F exits 0 and leaves it. The harness keeps SSH through its
    # own rule for 198.51.100.2 (comment 'e2e harness', as for C), whatever the run does. Then the CI answers
    # again.
    as_root "sed -e 's|^ADMIN_IPS=.*|ADMIN_IPS=\"\"|' -e 's|^PANEL_ACCESS=.*|PANEL_ACCESS=\"\"|' -e 's|^PANEL_IP=.*|PANEL_IP=\"\"|' \
        $VM_CFG > $f && ufw allow from 198.51.100.2 to any port 822 proto tcp comment 'e2e harness' &&
        ufw allow 9200/tcp comment 'server-prep: extra' &&
        ufw allow from 192.0.2.4 to any port 822 proto tcp comment 'server-prep: ssh admin' &&
        ufw deny from 192.0.2.0/24 to any port 822" < /dev/null 2>&1 | log_to > /dev/null
    check "the answers F, the harness rule, an old extra port, an old SSH rule for 192.0.2.4 and the operator's deny of 192.0.2.0/24 are in place" "${PIPESTATUS[0]}"
    n="$(wc -l < "$OUT/$SC_ID.log")"
    run_prep fw-f --config "$f" --yes --only firewall; rc=$?
    out="$(tail -n +"$((n + 1))" "$OUT/$SC_ID.log")"
    check_eq "the firewall run with answers F exits 1 (the old SSH rule for 192.0.2.4 is the deny's exception)" "$rc" 1
    check_eq "the admin still logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    grep -qF "the UFW rule server-prep added for earlier answers 'allow from 192.0.2.4 to any port 822 proto tcp' lets 192.0.2.4 in on port 822 before a UFW rule without the server-prep tag, which refuses them for IPv4: deny from 192.0.2.0/24 to any port 822" <<<"$out"
    check "the run with answers F warns that deleting the old SSH rule would refuse 192.0.2.4" $?
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after F:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ufw_added_has "allow from 192.0.2.4 to any port 822 proto tcp comment 'server-prep: ssh admin'" &&
        ufw_added_has "allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'"
    check "after F, the rules of earlier answers on the SSH port are kept" $?
    ! grep -qF '9200/tcp' <<<"$UFW_ADDED"; check "after F, the old extra port 9200/tcp is gone" $?
    # the to-do's command, as the operator runs it (root here, so without sudo)
    rule="$(grep -o "keep them in with a rule of your own above it: sudo ufw allow from 192\.0\.2\.4 to any port 822 proto tcp comment 'kept: ssh admin'" <<<"$out" | head -1)"
    rc=1
    if [[ -n $rule ]]; then
        as_root "ufw ${rule#*: sudo ufw }" < /dev/null 2>&1 | log_to > /dev/null
        rc=${PIPESTATUS[0]}
    fi
    check "the to-do's command of the run with answers F works" "$rc" "${rule:-no such to-do}"
    tuples="$(as_root "grep -h '^### tuple ###' /etc/ufw/user.rules" < /dev/null 2>&1)"
    printf 'user.rules tuples after the to-do of F:\n%s\n' "$tuples" >> "$OUT/$SC_ID.log"
    kept_at="$(grep -nxF "### tuple ### allow tcp 822 0.0.0.0/0 any 192.0.2.4 in comment=$(printf 'kept: ssh admin' | od -An -v -tx1 | tr -d ' \n')" <<<"$tuples" | cut -d: -f1)"
    deny_at="$(grep -nxF '### tuple ### deny any 822 0.0.0.0/0 any 192.0.2.0/24 in' <<<"$tuples" | cut -d: -f1)"
    [[ -n $kept_at && -n $deny_at && $kept_at -lt $deny_at && $(grep -c '^### tuple ### allow tcp 822 0\.0\.0\.0/0 any 192\.0\.2\.4 in' <<<"$tuples") -eq 1 ]]
    check "after the to-do of F, the rule for 192.0.2.4 has the operator's comment, in its place before the deny" $? "rule at ${kept_at:-?}, deny at ${deny_at:-?}"
    run_prep fw-f-todo --config "$f" --yes --only firewall; rc=$?
    check_eq "the firewall run with answers F after the to-do exits 0" "$rc" 0
    check_eq "the admin still logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after the to-do of F:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ufw_added_has "allow from 192.0.2.4 to any port 822 proto tcp comment 'kept: ssh admin'" &&
        ! grep -qF 'in on tailscale0' <<<"$UFW_ADDED"
    check "after the to-do of F, the run leaves the operator's rule for 192.0.2.4 and deletes the tailscale0 SSH rule" $?
    as_root "ufw delete deny from 192.0.2.0/24 to any port 822 &&
        ufw delete allow from 192.0.2.4 to any port 822 proto tcp comment 'kept: ssh admin' &&
        ufw allow from 198.51.100.2 to any port 822 proto tcp comment 'server-prep: ssh admin'" < /dev/null 2>&1 | log_to > /dev/null
    check "the operator's rules for 192.0.2.0/24 are deleted and the admin rule has its comment back" "${PIPESTATUS[0]}"
    run_prep fw-ci-f --config "$VM_CFG" --yes --only firewall; rc=$?
    check_eq "the firewall run with the CI answers after F exits 0" "$rc" 0
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    printf 'ufw show added after the CI answers, after F:\n%s\n' "$UFW_ADDED" >> "$OUT/$SC_ID.log"
    ! grep -qE '^ufw limit 822/tcp comment' <<<"$UFW_ADDED" && ! grep -qF '192.0.2.' <<<"$UFW_ADDED" &&
        ufw_added_has "allow in on tailscale0 to any port 822 proto tcp comment 'server-prep: ssh tailscale'" &&
        ufw_added_has "allow from 198.51.100.2 to any port 822 proto tcp comment 'server-prep: ssh admin'"
    check "with the CI answers after F, the rules of F are gone and the CI answers' SSH rules are back" $?
    finish
}

# Issue #239: only the json-file and local log drivers take max-size and max-file, and dockerd does not
# start when its default driver gets an option it refuses. With journald, the docker step leaves
# daemon.json as it is and Docker keeps running. With journald and max-size, the step fails with the
# to-do and leaves the file, and the audit FAILs. The prepared daemon.json comes back at the end and
# Docker restarts with it, so the scenarios after this one see the prepared server.
sc_docker_log_driver() {
    begin docker-log-driver
    local rc st msg got sum sum0 driver0 fix chain saved=/var/tmp/e2e/daemon.json.prepared
    # the to-do's command, as server-prep.sh writes it. The eval runs that line on the test host, in a
    # subshell: it must stay a plain double-quoted assignment, with every \$( escaped.
    fix="$(eval "$(grep -m1 '^DOCKER_LOG_OPTS_FIX=' "$REPO_DIR/server-prep.sh")"; printf '%s' "${DOCKER_LOG_OPTS_FIX:-}")"
    [[ -n $fix ]]; check "the to-do's command (DOCKER_LOG_OPTS_FIX) is read from server-prep.sh" $?
    got="$(as_root "mkdir -p /var/tmp/e2e && cp -p /etc/docker/daemon.json $saved && sha256sum < $saved &&
        docker info --format '{{.LoggingDriver}}'" < /dev/null 2>> "$OUT/$SC_ID.log")"
    { read -r sum0; read -r driver0; } <<<"$got"
    [[ -n $sum0 && -n $driver0 ]]
    check "the prepared daemon.json is kept aside (Docker logs to ${driver0:-?})" $? "${got:0:200}"
    [[ -n $sum0 && -n $driver0 ]] || { finish; return 1; }

    # journald and no log-opts, as an operator who chose the journal has it: Docker runs with that file.
    # cat, not install: Ubuntu 26.04's install (Rust coreutils) cannot copy /dev/stdin over a file that
    # exists ("install: No such file or directory"). The file keeps its mode.
    got="$(SSH_LIMIT=300 as_root 'cat > /etc/docker/daemon.json && systemctl restart docker &&
        docker info --format "{{.LoggingDriver}}"' <<<'{"log-driver": "journald"}' 2>> "$OUT/$SC_ID.log")"
    check_eq "control: with journald and no log-opts in daemon.json, Docker restarts and logs to journald" "$got" journald
    sum="$(as_root 'sha256sum < /etc/docker/daemon.json' < /dev/null)"
    run_prep docker-journald --config "$VM_CFG" --yes --only docker; rc=$?
    check_eq "the docker step with the journald driver exits 0" "$rc" 0
    if [[ -n "$PREP_JSON" ]]; then
        got="$(jq -r '.steps[] | select(.name == "docker") | "\(.result) \(.details)"' "$PREP_JSON" 2>/dev/null)"
        [[ $got == "already_ok "*"log driver journald: rotation is left to it"* ]]
        check "the docker step changes nothing and leaves rotation to journald" $? "${got:0:300}"
    else
        check "the run writes a JSON report" 1
    fi
    check_eq "daemon.json is unchanged" "$(as_root 'sha256sum < /etc/docker/daemon.json' < /dev/null)" "$sum"
    as_root '! grep -qE "max-(size|file)" /etc/docker/daemon.json' < /dev/null
    check "daemon.json has no max-size or max-file" $?
    got="$(as_root 'systemctl is-active docker; docker info --format "{{.LoggingDriver}}"' < /dev/null 2>&1 | paste -sd' ')"
    check_eq "Docker is still active after the step, and logs to journald" "$got" "active journald"
    run_audit docker-journald
    if [[ -n "$AUDIT_JSON" ]]; then
        st="$(audit_status dock.log_rotation)"; msg="$(audit_message dock.log_rotation)"
        [[ $st == PASS && $msg == "journald driver: the journal limits its own size"* ]]
        check "dock.log_rotation passes: the journal limits its own size" $? "$st: ${msg:0:300}"
    else
        check "the audit writes a JSON report" 1
    fi

    # journald with max-size: Docker would not start with this file, so it is not restarted here and keeps
    # the file above. The step must fail with the to-do and leave the file; the audit must FAIL.
    as_root 'cat > /etc/docker/daemon.json' <<<'{"log-driver": "journald", "log-opts": {"max-size": "10m"}}'
    check "a daemon.json of journald with max-size is in place (Docker not restarted)" $?
    sum="$(as_root 'sha256sum < /etc/docker/daemon.json' < /dev/null)"
    run_prep docker-refused --config "$VM_CFG" --yes --only docker; rc=$?
    check_eq "the docker step with journald and max-size exits 1" "$rc" 1
    if [[ -n "$PREP_JSON" ]]; then
        got="$(jq -r '.steps[] | select(.name == "docker") | .result' "$PREP_JSON" 2>/dev/null)"
        check_eq "the docker step reports FAILED" "$got" failed
        got="$(jq -r --arg f "$fix" '[.todo[] | select(contains($f))] | length' "$PREP_JSON" 2>/dev/null)"
        check_eq "the run's to-do gives the command that removes max-size and max-file (DOCKER_LOG_OPTS_FIX), once" "$got" 1
    else
        check "the run writes a JSON report" 1
    fi
    check_eq "daemon.json is left as it is" "$(as_root 'sha256sum < /etc/docker/daemon.json' < /dev/null)" "$sum"
    check_eq "Docker is still active (the step did not restart it)" "$(as_root 'systemctl is-active docker' < /dev/null 2>&1)" active
    run_audit docker-refused
    if [[ -n "$AUDIT_JSON" ]]; then
        st="$(audit_status dock.log_rotation)"; msg="$(audit_message dock.log_rotation)"
        [[ $st == FAIL && $msg == *"for the journald log driver, which refuses them: Docker will not start"* ]]
        check "dock.log_rotation fails: journald refuses max-size, Docker will not start" $? "$st: ${msg:0:300}"
        got="$(jq -r '[.checks[] | select(.id == "dock.log_rotation") | .fix] | first // ""' "$AUDIT_JSON")"
        [[ $got == "$fix" ]]; check "its fix is the to-do's command" $? "${got:0:300}"
    else
        check "the audit writes a JSON report" 1
    fi
    # The to-do's command, run as root (its sudo calls do nothing more): max-size goes, Docker restarts with journald
    SSH_LIMIT=300 as_root "$fix" < /dev/null 2>&1 | log_to > /dev/null
    check "the to-do's command runs" "${PIPESTATUS[0]}"
    got="$(as_root 'grep -cE "max-(size|file)" /etc/docker/daemon.json; systemctl is-active docker
        docker info --format "{{.LoggingDriver}}"' < /dev/null 2>&1 | paste -sd' ')"
    check_eq "after it, daemon.json has no max-size and Docker runs with journald" "$got" "0 active journald"

    # Back to the prepared daemon.json; Docker restarts with it
    got="$(SSH_LIMIT=300 as_root "cp -p $saved /etc/docker/daemon.json && rm -f $saved /etc/docker/daemon.json.bak &&
        systemctl restart docker && sha256sum < /etc/docker/daemon.json && docker info --format '{{.LoggingDriver}}'" \
        < /dev/null 2>> "$OUT/$SC_ID.log" | paste -sd' ')"
    check_eq "the prepared daemon.json is back, and Docker restarts with it" "$got" "$sum0 $driver0"
    # Docker's restarts keep the rules ufw-docker and the CrowdSec bouncer put in DOCKER-USER
    chain="$(as_root 'for i in $(seq 1 15); do iptables -S DOCKER-USER | grep -q CROWDSEC && break; sleep 2; done
        iptables -S DOCKER-USER' < /dev/null)"
    printf 'DOCKER-USER after Docker restarts:\n%s\n' "$chain" >> "$OUT/$SC_ID.log"
    grep -q -- '-j ufw-user-forward' <<<"$chain"
    check "after Docker's restarts, DOCKER-USER still sends traffic through UFW (ufw-docker)" $? "$(head -c 300 <<<"$chain")"
    grep -q CROWDSEC <<<"$chain"
    check "after Docker's restarts, DOCKER-USER still goes through CrowdSec" $? "$(head -c 300 <<<"$chain")"
    if as_root 'ip6tables -S DOCKER-USER >/dev/null 2>&1' < /dev/null; then
        as_root 'ip6tables -S DOCKER-USER | grep -q -- "-j ufw6-user-forward"' < /dev/null
        check "after Docker's restarts, the IPv6 DOCKER-USER chain still sends traffic through UFW" $?
    fi
    finish
}

sc_panel_ports() {
    begin panel-ports
    local cfg=/var/tmp/e2e/panel-ports.cfg token="e2e-$RANDOM$RANDOM" lport=$((20000 + RANDOM % 20000)) rc msg got pid i
    # A container published on 8000, as Coolify publishes its dashboard (issue #262). Shared runner IPs hit
    # registry pull limits, so try a few registries in turn, as docker-firewall does.
    SSH_LIMIT=600 as_root "for img in mirror.gcr.io/library/busybox:stable public.ecr.aws/docker/library/busybox:stable \
            docker.io/library/busybox:stable; do docker pull -q \$img && docker tag \$img e2e-busybox && break; done
        docker run -d --name e2e-panel -p 8000:80 e2e-busybox \
        sh -c 'mkdir -p /w && echo $token > /w/index.html && exec httpd -f -p 80 -h /w'" < /dev/null 2>&1 | log_to > /dev/null
    check "a container publishes 8000" "${PIPESTATUS[0]}"
    # The SSH tunnel of the wiki's Panels page (ssh -p 822 -L 8000:127.0.0.1:8000 admin@web-01) reaches it
    timeout -k 5 60 ssh "${SSH_OPTS[@]}" -i "$WORK/keys/admin" -p "$P822" -o ExitOnForwardFailure=yes \
        -L "$lport:127.0.0.1:8000" admin@127.0.0.1 'sleep 30' < /dev/null >> "$OUT/$SC_ID.log" 2>&1 &
    pid=$!   # timeout's: it passes the kill below on to ssh
    got=""
    for i in $(seq 1 15); do
        got="$(curl -fsS --max-time 5 "http://127.0.0.1:$lport/" 2>/dev/null)" && break
        sleep 1
    done
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    check_eq "the admin's SSH tunnel reaches the dashboard port" "$got" "$token"
    # Control: ufw-docker keeps the published port closed, so the audit passes
    run_audit panel-closed
    [[ "$(audit_status net.sensitive_ports)" == PASS ]]
    check "net.sensitive_ports passes while ufw-docker keeps 8000 closed" $? "$(audit_message net.sensitive_ports)"

    # The old example of EXTRA_PORTS: a warning and a to-do, never an error, and the rules are added
    as_root "mkdir -p /var/tmp/e2e && sed 's|^EXTRA_PORTS=.*|EXTRA_PORTS=\"8000/tcp\"|' $VM_CFG > $cfg" < /dev/null
    check "the answers with EXTRA_PORTS=8000/tcp are on the server" $?
    run_prep panel-ports --config "$cfg" --yes --only firewall; rc=$?
    check_eq "the firewall run with EXTRA_PORTS=8000/tcp exits 0" "$rc" 0
    grep -qF "EXTRA_PORTS has 8000/tcp, which opens port 8000 (usually Coolify's dashboard) to everyone" "$OUT/$SC_ID.log"
    check "the run warns that 8000 is usually Coolify's dashboard" $?
    [[ -n "$PREP_REPORT" ]] && grep -qF "EXTRA_PORTS opens 8000 (Coolify's dashboard) to everyone" "$PREP_REPORT"
    check "the report's to-do names 8000" $?
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    ufw_added_has "route allow 8000/tcp comment 'server-prep: docker extra'"
    check "UFW lets 8000 through to the containers (route allow), as EXTRA_PORTS asks" $?

    run_audit panel-open
    msg="$(audit_message net.sensitive_ports)"
    [[ "$(audit_status net.sensitive_ports)" == WARN ]]
    check "net.sensitive_ports warns once EXTRA_PORTS opens 8000" $? "$msg"
    [[ "$msg" == *"8000 (usually Coolify's dashboard, docker)"* ]]
    check "net.sensitive_ports names 8000 and Coolify's dashboard" $? "$msg"

    # Back to the CI answers: the run deletes the 8000 rules
    as_root 'docker rm -f e2e-panel; docker image ls --format "{{.Repository}}:{{.Tag}}" | grep busybox | xargs -r docker image rm' \
        < /dev/null 2>&1 | log_to > /dev/null
    run_prep panel-ports-ci --config "$VM_CFG" --yes --only firewall; rc=$?
    check_eq "the firewall run with the CI answers exits 0" "$rc" 0
    UFW_ADDED="$(as_root 'ufw show added' < /dev/null 2>&1)"
    ! grep -qF '8000/tcp' <<<"$UFW_ADDED"; check "with the CI answers again, UFW has no rule for 8000" $?
    finish
}

sc_openship_paths() {
    begin openship-paths
    local rc cfg=/var/tmp/e2e/openship.cfg rules got p bad n
    # The paths of the left-out list are what Openship and certbot rewrite on a deploy or a renewal.
    local checked="/etc/openship/ssh-keys/id_ed25519 /var/lib/openship/ssh-keys/host_ed25519
        /var/lib/openship/host-ssh/id_ed25519 /etc/letsencrypt /etc/letsencrypt/renewal-hooks/deploy/reload.sh
        /etc/letsencrypt/cli.ini /etc/letsencrypt/renewal/example.com.conf"
    local left_out="/var/lib/openship/app-config/p1/web/nginx.conf /var/lib/openship/edge/sites-enabled/example.com.conf
        /etc/openship/modules/m.conf /etc/openresty/nginx.conf /usr/local/openresty/nginx/conf/nginx.conf
        /etc/letsencrypt/live/example.com/privkey.pem /etc/letsencrypt/archive/example.com/privkey1.pem"
    # prep-run builds the AIDE baseline in the background and only audit-prepared waits for it: with
    # --only openship-paths, step_aide would find no baseline yet, so no to-do, and start a second aideinit.
    wait_services
    # No real Openship: make the key folders its API keeps on its own server (issue #54), then re-run
    # the two steps with PANEL=openship, as the wiki says for a server prepared earlier.
    as_root "mkdir -p /var/tmp/e2e && sed 's/^PANEL=.*/PANEL=\"openship\"/' $VM_CFG > $cfg &&
        install -d -m 700 $OPENSHIP_KEY_DIRS" < /dev/null
    check "the Openship key folders and a PANEL=openship config are in place" $?
    run_prep openship --config "$cfg" --yes --only aide,auditd; rc=$?
    check_eq "a PANEL=openship run of the aide and auditd steps exits 0" "$rc" 0
    [[ $rc -eq 0 ]] && OPENSHIP_PATHS=1
    if [[ -n "$PREP_JSON" ]]; then
        # prep-run built the AIDE baseline, so the run asks to rebuild it, and nothing else about AIDE or auditd
        got="$(jq -r '[.todo[] | select(test("aideinit|--only (aide|auditd)"))] | join(" | ")' "$PREP_JSON" 2>/dev/null)"
        [[ $got == *aideinit* && $got != *" | "* ]]
        check "the run's to-do asks once to rebuild the AIDE baseline" $? "${got:0:300}"
    fi

    rules="$(as_root 'auditctl -l' < /dev/null 2>&1)"
    printf 'auditctl -l:\n%s\n' "$rules" >> "$OUT/$SC_ID.log"
    bad=""
    for p in $OPENSHIP_KEY_DIRS; do
        grep -qxE -- "-w $p/? -p wa -k panel" <<<"$rules" || bad+=" $p"
    done
    [[ -z $bad ]]; check "auditd loads a watch (key panel) on each Openship key folder" $? "missing:$bad"
    # a syscall rule's key is listed as key=..., a watch's as -k ...
    grep -q 'key=admin_root_cmd' <<<"$rules"
    check "auditd still loads the rules written before the watches" $?

    # Every aide call first runs aide-common's scripts in /etc/aide/aide.conf.d. In 0.19.2 (Ubuntu 26.04),
    # 31_aide_apt waits up to 100 s while /var/lib/apt/lists/partial is not empty, and a failed apt-get
    # update leaves the files apt refused there (a mirror out of sync, issue #241). So each call gets
    # 300 s, and the path checks run side by side: in a row, the 120 s limit stopped them after one.
    # stderr is dropped on both ends, so an error never lands under the "not empty" heading below
    got="$(as_root 'ls -A /var/lib/apt/lists/partial 2>/dev/null' < /dev/null 2>/dev/null)"
    [[ -n $got ]] && printf 'apt lists/partial is not empty, so each aide call waits up to 100 s (31_aide_apt):\n%s\n' \
        "$got" >> "$OUT/$SC_ID.log"
    SSH_LIMIT=300 as_root 'aide --config /etc/aide/aide.conf --config-check' < /dev/null 2>&1 | log_to > /dev/null
    check "AIDE accepts the Openship excludes (aide --config-check)" "${PIPESTATUS[0]}"
    # aide --path-check (AIDE 0.17 and later) exits 0 when AIDE checks a path, 1 when a rule leaves it out
    # shellcheck disable=SC2086 # the lists are split on purpose
    got="$(SSH_LIMIT=300 as_root "for p in $(printf '%s ' $checked $left_out); do
        { aide --config /etc/aide/aide.conf --path-check f:\$p > /dev/null 2>&1; echo \"\$p \$?\"; } & done
        wait" < /dev/null)"
    printf 'aide --path-check:\n%s\n' "$got" >> "$OUT/$SC_ID.log"
    # shellcheck disable=SC2086 # the lists are split on purpose
    set -- $checked $left_out
    n=$(grep -cE '^/[^ ]+ [0-9]+$' <<<"$got")
    [[ $n -eq $# ]]; check "aide --path-check answers for each of the $# paths" $? "$n answers"
    bad=""
    for p in $checked; do grep -qxF "$p 0" <<<"$got" || bad+=" $p"; done
    [[ -z $bad ]]; check "AIDE still checks Openship's SSH keys, /etc/letsencrypt, certbot's hooks and its renewal settings" $? "left out:$bad"
    bad=""
    for p in $left_out; do grep -qxF "$p 1" <<<"$got" || bad+=" $p"; done
    [[ -z $bad ]]; check "AIDE leaves out Openship's deploy files and certbot's certificates" $? "still checked:$bad"
    # certbot creates and deletes /etc/letsencrypt/.certbot.lock on every run: the folder itself must get
    # the VarDir rule (no mtime or ctime), not the catch-all `/ 0 Full`, or every daily check lists it.
    got="$(SSH_LIMIT=300 as_root 'aide --config /etc/aide/aide.conf --path-check d:/etc/letsencrypt' < /dev/null 2>&1)"; rc=$?
    printf 'aide --path-check d:/etc/letsencrypt (exit %s):\n%s\n' "$rc" "$got" >> "$OUT/$SC_ID.log"
    [[ $rc -eq 0 && $got == *'/etc/letsencrypt$'* ]]
    check "AIDE checks the /etc/letsencrypt folder with its own rule, without the timestamps certbot's lock file changes" $? "${got:0:300}"
    finish
}

sc_reboot() {
    begin reboot
    local failed line
    vm_reboot "$BOOT_TIMEOUT"; check "the server reboots and root logs in again on 822" $?
    as_root 'systemctl is-system-running --wait >/dev/null 2>&1; systemctl --failed --no-legend --plain' \
        > "$WORK/failed-units" 2>&1
    failed="$(awk '{print $1}' "$WORK/failed-units" | paste -sd' ')"
    [[ -z "$failed" ]]; check "no systemd unit failed at boot" $? "$failed"
    check_eq "the admin logs in on 822" "$(ssh_as admin admin "$P822" 'id -un' 2>&1)" admin
    no_ssh_banner "$P22"; check "port 22 still gives no SSH login" $?
    check_tarpit
    # issue #81: the seed's user-data sets the VM's name. The cloud-init drop-in of preconfig
    # must keep the new hostname and its /etc/hosts line across the reboot.
    if [[ -n $PRECONFIG_HOST ]]; then
        check_eq "the hostname is still $PRECONFIG_HOST" "$(as_root 'hostname')" "$PRECONFIG_HOST"
        line="$(as_root "awk '\$1 == \"127.0.1.1\"' /etc/hosts")"
        [[ " $line " == *[[:space:]]"$PRECONFIG_HOST"[[:space:]]* ]]
        check "/etc/hosts still maps $PRECONFIG_HOST on 127.0.1.1" $? "${line//$'\n'/; }"
    fi
    finish
}

sc_audit_rebooted() {
    begin audit-rebooted
    local rc msg
    wait_services
    catch_up_security
    run_audit rebooted; rc=$?
    check_audit_clean "$rc"
    check_regressions
    # issue #54: the watches of openship-paths load again at boot, and the audit reports them
    if [[ $OPENSHIP_PATHS -eq 1 && -n "$AUDIT_JSON" ]]; then
        msg="$(audit_message mon.auditd_panel)"
        [[ $msg == "Watched by auditd"* ]]
        check "after the reboot, the audit sees the auditd watches on Openship's key folders" $? "$msg"
        msg="$(audit_message mon.aide_panel)"
        [[ $msg == "Openship's deploy files are left out"* ]]
        check "the audit sees the Openship AIDE excludes" $? "$msg"
    fi
    finish
}

sc_preconfig_after() {
    begin preconfig-after
    local fails log="$WORK/preconfig.out"
    as_root "cd $VM_REPO && ./server-preconfig.sh --check --user admin" < /dev/null > "$log" 2>&1
    log_to < "$log" > /dev/null
    fails="$(preconfig_fails "$log")"
    [[ -z "$fails" ]]; check "--check reports no FAIL" $? "${fails//$'\n'/; }"
    finish
}

# Last, because it undoes the run (issue #71). prep-run's rollback.sh puts SSH back on 22, where
# Endlessh was, while UFW stays on: it must stop Endlessh, allow 22 from the admin address and
# delete the Endlessh rule (22 from anywhere) before SSH restarts.
sc_rollback() {
    begin rollback
    local rb out v rule st
    # prep-run's rollback.sh, not the one of a later run, which would not touch SSH
    rb="$(jq -r '.paths.rollback // empty' "$OUT/first-report.json" 2>/dev/null)"
    if [[ -z $rb ]] || ! as_root "test -f $(printf '%q' "$rb")" < /dev/null; then
        check "prep-run wrote a rollback.sh" 1 "${rb:-no paths.rollback in first-report.json}"
        finish; return 1
    fi
    check "prep-run wrote a rollback.sh" 0
    fetch_file "$rb" rollback-sh.txt && attach rollback-sh.txt
    # As from the console: a unit of its own, not a child of the SSH session the restart can drop.
    # Its stdin is not a terminal, so it does not wait for Enter.
    as_root "mkdir -p /var/tmp/e2e && rm -f /var/tmp/e2e/rollback.out /var/tmp/e2e/rollback.trace &&
        systemd-run --quiet --unit=e2e-rollback -p StandardOutput=file:/var/tmp/e2e/rollback.out \
        -p StandardError=file:/var/tmp/e2e/rollback.trace /bin/bash $(printf '%q' "$rb")" < /dev/null 2>&1 | log_to > /dev/null
    check "rollback.sh starts in a unit of its own (systemd-run)" "${PIPESTATUS[0]}"
    # sshd leaves 822 and root's panel key goes back to what it was: go on as the cloud-init user on 22
    CHANNEL=ops
    wait_ssh ops ops "$P22" 300; st=$?
    check "after the rollback, the cloud-init user logs in on port 22 again" "$st"
    # When it did not run, go back to the panel channel on 822 for the checks and the log collection
    [[ $st -eq 0 ]] || use_new_port
    as_root 'grep -qx "Port 22" /etc/ssh/sshd_config.d/10-e2e-port.conf' < /dev/null
    check "rollback.sh put back the Port 22 line of the other drop-in" $?
    SSH_LIMIT=180 as_root 'for i in $(seq 1 60); do grep -qs "Rollback done" /var/tmp/e2e/rollback.out && exit 0; sleep 2; done; exit 1' < /dev/null
    check "rollback.sh runs to its end" $?
    fetch_file /var/tmp/e2e/rollback.out rollback-out.log && attach rollback-out.log
    fetch_file /var/tmp/e2e/rollback.trace rollback-trace.log && attach rollback-trace.log
    head -n 3 "$OUT/rollback-out.log" 2>/dev/null | grep -qF 'from the console'
    check "rollback.sh starts with the warning to run it from the console" $?
    grep -qF 'does NOT undo' "$OUT/rollback-out.log" 2>/dev/null
    check "rollback.sh prints what it does not undo" $?
    out="$(as_root "ss -Hltnp 'sport = :22'" < /dev/null 2>&1)"
    printf 'ss -Hltnp sport = :22:\n%s\n' "$out" >> "$OUT/$SC_ID.log"
    [[ -n $out && $out != *endlessh* ]]
    check "SSH, not Endlessh, listens on port 22" $? "${out:0:300}"
    if as_root 'systemctl cat endlessh.service >/dev/null 2>&1' < /dev/null; then
        v="$(as_root 'systemctl is-enabled endlessh; systemctl is-active endlessh' < /dev/null 2>/dev/null | paste -sd' ')"
        check_eq "Endlessh is stopped and disabled" "$v" "disabled inactive"
    fi
    out="$(as_root 'ufw status' < /dev/null 2>&1)"
    printf 'ufw status:\n%s\n' "$out" >> "$OUT/$SC_ID.log"
    grep -q '^Status: active' <<<"$out"
    check "UFW is still on" $?
    # The rollback's own rule: phase B deleted the run's temporary rules, and Endlessh's rule
    # from anywhere must not count.
    rule="^22/tcp +ALLOW +$VM_HOST_IP +# (server-prep: )?server-prep-temp"   # each dot also matches itself
    grep -qE "$rule" <<<"$out"
    check "UFW allows port 22 from the admin address with the rollback's own rule" $? "$(grep '^22' <<<"$out" | paste -sd';')"
    # Endlessh's rule allowed 22 from anywhere: left in place, it would open the old SSH to everyone
    ! grep -qF 'endlessh tarpit' <<<"$out"
    check "UFW no longer has the Endlessh rule, which allowed port 22 from anywhere" $? "$(grep 'endlessh' <<<"$out" | paste -sd';')"
    finish
}

# --------------------------------------------------------------------------- order

needs() {   # needs SCENARIO-ID: skip it when the server is not in the state it needs
    case $1 in
        boot) return 0 ;;
        audit-fresh|preconfig|prep-dry-run|prep-interactive|prep-run)
            [[ $VM_UP -eq 1 ]] || { SKIP_REASON="the VM did not boot"; return 1; } ;;
        *)  [[ $PREP_DONE -eq 1 ]] || { SKIP_REASON="the real server-prep run did not finish"; return 1; } ;;
    esac
}
