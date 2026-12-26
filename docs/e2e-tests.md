# End-to-end tests

The end-to-end tests run the three scripts for real, on a fresh server, the way an operator would. Each
supported system gets its own virtual machine, booted from the official cloud image that VPS providers use.
The tests log in over SSH, answer the questions, change the SSH port, reboot, and check the result from
outside, like a person would. Then they write an HTML report.

Why VMs and not containers: [docs/decisions/0002-e2e-test-platform.md](decisions/0002-e2e-test-platform.md).

## Where to see the results

| Report | Address |
|---|---|
| Last run on `main` | <https://server-prep.exceev.com/e2e/main/> |
| A pull request | `https://server-prep.exceev.com/e2e/pr-<number>/` |
| All reports | <https://server-prep.exceev.com/e2e/> |

- Every pull request that changes a script or the tests runs them. A comment on the pull request gives the link
  and the result. A pull request from a fork gets a report only when its author is an owner, member or
  collaborator of the repository: the files its VMs write would otherwise be hosted on the project site. The
  results of the others stay in the checks of the pull request.
- When the pull request is merged or closed, its report is deleted. A merge starts a new run on `main`, and that
  run replaces the `main` report.
- The tests also run every Monday, which catches changes in the distributions themselves.
- The `e2e` workflow keeps each run's results and report as artifacts for 90 days, the most GitHub allows.

## What runs

Each system (Debian 12 and 13, Ubuntu 22.04, 24.04 and 26.04) goes through these scenarios, in order:

