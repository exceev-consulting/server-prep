# Changelog

Highlights of each release. The full list of merged pull requests is in each
[GitHub release](https://github.com/exceev-consulting/server-prep/releases).

## [Unreleased]

- Fix: the SSH port question and `server-prep.conf.example` no longer say a port below 1024 is required to pass the
  audit. The audit only flags port 22; the reason to pick a port below 1024 is that only root can open it.
- Fix: `server-preconfig.sh --check`, and the checks at the end of a full run, reported FAIL `no internet (ping 1.1.1.1)`
  and exited 1 on a network that blocks ping but lets HTTPS out, as many company and cloud networks do. The reboot
  test and the "Next: server-prep.sh" lines were not shown, so a server that was fine looked broken. When 1.1.1.1
  does not answer ping, the check now tries HTTPS to `deb.debian.org` (curl, or a plain connection to port 443 before
  curl is installed): `pre.internet` is PASS `internet reachable over HTTPS` (`on port 443` without curl), and FAIL
  only when both fail, with a hint to find out why (DNS, the clock, ca-certificates or a proxy).

## [1.2.0] - 2026-12-26

- Releases now go out every Friday, from 14:00 Paris time, made by the release workflow on its own: fixes reach your
  servers within a week (`./server-prep.sh --upgrade`). A fix for a security problem that can be exploited is still
  released at once. Each week's `Release YYYY-MM-DD` milestone on GitHub shows what ships that Friday. No release on
  the holiday Fridays 2026-12-25 and 2027-01-01. The audit check `upd.server_prep` now reads the newest 100 releases
  (it read 20): with a release a week, it still warns about a security fix released in the last two years or so.
- Fix: an option of `server-preconfig.sh` or `server-audit.sh` given without its value took the next option as its
  value. `sudo ./server-preconfig.sh --github-keys --dry-run --yes` took `--dry-run` as the GitHub login and made real
  changes, and `./server-audit.sh --json --no-network` wrote the JSON to a file named `--no-network` and still used the
  network. `--json` as the last argument stopped with exit code 1, the code of a failed check. Both scripts now say
  `--github-keys needs a value (see --help)` (or the option concerned) and exit 2 before doing anything when the value
  is missing or starts with `-`. The audit also refuses an empty value: `--out ""` wrote the text report to `/`.
- Security: server-prep now follows more of ANSSI's Linux hardening guide (BP-028 v2.0). A new page,
  [docs/anssi-bp028.md](docs/anssi-bp028.md), goes through its 80 recommendations: what a step applies, what the
  audit checks, and what server-prep leaves out on a Docker and Tailscale server and why (`ip_forward`, strict
  `rp_filter`, `modules_disabled`, boot parameters, partitions, `umask` 0077, sudo `noexec`...).
- Security: the sysctl step sets 9 more kernel values from ANSSI R9, R12 and R13: `perf_cpu_time_max_percent`,
  `perf_event_max_sample_rate`, `accept_local`, `shared_media`, `route_localnet`, `arp_filter` (only without Docker
  or Tailscale, like strict `rp_filter`), `ip_local_port_range` and source routing refused for new IPv6 interfaces
  too. A new audit check, `kern.sysctl_anssi`, warns when one of
  them, or another ANSSI value the step already set, has another value. On a server prepared earlier, run
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only sysctl --yes`.
- Security: the auth step closes an idle bash prompt, on the console or over SSH, after `SESSION_TIMEOUT` seconds
  (ANSSI R32). The default is 900 (15 minutes), also for a re-run from saved answers that have no `SESSION_TIMEOUT`;
  `0` turns it off and removes the file. It sets `TMOUT` in `/etc/profile.d/server-prep-timeout.sh` for interactive
  shells only and does not export it, so scripts, `ssh HOST CMD` and the panel's commands never time out. A running
  command is never stopped. A new audit check, `acc.session_timeout`, warns when no file sets it.
- Security: the auditd step also logs kernel module loads and unloads (`init_module`, `finit_module`,
  `delete_module`, and `kmod`), commands an admin runs as root through `execveat`, and on x86_64 the same calls from
  32-bit programs, which the 64-bit rules missed (ANSSI R33 and R73). Re-run the auditd step to load them.
- The audit has 5 more ANSSI checks: `acc.service_accounts` (no system account has a login shell, R34),
  `acc.sensitive_files` (password hashes, SSH host keys and sudoers closed to other users, R50), `acc.password_hash`
  (yescrypt, or SHA-512 with 65536 rounds or more, R68), `kern.sticky_dirs` (folders that every user can write to
  have the sticky bit, R54) and `kern.unowned_files` (files whose user or group does not exist, R53). The last three
  need root. `acc.sensitive_files` and `acc.password_hash` can give FAIL, so a server that
  passed before can now make the audit exit with 1.

## [1.1.2] - 2026-12-12

- Fix: the `EXTRA_PORTS` example (`"8000/tcp 5432/tcp"` in `server-prep.conf.example`, `8000/tcp` in the `--validate`
  message) told people to open Coolify's dashboard and PostgreSQL to everyone, and each entry also lets the port past
  ufw-docker to the containers. The example is now `"51820/udp"` (WireGuard), with a line that says never to open a
  panel dashboard or a database. `--validate`, the `EXTRA_PORTS` question and the plan warn when `EXTRA_PORTS` holds a
  usual dashboard or database port (3000, 3306, 5432, 6001, 6002, 6379, 8000, 8086, 9200, 27017, or a range that holds
  one), name what usually listens there and give the safe way: Tailscale, an SSH tunnel or a domain on 443. It is only
  a warning: a `--yes` run goes on and the rules stay as the answers ask. A new audit check, `net.sensitive_ports`,
  warns when one of these ports is internet-exposed. The wiki's Panels page has a new part, "The server that runs the
  panel": prepare it first, install the panel, register the first admin at once through an SSH tunnel, then give the
  dashboard a domain.
- Fix: on Debian 12 and 13 cloud servers, rkhunter never scanned: its package starts the daily scan from cron only,
  and those images have no cron. On a server without cron, the rkhunter step now adds `server-prep-rkhunter.timer`,
  which runs the same daily scan (skipped once cron is installed). The audit (`mon.rkhunter`) now passes only when a
  daily scan really runs, and warns when nothing starts it or when `CRON_DAILY_RUN` is off. On a server prepared
  earlier, run `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only rkhunter --yes`.
- Fix: the firewall step and the audit's "Docker vs firewall" check (`fw.docker_bypass`) looked only at IPv4. Coolify
  4.7.7 and later give their Docker networks IPv6, and ports published on such a network reach the containers over IPv6
  unless ufw-docker's IPv6 rules are loaded, which UFW skips when `/etc/default/ufw` has `IPV6=no`. Both now also check
  the IPv6 `DOCKER-USER` chain (`ip6tables`) when it exists: the step fails with a to-do when the IPv6 rules are not
  loaded, and the audit shows FAIL when a Docker network has IPv6, or WARN when none has one yet. A server that passed
  before can now get this FAIL, and the audit then exits with 1.
- Fix: rkhunter warned on every scan of a clean server, and the daily Telegram report's `rkhunter warnings` grew all
  week. Its settings now allow the hidden files systemd keeps in `/etc` (`/etc/.updated`,
  `/etc/.resolv.conf.systemd-resolved.bak`), and set `ALLOW_SSH_ROOT_USER` to the value of the last `PermitRootLogin`
  line of `/etc/ssh/sshd_config`, the only file rkhunter reads it from: `prohibit-password` with server-prep's root
  access block for the panel, `unset` when there is no line. A `PermitRootLogin yes` line there still warns, and the
  audit says to comment it out. The report now counts the warnings of the last scan, not of every scan
  appended to `/var/log/rkhunter.log` since the weekly log rotation. A new audit check, `mon.rkhunter_config`, warns
  when rkhunter's settings make every scan warn. On a server prepared earlier, run
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only rkhunter,telegram --yes` (the telegram step
  skips itself without Telegram alerts, and keeps the bot token); after adding a panel with `--only ssh`, re-run
  `--only rkhunter` too.
- Fix: a firewall re-run only added rules, so tightening the answers left the old ones open: an address removed from
  `ADMIN_IPS` could still log in over SSH, SSH stayed open to everyone after a first run without sources, 80/443 stayed
  open after `EXPOSE_WEB` went from yes to no, and removed `EXTRA_PORTS` stayed open. The firewall step now adds the
  rules the answers ask for first, then deletes the rules server-prep added for earlier answers, their IPv6 copies too.
  The plan lists them before you confirm, and `--dry-run` shows the `ufw delete` commands. Every rule server-prep adds
  now has a comment that starts with `server-prep: `. A rule from an older version counts as server-prep's only when it
  has one of its old comments (`ssh admin`, `http`...) on the exact shape server-prep gave it: the next firewall run
  tags it, or deletes it when the answers no longer ask for it. Any other rule, such as one you added yourself, is never
  touched, even with the same port, unless you gave it a `server-prep: ` comment. When such a rule contradicts the
  answers, such as a `deny 80/tcp` with `EXPOSE_WEB=yes`, the run warns and its to-do gives the `ufw` command that
  applies the answers, and it still deletes the rules of earlier answers, such as the SSH rule of an address you removed
  from `ADMIN_IPS`: your rule alone does not make the step fail. When such a rule is in the place of an SSH rule the
  answers ask for, a run that finds rules of earlier answers on the SSH ports keeps them and fails, so a `deny` of yours
  for a new SSH source (same address and port) never leaves the server without an SSH rule. It still deletes the
  others, such as 80/443 after `EXPOSE_WEB=no`, and so it does for the other rules of yours below that hold back an SSH
  rule. The SSH ports are the new one and the old one until SSH has moved, and an old rule counts by its port, not its
  comment (an old `EXTRA_PORTS` range that holds an SSH port too). Route rules never count: they filter what the server
  forwards to containers, not SSH to the server. A `deny` of yours on an `EXTRA_PORTS` entry or range on the SSH port,
  beside SSH rules with sources, holds nothing back unless it refuses a new SSH rule first
  ([#249](https://github.com/exceev-consulting/server-prep/issues/249)). An `allow` of yours where the answers ask for
  `limit` counts as another action too, and so does a rule of yours with another action for IPv4 or IPv6 alone. The
  temporary SSH rules of the old port stay while SSH is moving to its new port, also after the automatic
  login check of `--yes` failed and kept the old port: until the SSH step finishes the move. When UFW was on before a
  run, its `rollback.sh` now also puts back the UFW rules and default policies of that time. On a server prepared
  earlier, run `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --dry-run` to see what
  goes.
- The firewall step reads UFW's rule files (`/etc/ufw/user.rules` for IPv4, `user6.rules` for IPv6) to see whether a
  rule of yours covers IPv4, IPv6 or both: `ufw show added` prints a rule for one IP version like a rule for both.
  When a rule of yours is in the place of a rule the answers ask for (same port and source) but covers only one IP
  version, such as `sudo ufw limit from ::/0 to any port 822 proto tcp`, the step adds the rule the answers ask for,
  for the other IP version, and leaves yours as it is: the cleanup above keeps SSH open for IPv4 too, and a first run
  with UFW off never turns UFW on without an IPv4 rule for the SSH port. When your rule has another action than the
  answers', the step also warns and keeps the rules of earlier answers on the SSH ports, as above, and so it does when
  UFW's files do not show a rule of yours that `ufw show added` lists. After its adds, it keeps the rules of earlier
  answers while a new rule is missing for the IP version of an old rule on its port, such as an IPv6 `limit` rule on a
  kernel that cannot rate-limit IPv6. The plan and `--dry-run` cannot tell beforehand whether ufw skips such a rule:
  once UFW's files show a `limit` rule for IPv4 alone, they still list the old rules to delete, and say the run keeps
  them if ufw skips the IPv6 one ([#248](https://github.com/exceev-consulting/server-prep/issues/248)).
- The firewall step checks the order of the UFW rules for SSH. ufw applies the first rule that matches and adds new
  rules at the end, so a `deny` or `reject` rule of yours on the SSH port (`deny from 192.168.1.0/24 to any port 822`)
  refused a new admin address once the old SSH rule above it was deleted. When such a rule comes first, the run now
  warns, keeps the rules of earlier answers on the SSH ports (the others go) and fails, and its to-do gives the
  `sudo ufw delete` and `sudo ufw insert` commands that put the SSH rule above yours. With UFW off, the run leaves it
  off and fails. During a move of the SSH port, the automatic login check of `--yes` fails too. The audit's fix for an
  inactive UFW (`fw.status`) is now the firewall step's `--dry-run`, then its run. server-prep never moves or changes
  your rules. Each warning has a row in
  [Troubleshooting](https://github.com/exceev-consulting/server-prep/wiki/Troubleshooting#firewall-and-docker)
  ([#247](https://github.com/exceev-consulting/server-prep/issues/247)).
- `--validate` refuses `0.0.0.0/0` and `::/0` in `ADMIN_IPS` and `PANEL_IP`: they are every address, so SSH would be
  open to everyone and fail2ban and CrowdSec would ban no one. To open SSH to everyone (rate-limited), leave
  `ADMIN_IPS` empty.
- Fix: the `update`, `docker`, `ips`, `telegraf` and `cloudflared` steps failed with `apt-get update failed` when a
  repository's index changed while apt downloaded it (`File has unexpected size (...). Mirror sync in progress?` or
  `Hash Sum mismatch`), as InfluxData's repository and Ubuntu's security mirror do for a while after they publish
  ([#241](https://github.com/exceev-consulting/server-prep/issues/241)). `apt-get update` is now tried again 30 s, then
  60 s later, only for those two errors, and the run shows a warning before each new try. When the third try fails
  too, the run warns to re-run the step later and the step fails as before (the `docker` and `cloudflared` steps go
  on with the package lists already on the server, as before).
- Fix: the `update` step failed with `full-upgrade failed` when a mirror answered `404  Not Found` for a package its
  index listed (`E: Unable to fetch some archives`), as Ubuntu's security mirror did for a package replaced after the
  index was read ([#240](https://github.com/exceev-consulting/server-prep/issues/240)). The upgrade and most package
  installs of the steps now wait 30 s, read the package lists again and try once more, only when a download failed.
  When the second try fails too, the run warns to re-run the step later and the step fails as before. It never uses
  `--fix-missing`, which would leave that package (often a security update) out and still pass.
- Security: `server-prep.sh --yes` answered yes to every question, even the safety ones whose default is no, and
  closed the old SSH port without any login test ([#65](https://github.com/exceev-consulting/server-prep/issues/65)).
  It went on with the SSH step when the admin had no SSH key (only the console could log in afterwards), restarted
  running containers to apply Docker's log rotation, and stopped the SSH step's 10-minute rollback at once. `--yes`
  now answers each question with its default: the SSH step is skipped when the admin has no key, and the Docker restart
  becomes a to-do. The new `--force` answers yes to those questions, with `--yes` only (alone, it does nothing). Instead
  of the operator's test from a second terminal, a run with `--yes` now checks the login on the server before it closes
  the old port, and logs each check: sshd listens on the new port, `sshd -T` allows the admin a key login (`AllowUsers`,
  `DenyUsers`, the groups, `Match`), the admin has a key, UFW (when it is on) lets the new port in, and an SSH handshake
  on `127.0.0.1` works. If one fails, the old port and its temporary UFW rules stay, the rollback timer puts back the
  SSH configuration from before the run after 10 minutes, and the step fails with a to-do that names the check and says
  to finish with an interactive run of `--only ssh,endlessh`. When `--force` went on with no key for the admin, the
  check skips only the key check, as the `s` answer of an interactive run skips the test, logs it (the admin can then
  log in only on the console) and adds a to-do to add a key. The check cannot see a firewall outside the server (a cloud
  security group) or the operator's key: keep the first run on a server interactive.
- `server-preconfig.sh --check --json` names the SSH boot check `pre.ssh_boot` on Ubuntu 24.04 and 26.04 too, as the
  guide says. Where SSH starts from `ssh.socket`, the id was `pre.ssh.socket_boot`; now only the message names `ssh.socket`.
- `server-preconfig.sh` no longer fails with `--yes` (or Enter) when the server's current name has capitals or a
  domain, such as `Web-01` or `vps123.example.net`. The default hostname is now the short name in lowercase (`web-01`,
  `vps123`), and the script says when it differs from the current name. The `127.0.1.1` line of `/etc/hosts` keeps its
  domain (`127.0.1.1 web-01.example.com web-01`), also when only the current hostname had it. When cloud-init runs at
  boot, the script writes `/etc/cloud/cloud.cfg.d/zz-server-preconfig.cfg` (`preserve_hostname: true`,
  `manage_etc_hosts: false`) so the next boot does not undo the hostname or `/etc/hosts`, and `--check` reports it
  (`pre.cloud_init_hostname`, INFO when cloud-init is disabled, as on Ubuntu installed from the ISO). A `cloud.cfg.d`
  file read after the drop-in still wins: the run and `--check` name it.
- Fix: a re-run from the saved answers
  (`sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only <step> --yes`) now does what the first run
  did. When you keep every service, the answers say `DISABLE_SERVICES=none` instead of an empty value, which a `--yes`
  run read as "disable them all"; the saved list holds the services you chose to disable. When none of them is
  installed, nothing is asked and the answers keep the whole list, so a re-run disables one installed later: the
  questions say so. The `telegram` step keeps the bot token already in `/etc/server-prep/telegram.env`, quoted or not,
  without showing it. At a question that shows `(- = ...)`, type `-` (or `none`) to empty an answer, such as the extra
  ports or the allowed SSH sources; on a re-run from the saved answers, Enter keeps it empty. When the firewall step
  is not part of the run, the to-do names the ports and sources you removed: the next firewall run deletes their
  rules. With no allowed SSH source and only the panel's public IP, the plan warns that you will be locked out and
  `Proceed?` defaults to no, so a `--yes` run stops there before any change: add your IP or network to `ADMIN_IPS`, or
  use `--yes --force` only with a console at hand. Answers saved by 1.1.1 or older hold an empty `DISABLE_SERVICES`
  when you kept every service: set `DISABLE_SERVICES=none` there before a `--yes` re-run. `--validate`, the plan and
  the to-do of a run from those answers say so, and the questions warn before the first service. A `--yes` run without
  the `services` step keeps that empty value in the answers, so the next run with it still warns.
- Fix: saving the SSH or Fail2ban tab of Dokploy's server Security dialog (Dokploy 0.31 and later) undid two
  protections of server-prep without a word. `00-dokploy.conf` is read before `00-server-prep.conf`, so root could log
  in with a key from any address (`PermitRootLogin prohibit-password`), and `jail.d/dokploy.local` replaced fail2ban's
  whitelist, so the office IP or a tailnet device could be banned. The `ips` step now also writes
  `/etc/fail2ban/jail.d/zz-server-prep.local`, read after such files, which keeps their whitelist and adds the tailnet
  range, `PANEL_IP` and `ADMIN_IPS` back to the sshd jail. It needs `jail.local`: delete both or neither, or fail2ban
  does not start. `rollback.sh` deletes it, and restarts fail2ban once it has put back fail2ban's files. The SSH step
  warns and adds a to-do when a file read first changes one of its login settings or adds users, or when
  `sshd_config` has no `Include` of `sshd_config.d`, even when it stops because the admin has no SSH key. In a run
  with `--yes`, the to-do of a failed automatic login check points to that file: the check reads `sshd -T`, which
  applies it. The audit has two new checks, both WARN in those cases:
  `ssh.dropin_override` names the file and the settings (`ssh.root_login` names it too), and `ips.f2b_ignoreip` lists
  the addresses missing from the whitelist and the file that set it, or says that `zz-server-prep.local` is left
  without `jail.local`. It and `ips.f2b_sshd_jail` read the jail files as fail2ban does: a value goes on over lines
  indented deeper than its option, and ` ;` starts a comment. The wiki's Panels page says which tabs of the dialog to
  use on a prepared server and how to undo a save. On a server prepared earlier, run
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ips --yes`.
- Fix: the SSH step and the audit check `ssh.dropin_override` missed the SSH settings read after a selective `Include`
  in `sshd_config`, such as `Include /etc/ssh/sshd_config.d/50-cloud-init.conf` above the `Include` of
  `sshd_config.d/*.conf`. They stopped reading the main file at that first `Include`, so a `PermitRootLogin yes` between
  the two lines went unreported, and so did the lines of the file it names, which sshd reads there, before
  `00-server-prep.conf`, even though its name sorts after it. They now read each `Include` where it stands, as sshd
  does, up to the one that reaches `00-server-prep.conf`. A file outside `sshd_config.d` is named by its full path, and
  the step reports its `Port` lines, which it does not comment out. When no `Include` reaches `00-server-prep.conf`, the
  message now says that `sshd_config` has no `Include` line for it. A line after `Match all`, which sshd reads as global
  again, now counts too, and an `Include` inside a `Match` block is read as conditional. The stock `sshd_config` of
  Debian and Ubuntu has a single `Include` of `sshd_config.d/*.conf`, so only hand-made layouts were affected.
- Fix: the SSH step and the audit check `ssh.dropin_override` missed a setting read through an `Include` inside a
  drop-in, such as `Include /etc/ssh/extra/*.conf` in `00-a.conf` with `PermitRootLogin yes` in the file it reads
  ([#250](https://github.com/exceev-consulting/server-prep/issues/250)). sshd reads that file there, before
  `00-server-prep.conf`, and keeps its value. They now follow an `Include` in every file sshd reads, where it stands,
  and name the file that sets the value (`ssh.root_login` names it too). An audit run without root also warned that
  `sshd_config` "has no Include line for 00-server-prep.conf", and said to add a line that was already there, when it
  could not list `/etc/ssh/sshd_config.d` (a folder of mode `0711`). It cannot see the drop-ins then, so
  `ssh.dropin_override` is now INFO and says so: run the audit as root for the real result. A folder it could not
  even open (mode `0700`) gave INFO "server-prep's SSH step has not run here"; it now gives the same INFO.
- Fix: with `PANEL_ACCESS=tailscale`, the `ips` step whitelisted only the tailnet's IPv4 range (`100.64.0.0/10`) in
  fail2ban and CrowdSec, while SSH also trusts its IPv6 range (`fd7a:115c:a1e0::/48`). A tailnet device that connected
  over IPv6 (MagicDNS can give that address first) could be banned after a few failed logins. Both ranges are now
  whitelisted, and the audit's `ips.f2b_ignoreip` warns when the IPv6 one is missing. On a server prepared earlier, run
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ips --dry-run`, then the same command with
  `--yes`. The `PANEL_ACCESS` help in `server-prep.conf.example` and the setup console now names both ranges.
- Fix: on a server whose containers log to the journal or to a log server (`"log-driver": "journald"`, `syslog`,
  `gelf`... in `/etc/docker/daemon.json`), the `docker` step added `max-size` and `max-file` to that driver, which
  refuses them, so Docker did not start again: right after the run, or at the next restart, update or reboot when
  containers were running. The step still said CHANGED, and the audit's `dock.log_rotation` passed. The step now
  adds log rotation only for the `json-file` (Docker's default) and `local` drivers, and leaves `daemon.json` as it is
  for another driver. A logging plugin, such as Loki's, no longer gets them either: when it keeps a copy of the logs on
  the server, set its `max-size` and `max-file` yourself. When `max-size` or `max-file` is already set for a driver
  that refuses them, the step fails and adds a to-do with the command that removes them. A failed Docker restart also
  fails the step, with a to-do.
  `dock.log_rotation` reads the driver: PASS for `local` and `journald`, which limit their own size, FAIL when Docker
  will not start because of these options, and INFO for another driver.
- `server-audit.sh`: a control character, such as the escape character, in a file or process name that a check
  reports (`kern.suid`, `kern.world_writable`, `net.exposure`) no longer makes the `--json` report invalid or reaches
  your terminal as an escape sequence. Any local user can create such a name. The JSON report writes these characters
  as `\u00XX` escapes, so `jq -r` still gives back the exact name, and the screen shows each one as `?` (a tab or a
  newline as a space). The screen does the same for the C1 controls in UTF-8, such as U+009B, which xterm and GNOME
  Terminal read as the start of an escape sequence.
- The saved answers (`/etc/server-prep/server-prep.conf`) now keep `LAPTOP_MODE`, so a re-run with `--config` keeps
  laptop server mode on a machine without a battery (an older saved file gets the line at its next run). The file
  overrides the environment, so the audit's `sys.laptop` fix hint now says to set `LAPTOP_MODE=yes` in it instead of
  using `sudo env LAPTOP_MODE=yes`. `server-prep.conf.example` now lists `AUDIT_SCRIPT` (empty = found automatically).
  The new `scripts/check-consistency.sh` fails when any of these drift apart: the step list, the `run_step` calls, the
  step functions, the README step table, the config example, the saved answers, the plan summary, the secret prompts
  and the audit checks (each step's check is marked with a `# step:` comment). `scripts/check.sh` and
  `tests/exit-status.sh` run it (#35).
- The setup console, the brand guidelines and the E2E reports moved to <https://server-prep.exceev.com/>. Links to
  the old address, `exceev-consulting.github.io/server-prep/`, redirect there.
- The README and the wiki said the audit has 59 checks, an old count. `scripts/gen-data.sh` now writes the real number
  into them, and `scripts/gen-data.sh --check` fails, with the file and line, when one gives another number.
- `rollback.sh` could lock you out after a run that moved SSH: SSH went back to its old port (often 22), but UFW,
  which the run turned on, no longer allowed that port, and Endlessh still held port 22 when another run had installed
  it. Before it restarts SSH, it now stops Endlessh whenever it is on and SSH goes back to 22, allows the old SSH port in
  UFW from the same addresses as the run's SSH rule, deletes the Endlessh rule, which would have left the old SSH open
  to everyone on 22, and checks the restored files with `sshd -t`. It starts with a warning to run it from the console,
  not over SSH, and prints what it does not undo.
- Fix: the SSH step left the old SSH port open when `/etc/ssh/sshd_config` or another file in
  `/etc/ssh/sshd_config.d/` had its own `Port` line (for example `Port 22`). sshd listens on every `Port` line it reads,
  so every re-run moved SSH again, Endlessh skipped port 22 and the audit kept warning about it. The step now comments
  out those `Port` lines, in the file a symlinked drop-in points to (each file is backed up first and put back by
  `rollback.sh`). If SSH still listens on an old port after the move, the step fails, names the port and keeps that
  port's temporary UFW rules; once the line that sets it is gone, a re-run restarts SSH and deletes them. On a server
  prepared earlier, run `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ssh,endlessh --dry-run`,
  then the same command without `--dry-run` (not `--yes`, which skips the second-terminal login test).
- With `PANEL=openship`, the daily AIDE check no longer fills with Openship's deploy changes: it now leaves out
  `/var/lib/openship` (except its SSH key folders), `/etc/openship/modules`, the OpenResty configs (`/etc/openresty`,
  `/usr/local/openresty/nginx/conf`) and the certificates certbot rewrites (`live`, `archive`, `csr` and `keys` under
  `/etc/letsencrypt`). Openship's SSH keys, certbot's renewal settings, `renewal-hooks` and `cli.ini` are still
  checked. On the server that runs the Openship API, auditd also logs every change to its SSH key folders
  (`/etc/openship/ssh-keys`, `/var/lib/openship/ssh-keys`, `/var/lib/openship/host-ssh`; `sudo ausearch -k panel`).
  The audit shows both as INFO (`mon.auditd_panel`, `mon.aide_panel`). On a server prepared earlier, set
  `PANEL=openship` in `/etc/server-prep/server-prep.conf` and run:
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only aide,auditd --yes`. If AIDE already had a
  baseline, the run's to-do list says how to rebuild it. Other panels get the same files as before.
- `server-audit.sh --json` now writes `"schema_version": 1` right after `version`, so a program can tell when the
  format changes; the other keys do not change. The format is described in [docs/json-output.md](docs/json-output.md):
  every field, what PASS, WARN, FAIL and INFO mean, the score formula, the exit codes and every check id, with a JSON
  Schema in `docs/schemas/server-audit.schema.json`. `./server-audit.sh --help` links to it.
- Fix: on a server set to another language (for example Ubuntu installed in French), `server-audit.sh` reported UFW as
  inactive (FAIL), counted every port as reachable from the internet and found no swap, because `ufw` and `free`
  print those lines in that language. The audit now reads every command's output in English. In `server-prep.sh`, the
  firewall step no longer says CHANGED on every re-run there, the SSH test hint names the right address again, and
  the report shows the firewall status in English, like the audit.
- Each `server-prep.sh` run, applied or dry run, also writes the report as JSON next to the Markdown one
  (`server-prep-report-<host>-<date>.json`, root only, with a copy in your home). An agent or a script can read from it
  which steps changed or failed, the audit before and after, the files changed and what is still to do. Step results use
  stable values (`changed`, `already_ok`, `skipped`, `failed`, `would_change`). The file holds no token and no full
  public key. Both report copies in your home are now written as your user, mode 600. The Markdown report's "Root SSH
  allowed from" row now lists the sources on a run without the users and ssh steps too, as the JSON does.
- The SSH safety check now warns when `ADMIN_IPS` is empty, the firewall is on and SSH is allowed only from the panel's
  IP (`PANEL_ACCESS=public` with `PANEL_IP`) or only through the Cloudflare tunnel (`PANEL_ACCESS=cloudflared`). The
  firewall then blocks the test command with the local IP from your machine, so it says to test from the panel's host
  as root with the panel key or through the tunnel with `cloudflared access ssh` instead, or to add your IP to
  `ADMIN_IPS` and re-run the firewall step. The test command itself is unchanged.
- **Security:** CrowdSec, cloudflared, Telegraf and Tailscale now get their security fixes automatically. They come from
  their own repositories, which unattended-upgrades skipped, so a fix waited until someone upgraded by hand. The
  `unattended` step adds their repositories (new setting `THIRD_PARTY_AUTO_UPDATE`, `yes` by default), and the new audit
  check `upd.third_party` warns when an installed one is left out. Each update restarts that tool for a moment (SSH
  over Tailscale pauses a few seconds). On a server prepared before, run:
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only unattended --yes`.
- **Security:** Docker, cloudflared and CrowdSec are now installed only after their repository keys match the
  fingerprints the vendors publish, as Telegraf already was. Only that one key is kept, in `/etc/apt/keyrings/` (a
  file that bundles another key or a secret key is refused), and each repository is pinned at priority 900, so an
  older Ubuntu Pro (ESM) or distro build cannot win. CrowdSec no longer runs its remote install script
  (`curl https://install.crowdsec.net | sh`) as root: server-prep adds the repository itself. If that fails (download,
  wrong key, `apt-get update`), the `ips` step now FAILS instead of quietly installing the old distro CrowdSec. A
  distro CrowdSec is now found by where it comes from, not by its version string, so the Debian 13 and Ubuntu 26.04
  builds (`1.4.6-10`, `1.4.6-10.1`) are replaced too. Re-runs check the keys already in place (Telegraf's too), and
  check and pin a Docker CE or cloudflared installed from its vendor's repository; one installed another way is left
  as it is. Another source for the same repository, such as the `docker.list` of an older Docker guide, is removed
  (backed up first, and `rollback.sh` puts it back): apt refuses one repository listed with two keys. The new audit check `upd.repo_keys` warns when
  an installed Docker CE, CrowdSec, cloudflared or Telegraf is not from its vendor's repository, not pinned at 900,
  or signed by a key without the published fingerprint, when a source has `trusted=yes` (apt then checks no
  signature), and when `gpg` is missing so the keys cannot be checked. On a server prepared before, run
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only docker,ips,telegraf,cloudflared --yes`.
- `--dry-run` on a server without `jq` (when `server-preconfig.sh` was not run first) no longer shows the Docker CE
  step as FAILED with "/etc/docker/daemon.json is not valid JSON". The dry run only prints the `jq` install, so the step
  now says it would check that file and merge the log rotation if it is missing.
- `server-audit.sh` now has an INFO check for each of the three steps it did not cover. `sys.laptop` shows whether
  closing the lid is ignored in the logind config and names any sleep target that is not masked. It runs only on a
  machine with a battery or the laptop step's drop-in, because `server-preconfig.sh` masks sleep on every server.
  `mon.telegram` shows whether `/etc/server-prep/telegram.env` is owned by root with mode 600 and whether the SSH
  login hook is in `/etc/pam.d/sshd`, and never reads that file, which holds the bot token.
  `panel.cloudflared` shows whether the `cloudflared` service is active or cloudflared runs as a panel service in a
  container. INFO checks never change the score or the exit code.
- `server-prep.sh --upgrade` updates a downloaded copy to the latest release. It downloads the release files, checks
  each one against the release's `SHA256SUMS`, shows the version change and asks first (`--yes` skips the question,
  `--dry-run` only checks). The old files are kept in `.server-prep-old/`. Nothing is installed on the server: re-run
  the steps the release notes name. In a git clone it tells you to use `git pull`. The audit's `upd.server_prep` hint
  now gives this command.
- New audit check `upd.server_prep`: it compares the server-prep version used on the server with the latest release
  on GitHub. It is INFO, and WARN only when a newer release fixes a security problem, with where to get it. It reads
  the version from `server-prep.sh` next to the audit, or from the last report. `--no-network` skips it.
- The `logging` step no longer adds `/swapfile` to `/etc/fstab` or reports "swap created" when creating the swap
  file fails: it removes the partial file and the step shows FAILED. When `swapon` refuses a `fallocate` swap file
  (some filesystems), it writes the file with `dd` instead.
- The `/new-server` guide checks SSH journal entries and panel connection settings when validation fails.
- `server-preconfig.sh --check --json` prints the result as one JSON object, so an agent can read it instead of colored
  text. The object holds facts about the server (OS, VM or bare metal, network manager, Tailscale) and each check with
  an id, a status and, when the script knows it, how to fix it. The lines for people go to stderr, and the exit code
  does not change. WARN and FAIL lines now show their fix on a separate `fix:` line.
- The SSH safety check now also prints the test command with the server's Tailscale IP when `PANEL_ACCESS` includes
  `tailscale`. When `ADMIN_IPS` is empty and the firewall is on, it shows only that command, because the firewall blocks
  SSH on the local IP. Before, it showed only the local IP, so with Tailscale-only access the test timed out and could
  lead to a wrong answer. It also reminds you to keep the current terminal open. Without Tailscale, or when
  `tailscale ip -4` gives no address, the test command is unchanged; with Tailscale-only access and the firewall on, a
  second line warns that the firewall may block it and says to check `tailscale status` first.
- The daily Telegram report now shows `rkhunter warnings: 0` for a clean log, without an extra `-` line.
- **Security fix:** server-prep no longer writes secrets to a readable log or shows them on screen. The Cloudflare tunnel
  token shows as `***` in the log and in `--dry-run` output. `/var/log/server-prep/` is now readable by root only
  (folder 700, logs 600), and the next run also fixes the folder and the old logs of servers set up before. The CrowdSec
  enroll key is typed hidden. `server-prep-notify` gives the Telegram bot token to curl on standard input instead of on
  its command line, where `ps` showed it. To update that script, run its step again; it keeps the bot token already
  installed: `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only telegram --yes`. New audit check
  `mon.prep_secrets` warns while the log folder or the Telegram script is still in its old state.
  Logs from 1.1.1 and older could be read by every local user and can hold the tunnel token. If one of them left the
  server (pasted, copied, backed up), rotate the token: refresh it on your tunnel in Cloudflare Zero Trust, run
  `sudo cloudflared service uninstall` from a session that does not go through the tunnel, then
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only cloudflared` and type the new token at the
  hidden prompt.
- **Security fix:** the firewall step said CHANGED even when the ufw-docker rules could not be set up (download blocked,
  checksum mismatch, `ufw-docker install` failed, or rules not loaded), so Docker-published ports could still bypass UFW.
  The step now shows FAILED, the report says whether Docker ports still bypass UFW, and `server-prep.sh` exits 1.
  Scripts that run it will now see this failure. A re-run that changes nothing now shows `OK (already)` instead of
  CHANGED.
- **Security fix:** the audit's "Docker vs firewall" check passed when the DOCKER-USER chain only had CrowdSec or
  manual DROP rules, even though published container ports still bypassed UFW. It now passes only when the ufw-docker
  rules are loaded, with both the `ufw-user-forward` and `ufw-docker-logging-deny` jumps (or Docker's iptables
  management is off). If a server now shows this FAIL, re-run the firewall step:
  `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --yes`.
- Stop interactive `server-prep.sh` runs when no terminal can be opened, instead of silently accepting defaults. `--yes` still works without a terminal.
- End-to-end tests ([docs/e2e-tests.md](docs/e2e-tests.md)): every supported system boots in a KVM virtual machine
  from its official cloud image and goes through `server-preconfig.sh`, a dry run, the interactive questions, a real
  run, SSH and Docker-vs-firewall checks from outside, a second run that must change nothing, and a reboot, with the
  audit at each stage. `main` and pull requests (from forks: only those of collaborators) get an HTML report on
  GitHub Pages ([latest](https://exceev-consulting.github.io/server-prep/e2e/main/)). The setup console links to
  them (**Test reports**), and `tests/e2e/preview.sh` shows the same pages from a local run.
- Security: on Debian, where UFW is not installed by default, container ports published with `-p` bypassed UFW until
  the first reboot. The ufw-docker rules were written, but `systemctl restart ufw` did not load them. server-prep now
  loads them with `ufw reload`. Found by the new end-to-end tests.
- After a UFW reload, CrowdSec's bans covered the server again but not container ports: the reload removes the bouncer's
  rule from the DOCKER-USER chain. server-prep restarts the bouncer after reloading UFW, and `server-audit.sh` WARNs
  (`ips.crowdsec_bouncer`) when the rule is missing.
- Ubuntu 22.10+ (sshd started by `ssh.socket`): the SSH step could fail with "Address already in use" and roll back,
  and the rollback could then leave no SSH at all. server-prep now stops sshd before it restarts `ssh.socket`, and both
  rollback scripts do the same. If the restart that closes the old SSH port fails, the step rolls back too.
- `server-preconfig.sh` enables `ssh.socket` instead of `ssh.service` where sshd is socket-activated, and `--check`
  accepts it. Enabling both made the later port change fail.
- Rollbacks: when the SSH restart failed, the 10-minute rollback timer stayed armed and could undo a re-run made in
  the meantime; it is now stopped, like any timer left by an earlier run. `rollback.sh` stops the Endlessh tarpit before
  SSH goes back to port 22, and restarts the CrowdSec bouncer after its UFW reload.
- Ubuntu 24.04: the Endlessh tarpit never ran. Its packaged unit hides `/run`, which systemd 255 can't set up, so it
  exited at once (226/NAMESPACE) while the step reported CHANGED, and a re-run FAILED. server-prep's override now hides
  only `/var` and makes the rest read-only, and the step checks that port 22 really listens.
- Ubuntu 22.04: apport kept running after the services step "disabled" it, so `fs.suid_dumpable` could go back to 2
  and every re-run reported the step as CHANGED. For a unit made from an init script, `systemctl disable --now` does not
  stop it: server-prep now stops it in a second call.
- The default admin user `admin` could not be created on Ubuntu: its cloud images already have an `admin` group, so
  `useradd` refused and the users step FAILED with no reason given. The user now joins that group, and a failure says why.
- **Security fix:** the audit's "Exposed TCP ports" check listed a port as firewalled when a UFW application profile
  opened it (`ufw allow OpenSSH`, `ufw allow 'Nginx Full'`), so it did not count ports open to the internet. It now
  reads the ports of profile rules, including IPv6 copies and long profile names. A rule that opens a whole protocol
  (`ufw allow proto tcp from any to any`, shown as `Anywhere/tcp`) now counts too. On servers with such rules the count
  can rise to a WARN (4 ports or more) or a FAIL (6 or more); on a FAIL, `server-audit.sh` exits 1. Servers set up
  only by server-prep are not affected: its firewall step adds port rules, not profiles.
- **Security fix:** the audit's "Exposed TCP ports" check listed a port as firewalled when a UFW rule opened it to one
  of the server's own addresses (`ufw allow to 203.0.113.10 port 80 proto tcp`, shown as `203.0.113.10 80/tcp`) or to
  a network that holds one, so it did not count a port open to the internet. Such a rule now counts like a rule to any
  address for the sockets that listen on that address, or on all addresses of its family (an IPv4 rule never opens a
  socket bound to an IPv6 address, and the reverse). Private and tailnet addresses count too: behind 1:1 NAT or a port
  forward, the internet reaches the server on one. A rule to an address the server does not have, or to a link-local
  one (`fe80::`), still opens nothing.
  On servers with such rules the count can rise to a WARN (4 ports or more) or a FAIL (6 or more); on a FAIL,
  `server-audit.sh` exits 1. Servers set up only by server-prep are not affected: its firewall step adds rules without
  a destination address.
- `server-prep.sh` exits 1 when a step fails or the run stops early, and an unknown `--only` or
  `--skip` name exits 2 with the valid steps.
- Avoid an unset-variable error when `server-prep.sh` is passed to bash through standard input or `bash -c`.
- Do not look for `server-audit.sh` in the current folder when `server-prep.sh` comes from standard input or `bash -c`.
- [Wiki](https://github.com/exceev-consulting/server-prep/wiki): beginner path, concepts, panels, troubleshooting, FAQ,
  glossary, architecture and roadmap. Its source lives in `wiki/` and `.github/workflows/wiki.yml` publishes it.
- Codex and other coding agents now get the project rules: they live in a new `AGENTS.md` (project map, safety rules,
  commands, script conventions, a definition of done and the problems already fixed), which `CLAUDE.md` imports for
  Claude Code. `docs/` and `.github/` each get a short `AGENTS.md` with their own rules.
- Discussions forms for Q&A, Ideas and Show and tell (setups and compatibility reports).
- [Brand guidelines](https://exceev-consulting.github.io/server-prep/brand/) on the setup console site: the logo, its
  files to copy, the colours, type, interface parts and voice. Links to the repository and the site now show a preview
  card, the site has an iPhone home-screen icon and a PNG favicon for older browsers, and its colours live in one file,
  `site/tokens.css`. `scripts/check-tokens.sh` fails CI when a copy of them drifts. The setup console now loads
  IBM Plex Mono SemiBold, so its name in the top bar matches the logo.
- New logo: a keyhole cut out of one rounded tile, black on light and white in dark mode. In the README
  and the setup console (with an SVG favicon that follows the browser theme). Files in `.github/assets/`.
- New [setup console](https://exceev-consulting.github.io/server-prep/) (`site/`): pick a VPS or a dedicated
  server, a panel (Coolify, Dokploy, Openship) and an access route, and see the open ports, who can log in, every
  step, the commands in order and a ready config file. Its data is generated from the scripts by
  `scripts/gen-data.sh`, and CI checks it stays in sync.
- The `update` step also installs `vim`. Fresh Debian servers only ship `vim-tiny` (or `nano`).
- New guide [docs/cloudflare-tunnel.md](docs/cloudflare-tunnel.md): publish apps through a Cloudflare Tunnel
  run from Coolify's Cloudflared template, close 80/443, and put a Zero Trust login in front of admin tools.
- New guide [docs/monitoring.md](docs/monitoring.md): server and Docker metrics with Telegraf, InfluxDB 2.8
  and Grafana, through Cloudflare Access with a service token.
- `extras/telegraf/telegraf.conf.example`: one complete Telegraf config (system + Docker metrics, Cloudflare
  Access headers, secrets from `/etc/default/telegraf`). It replaces `influxdb.conf.example`: if a server has
  `/etc/telegraf/telegraf.d/influxdb.conf`, delete it when switching, or metrics are sent twice.
- The `telegraf` step's to-do now tests with `--once`, which really sends data, after loading the
  secrets from `/etc/default/telegraf`.
- Releases also ship `telegraf.conf.example`, and the scripts' messages link to the guides on GitHub, so a
  release download (without the repo) has everything they mention.
- New `./server-prep.sh --config FILE --validate` checks a config file before a run, without root and without running
  it. It prints one line per problem with its line number and what to do (an unknown setting with a "did you mean", a
  bad yes/no value, access method, port, IP, time or admin user name, a placeholder or private key, a secret left in the
  file or pasted into the wrong setting, such as the Telegram bot token as the chat id, a line or value that would run a
  command, even through escapes or invisible control characters) and exits 1 when there is an error. It never prints a
  secret.
- Codex now finds the four skills (`new-server`, `audit-review`, `monitoring`, `add-step`): `.agents/skills` is a link
  to `.claude/skills`, so Claude Code and Codex read the same files. In Codex, type `$new-server` or pick a skill from
  `/skills`. On Windows, clone with symlinks turned on (see `AGENTS.md`).
- Fix: `server-preconfig.sh --static-ip` left part of the old interface block active in `/etc/network/interfaces`
  when the block had a comment, a blank line or an unindented line in the middle, as in the block the Debian installer
  writes for a fixed IP. The lines after it, such as `dns-nameservers`, then became options of the loopback interface
  `lo`. The script now comments out every line of the old block, up to the next `iface`, `auto`, `allow-*`, `source` or
  other stanza line, and leaves comments and blank lines as they are. A re-run also repairs a file an older version
  left half commented out.
- `scripts/check.sh --only docs` checks the workflows and the Markdown files: actionlint on `.github/workflows/`,
  yamllint on `.github/`, markdownlint-cli2 on the Markdown files, and lychee (offline) on relative links and their
  anchors. Their settings are in `.yamllint.yml`, `.markdownlint-cli2.yaml` and `lychee.toml`. No CI job runs this
  section yet (part of #39).

## [1.1.1] - 2026-10-19

- Fix: changing a password failed with "BAD PASSWORD: ... error loading dictionary". The `update` and `auth`
  steps now install `cracklib-runtime` and build the password dictionary. New audit check `acc.password_dict`.
- **Security fix:** on a server where Docker was already running, the ufw-docker rules were skipped, so published
  container ports (80/443...) still bypassed UFW. The firewall step now always applies them and checks they are loaded.
  Re-run it on servers set up with 1.1.0: `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --yes`.

## [1.1.0] - 2026-10-19

First public release.

- **`server-preconfig.sh`**: first setup of a new server. SSH + sudo, hostname, network saved so it survives reboots,
  no sleep, Tailscale. It ends with a check that the server will come back on its own after a reboot or a power cut.
- **`server-prep.sh`**: secures the server step by step, with questions or from a config file.
  - SSH with keys only on a new port, with a 10-minute auto-rollback until you confirm a new login works.
  - UFW firewall that also covers Docker ports ([ufw-docker](https://github.com/chaifeng/ufw-docker), pinned and checksum-verified).
  - fail2ban and CrowdSec, automatic security updates, safer kernel settings, auditd, rkhunter, AIDE.
  - Optional: Telegraf, Telegram login alerts, Cloudflare Tunnel, SSH tarpit.
  - `--dry-run`, a backup of every file it changes, and a Markdown report.
- **`server-audit.sh`**: read-only security and panel-readiness check (console, text, Markdown, JSON, TSV).
  It runs before and after server-prep, so you see what changed.
- **Works with any panel** that manages servers over SSH with a key: Coolify, Dokploy, Openship...
- **VPS or dedicated server**: Ubuntu 22.04 / 24.04 / 26.04 and Debian 12 / 13.
- Claude Code context and skills for guided setups.