| Scenario | What it checks |
|---|---|
| `boot` | The cloud image matches its published checksum, boots, and the provider-style user logs in over SSH. |
| `audit-fresh` | The audit exits 1 on a fresh server and FAILs the firewall, intrusion prevention, password policy, kernel settings and password login. |
| `preconfig` | `server-preconfig.sh --check`, a run without Tailscale, then `--check` again, with no FAIL. The hostname is set, `/etc/hosts` maps it on its `127.0.1.1` line, and `--check` says cloud-init keeps both at boot. |
| `prep-dry-run` | First puts an uncommented `Port 22` in `/etc/ssh/sshd_config.d/10-e2e-port.conf`, as some provider images ship one. Then `server-prep.sh --dry-run` with [tests/e2e/ci.cfg](../tests/e2e/ci.cfg) changes no file in `/etc` (that drop-in included), no package and no unit, its JSON report (mode 600) lists the steps with stable results, and both report copies in `~ops` belong to `ops` with mode 600. |
| `prep-interactive` | The same dry run, answering every question at a terminal like a person. |
| `prep-run` | The real run (`--yes`) exits 0, no step FAILs, the panel's key logs in as root on port 822, and the JSON report lists the same steps as the Markdown one. The SSH step reports that its automatic login check passed before it closed port 22, sshd listens on 822 only, and no SSH rollback timer is left armed. |
| `ssh-access` | The admin logs in with a key and can use sudo, the provider user and root with the admin key are refused, password login is off, root is refused from an address that is not the panel's, and port 22 gives no login: the Endlessh tarpit really listens there. `sshd -T` lists only port 822, and the planted `Port 22` line is commented out. |
| `docker-firewall` | A container published with `-p` answers inside the server but not from outside. With a `ufw route allow` rule it does answer, which proves the test goes through the firewall. |
| `audit-prepared` | First, the security updates pending, read as the audit reads them, from the package lists as the run left them. The archive can publish one while the tests run (issue #246), and a later `apt-get update` (the `docker`, `ips` and `telegraf` steps, apt's daily job) then shows it. When the security index in those lists came out after the update step began (apt gives each index file the server's `Last-Modified` time), the test upgrades those packages only and names them in a note. Otherwise the update step saw them and the scenario fails, naming them. The scenario log lists them either way. The time is the whole security index's, so once the archive publishes anything in that suite after the update step began, every pending security update passes with the note. Rarely, a mirror that gave the update step an older index makes the scenario fail although the step never saw the update: run it again. Then the audit exits 0 with 0 FAIL, its JSON report has `schema_version` 1 and matches [docs/schemas/server-audit.schema.json](schemas/server-audit.schema.json) when the machine that runs the tests has Python's `jsonschema`, the checks a prepared server must pass are PASS, the checks of steps the test config leaves out (`sys.laptop`, `mon.telegram`, `panel.cloudflared`) are absent, and the "hard-won gotchas" of `AGENTS.md` hold. |
| `audit-world-writable` | Makes two folders in `/etc`: one at 0777, as Dokploy's installer left `/etc/dokploy` before 2026-11-12 (issue #211), and one at 1777, world-writable with the sticky bit. The audit exits 1: `kern.world_writable` FAILs, names the 0777 folder and gives `sudo chmod o-w <path>` as the fix, and it does not report the sticky folder. Once that fix runs on the 0777 folder, the audit exits 0 and `kern.world_writable` passes, with the sticky folder still there. Then both folders go. |
| `prep-rerun` | A second run reports every step as `OK (already)` or `SKIPPED`. One exception: the update step may say `CHANGED` when its only change was upgrading packages that were already installed, because a repository (Docker's, for example) published a new release between the two runs. The scenario then passes with a note that names each package and its old and new version. A release that adds a new package (a new kernel package pulled by Ubuntu's `linux-image-generic`, for example) still fails the scenario. Then a `--only firewall` run (what the to-do says when a panel installs Docker later) keeps container traffic going through UFW and CrowdSec. The saved answers in `/etc/server-prep/server-prep.conf` keep `DISABLE_SERVICES` and `LAPTOP_MODE`, and a `--yes` re-run of the `services`, `laptop` and `telegram` steps from them reports each one as `OK (already)` or `SKIPPED`. |
| `dokploy-overrides` | With no real Dokploy: writes the two files that a save in Dokploy's server Security dialog writes, `/etc/ssh/sshd_config.d/00-dokploy.conf` (`PermitRootLogin prohibit-password`) and `/etc/fail2ban/jail.d/dokploy.local` (its own `ignoreip`, with an example address), and deletes `zz-server-prep.local`, as on a server prepared before it existed. fail2ban's whitelist then lacks the tailnet. The audit warns in `ssh.dropin_override` and `ssh.root_login` (both name `00-dokploy.conf`) and in `ips.f2b_ignoreip` (the missing addresses, set by `dokploy.local`). A re-run of the `ssh` and `ips` steps changes nothing in SSH but adds a to-do naming `00-dokploy.conf`, creates `zz-server-prep.local`, and its own audits see `ips.f2b_ignoreip` go from WARN to PASS: `fail2ban-client get sshd ignoreip` holds both tailnet ranges (IPv4 and IPv6), the admin address and Dokploy's address. Then Dokploy's files go, and the whitelist is server-prep's again. Last, an `Include` inside a drop-in (issue #250): `00-e2e-nested.conf` includes `/etc/ssh/e2e-nested.d/*.conf`, whose file sets `MaxAuthTries 6`, and `ssh.dropin_override` names that file. An audit without root, with `sshd_config.d` at mode `0711`, gives `ssh.dropin_override` INFO (cannot list the drop-ins), not a false "no `Include` line". Then these files go and the folder has its mode back. |
| `firewall-rerun` | Before the run: a rule of the operator, a look-alike (`http` on 8443) and two rules as an older version added them. A firewall run with answers A (a second admin address, 80/443, two extra ports) tags the old 80/tcp rule and deletes the SSH rule of the removed address. A dry run with answers B lists A's rules in the plan, prints the deletes and changes no rule. The real run with B deletes A's rules, IPv6 copies included, and keeps B's, the operator's rule, the look-alike and the Endlessh rule; the admin still logs in on 822. With the operator's `deny 8080/tcp` in the place of B's extra port and an SSH rule of earlier answers added back, a run with B still deletes that SSH rule, keeps the deny, warns and exits 0: a rule held on another port than SSH's holds nothing back (issue #249); B's extra port is then put back by hand. When `IPV6=yes` in `/etc/default/ufw`, answers C then drop the SSH sources (so they ask for `limit 822/tcp`) and ask for 9443/tcp in place of B's 8080/tcp, while two rules of the operator for one IP version are in their place: `limit from ::/0 to any port 822 proto tcp` and `allow from 0.0.0.0/0 to any port 9443 proto tcp`, which `ufw show added` prints as `limit 822/tcp` and `allow 9443/tcp`. The harness keeps SSH through its own `e2e harness` rule for its address, above the new rate-limited one. The dry run and the run add each wanted rule for the IP version the operator's rule leaves out (`limit from 0.0.0.0/0 ...` and `allow from ::/0 ...`); the run exits 0, leaves the operator's rules as they are (no comment), deletes the tailscale0 SSH rule and B's extra port, `ufw status` allows 9443/tcp for IPv4 and IPv6, the admin still logs in, and a second run changes no rule. A run with the CI answers then puts the firewall back: it deletes server-prep's halves and leaves the operator's rules, which go by hand. Then the operator denies a network on the SSH port, after the SSH rules and an old extra port of earlier answers (9200/tcp): with answers D, which add an admin address in that network and drop the tailnet, the plan and the dry run keep the tailnet SSH rule and delete the old extra port alone, the run does the same (issue #249), warns that the deny comes first and fails, and user.rules shows the deny before the new rule. The to-do's `ufw delete` and `ufw insert` commands, whose number counts the rules once the old extra port is gone, then put the new rule above the deny, and a run with answers D exits 0 and deletes the tailnet rule. Once the deny is gone, a run with the CI answers deletes D's rule (issue #247). Then answers E (an admin network that holds the harness's address, no tailnet) with the operator's deny of a part of that network after the tailscale0 rule: the run exits 0, deletes the tailscale0 rule and warns that what comes in on tailscale0 from that part is refused from now on, the to-do's `ufw insert` puts a rule of the operator's for it above the deny, and a run with the CI answers puts the firewall back. Last, answers F (no SSH sources, so `limit 822/tcp`, and no tailnet) with an old extra port of earlier answers and an SSH rule of earlier answers for an address, then the operator's deny of its network: that rule is the deny's exception, so the run keeps the rules of earlier answers on the SSH port (the tailnet SSH rule too), deletes the old extra port, warns and exits 1; the to-do's command re-adds it with a comment of the operator's (`kept: ssh admin`), which ufw puts in its place before the deny, and the next run with F exits 0 and leaves it. The harness keeps SSH through its own rule throughout, and a run with the CI answers puts the firewall back. |
| `docker-log-driver` | Only the `json-file` and `local` log drivers take `max-size` and `max-file` (issue #239). With `"log-driver": "journald"` and no `log-opts` in `/etc/docker/daemon.json`, Docker restarts and logs to journald, and a run of the `docker` step alone says `OK (already)`, leaves the file as it is and Docker running, and `dock.log_rotation` passes. With journald and `max-size` (Docker would not start with that file, so it is not restarted), the step fails with the to-do that removes the options, leaves the file, and `dock.log_rotation` FAILs with that same command as its fix. The command, run as root, removes `max-size` and Docker restarts with journald. Then the prepared `daemon.json` comes back, Docker restarts with it, and `DOCKER-USER` still sends traffic through UFW (IPv4 and IPv6) and CrowdSec. |
| `panel-ports` | A container publishes 8000, as Coolify publishes its dashboard (issue #262). While ufw-docker keeps it closed, the audit's `net.sensitive_ports` passes. A firewall run with `EXTRA_PORTS="8000/tcp"`, the old example, exits 0, warns that 8000 is usually Coolify's dashboard, names it in the report's to-do and adds the rules it asks for, `route allow` included. The audit then warns in `net.sensitive_ports` and names 8000. A run with the CI answers deletes the 8000 rules. |
| `openship-paths` | With no real Openship: makes the folders where the Openship API keeps SSH keys, then re-runs the `aide` and `auditd` steps with `PANEL=openship`. auditd loads a watch (key `panel`) on each folder, AIDE accepts the excludes, and `aide --path-check` shows that Openship's deploy files and certbot's certificates are left out while the SSH keys, certbot's hooks and its renewal settings stay checked, and that the `/etc/letsencrypt` folder itself gets its own rule, without the timestamps certbot's lock file changes. The run's to-do asks to rebuild the existing AIDE baseline. Each `aide` call gets 300 s and the path checks run side by side: aide-common 0.19.2 (Ubuntu 26.04) waits up to 100 s per call while `/var/lib/apt/lists/partial` is not empty, as after a failed `apt-get update`. |
| `reboot` | The server comes back, root and the admin log in on 822, no unit failed, and the tarpit is back on port 22. The hostname set by `preconfig` and its `/etc/hosts` line survive the reboot: cloud-init does not put the VM's name back. |
| `audit-rebooted` | The same look at the pending security updates as `audit-prepared`, against the update step of `prep-rerun`. Then still 0 FAIL after the reboot, and the gotchas still hold (`log_martians`, `suid_dumpable`...). After `openship-paths`, the audit also sees the Openship watches, loaded again at boot, and the AIDE excludes. |
| `preconfig-after` | `server-preconfig.sh --check` has no FAIL on the finished server. |
| `rollback` | Last, because it undoes the run: prep-run's `rollback.sh`, started outside SSH as from a console, prints the console warning and what it does not undo, stops Endlessh, and SSH answers on port 22 again, with the planted drop-in back to its `Port 22` line and a UFW rule of its own for the admin address and without the Endlessh rule that allowed 22 from anywhere. |

A scenario that needs a step that failed is skipped, with the reason in the report.

The VM's network uses the documentation range `198.51.100.0/24`. The machine that runs the tests reaches it from
`198.51.100.2`, which plays both the admin's workstation (`ADMIN_IPS`) and the panel server (`PANEL_IP`).
For UFW and ufw-docker it is a public address.

Not tested: Tailscale, CrowdSec enrolment, Telegram, Cloudflare Tunnel and InfluxDB (they need accounts or
secrets), adding the server to a real panel, laptops and desktops.

## Cloud images

[tests/e2e/images.tsv](../tests/e2e/images.tsv) gives each system's image and the checksum file published next to it.

- Ubuntu: the `release/` folder of each version on [cloud-images.ubuntu.com](https://cloud-images.ubuntu.com/releases/).
- Debian: the newest dated build folder on [cloud.debian.org](https://cloud.debian.org/images/cloud/), such as
  `trixie/20261111-2659/`, not `latest/`. Debian rewrites `latest/` in place while it publishes a build, and for
  hours its `SHA512SUMS` did not list the image, so `boot` failed on every run
  ([#212](https://github.com/exceev-consulting/server-prep/issues/212)). A dated folder no longer changes once
  published. If the newest build is not complete yet (its `SHA512SUMS` does not list the image, or the image is
  missing or does not match), the test takes the build before it. The `boot` log names the build, and the report
  links its image, or the list of builds when it cannot read that list. The CI image cache key
  (`run.sh --image-key`) skips the same incomplete builds: it checks that the build's image is there with a `HEAD`
  request, so an older build's image is not cached under the newest build's key.
- Either way, the weekly run picks up a new image the week it comes out. `bash tests/e2e-images.sh` tests this choice
  with a fake download server.

## Run it on your machine

You need Linux with QEMU and, for speed, access to `/dev/kvm`. No root is needed.

```bash
sudo apt install qemu-system-x86 qemu-utils xorriso    # once
tests/e2e/run.sh --list-os
tests/e2e/run.sh --os debian-13                        # 20 to 30 minutes
tests/e2e/run.sh --os ubuntu-24.04 --only docker-firewall   # one scenario (plus what it needs)
tests/e2e/preview.sh                                   # the Pages site as it will look, from your results
python3 -m http.server --bind 127.0.0.1 --directory tests/e2e/out/site 8765
```

Then open <http://localhost:8765/>: the setup console, its **Test reports** button, the list at `/e2e/` and your
run as the `main` report. `tests/e2e/build-report.sh --out DIR RESULT_DIR...` builds a single report.

- Images are cached in `~/.cache/server-prep-e2e/images` (`E2E_CACHE` changes the folder).
- Results go in `tests/e2e/out/<os>/` (ignored by git): `results.json`, one log per scenario, the server-prep
  reports, the audits and the serial console.
- `--keep` keeps the VM disk and the throwaway keys, to look around after a failure.
- Without `/dev/kvm` the VM is emulated (`E2E_ACCEL=tcg`). It works, but it is several times slower.

Run it by hand on GitHub: **Actions → e2e → Run workflow**, or `gh workflow run e2e -f os=debian-13`.

## Add a scenario

1. Add a line to `SCENARIO_TABLE` in [tests/e2e/scenarios.sh](../tests/e2e/scenarios.sh): id, group, title.
   The order of the table is the run order.
2. Write `sc_<id>()` (dashes become underscores): `begin <id>`, one `check "what must be true" $?` per
   assertion, then `finish`. Run commands in the VM with `as_root '...'` (sudo before the real run, root with the
   panel key after it) or `ssh_as USER KEY PORT '...'`. `note "text"` adds what a reader should know about a
   scenario that passes: the report shows it as the scenario's Note.
3. If it needs a prepared server, `needs()` already covers it: every scenario after `prep-run` is skipped when the
   real run did not finish.
4. Add a row to the table above.

Write assertion names as what must be true, in plain words: they are the lines of the report.
