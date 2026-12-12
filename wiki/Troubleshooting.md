Known problems with server-prep, grouped by area: what you see, why it happens, and the command that fixes it.

## Before you start

- Most fixes re-run one step from your saved answers. That file has no secrets:
  ```bash
  sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only <step> --yes
  ```
  `--list-steps` prints the step names. Every step is safe to run again: it only changes what is missing.
- Run the `ssh` step without `--yes` and answer the questions. With `--yes`, nobody tests a login from a second terminal: the step only checks the login on the server itself before it closes the old port ([#65](https://github.com/exceev-consulting/server-prep/issues/65)), and that check cannot see a firewall outside the server (a cloud security group) or the key on your computer.
- `--yes` answers each question with its default, so a question whose default is no stays no (the SSH step when the admin has no key, restarting running containers). `--force`, with `--yes`, answers yes to them: use it only when you mean it. With no SSH key for the admin, the SSH login check then skips its key check, and the admin can log in only on the console.
- Keep a console open the first time: your provider's web console on a VPS, or IPMI / KVM / a screen on a dedicated server.
- After a fix, run the audit again. It changes nothing:
  ```bash
  sudo ./server-audit.sh
  ```
  A prepared server shows about 43 PASS and 0 FAIL.

## Read the log and the report

Each run writes a log and a report. Both are readable by root only.

| What | Where |
|---|---|
| Log of every command | `/var/log/server-prep/run-<date>.log` |
| Report (Markdown) | `/root/server-prep-reports/server-prep-report-<host>-<date>.md`, plus a copy in your home |
| Report (JSON) | the same path ending in `.json`, plus a copy in your home |
| Backups and `rollback.sh` | `/var/lib/server-prep/backups/<date>/` |
| Saved answers | `/etc/server-prep/server-prep.conf` |

List the logs, newest first:

```bash
sudo ls -t /var/log/server-prep/
```

Show only the errors and warnings of the last run:

```bash
sudo sh -c 'grep -n -i -E "error|fail|warn" "$(ls -t /var/log/server-prep/run-*.log | head -1)"'
```

The report has a **Still to do by hand** section. Read it first: it lists what server-prep could not do for you.

> [!WARNING]
> Logs written by version 1.1.1 and older can contain the Cloudflare tunnel token ([#64](https://github.com/exceev-consulting/server-prep/issues/64)). Never paste the whole log in an issue or a discussion. Copy only the lines you need, and check them for tokens, keys, IPs and host names.

## Roll back

**SSH changes undo themselves.** When the `ssh` step changes the config, it starts a 10-minute timer. If you don't confirm that a new login works, the timer restores the old SSH config. You can check the timer while it runs:

```bash
systemctl list-timers 'server-prep-ssh-rollback-*'
```

You see one line while the timer is waiting, and none once you confirmed or it ran.

With `--yes`, the automatic login check confirms instead of you. When it fails, the `ssh` step fails with a to-do that names the check (SSH not on the new port, the admin refused by `sshd -T` or without a key, a UFW rule of yours that refuses the new SSH rule, no SSH handshake). The key check reads only the `AuthorizedKeysFile` files: keys that an `AuthorizedKeysCommand` gives are not seen, so such a server fails it. `sshd -T` also applies a file that sshd reads before `00-server-prep.conf`, such as Dokploy's `00-dokploy.conf` (see [Panels](Panels#dokploys-server-security-dialog)): the step names that file in another to-do, and the failed check's to-do points to it. The old port and its temporary UFW rule stay (a firewall re-run keeps them too, until the SSH step finishes the move), and the timer still puts back the old SSH config after 10 minutes. Fix the cause, then run the step interactively and test a login from a second terminal when it asks:

```bash
sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ssh,endlessh --dry-run
sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only ssh,endlessh
```

To restore only the SSH config by hand, from the console:

```bash
sudo bash /var/lib/server-prep/backups/<date>/rollback-ssh.sh
```

**Full rollback.** Each run writes `rollback.sh` next to its backups. It copies back every file the run changed and deletes the files it created. When SSH goes back to its old port, it first allows that port in UFW from the same addresses as the run's SSH rule; when that port is 22, it also stops Endlessh and deletes the Endlessh rule (`endlessh tarpit`), which allowed port 22 from anywhere. When the run's only SSH source was the Cloudflare Tunnel, UFW gets no rule and the Endlessh rule stays: the script says so. It restarts SSH only when `sshd -t` accepts the restored files; otherwise it stops there and SSH keeps running as it is. When UFW was already on before the run, it also puts back the UFW rules and default policies of that time, including the rules the firewall step deleted for earlier answers. It does **not** remove packages, undo service changes or turn UFW off: when it starts, it prints what it leaves in place (the timezone, the swap file, the boot target, the AIDE and rkhunter baselines...). Read it before you run it:

```bash
sudo less /var/lib/server-prep/backups/<date>/rollback.sh
```

> [!CAUTION]
> Run `rollback.sh` **from the console only**, never over SSH: SSH restarts with its old port and settings, and your panel loses its SSH access. A `rollback.sh` written by v1.1.1 or older does not stop Endlessh or open the old port in UFW ([#71](https://github.com/exceev-consulting/server-prep/issues/71)), so with SSH going back to 22, run `sudo systemctl disable --now endlessh` first, then allow the port, for example `sudo ufw allow from 192.168.1.50 to any port 22 proto tcp`. After the rollback, delete the Endlessh rule, which leaves port 22 open to everyone: `sudo ufw status numbered`, then `sudo ufw delete <number>` for each `endlessh tarpit` line, highest number first.

## Reaching a new server

From the first setup with `server-preconfig.sh` (see [server-preconfig.md](https://github.com/exceev-consulting/server-prep/blob/main/server-preconfig.md)):

| Symptom | Cause | Fix |
|---|---|---|
| `Connection refused` on SSH | `openssh-server` is not installed | at the console: `apt install -y openssh-server` |
| `Permission denied` as root | Debian refuses root password login over SSH | log in with your own user |
| `Could not open lock file … are you root?` | in `sudo a && b`, only `a` runs as root | `sudo a && sudo b` |
| `Authentication failed` at `[sudo: authenticate]` | a token or the next command was pasted at sudo's password prompt | type the server password, and run commands one at a time |
| `sudo: unable to resolve host <name>` | the hostname changed before `/etc/hosts` | harmless: the script updates `/etc/hosts` first |
| The hostname or `/etc/hosts` is back to the provider's name after a reboot | cloud-init puts it back (`preserve_hostname: false` or `manage_etc_hosts: true`) | run `sudo ./server-preconfig.sh --hostname web-01` again: it writes a cloud-init drop-in that keeps them. If `--check` still warns, the file it names, or the provider's user-data, sets them again |
| No internet or SSH after a power cut | the IP was set by hand and never saved | `sudo ./server-preconfig.sh --static-ip current` |
| `Some peers are advertising routes but --accept-routes is false` | another device shares a subnet | ignore it; don't turn on `--accept-routes` on a LAN server |
| Server not visible in Tailscale | logged in with another account, or waiting for approval | `tailscale switch --list`, or approve it in the admin console under Machines |
| `/etc/resolv.conf` says "generated by tailscale" | MagicDNS (Tailscale's DNS) is on | normal; the old DNS is in `/etc/resolv.pre-tailscale-backup.conf` |
| `WARN Tailscale key expires <date>` | Tailscale keys expire by default | Tailscale admin console → Machines → the server → `…` → **Disable key expiry** |

To check that the server will come back after a reboot, without changing anything:

```bash
sudo ./server-preconfig.sh --check
```

Each line starts with `OK`, `WARN` or `FAIL`. Fix every `FAIL` before you reboot.

## Packages and apt

| Symptom | Cause | Fix |
|---|---|---|
| Install fails with "dpkg lock held" | a fresh server runs apt updates in the background at boot | server-prep waits up to 10 minutes. If it still fails, wait for the boot updates to end, then re-run the step |
| CrowdSec 1.4.x installed (an old version) | Ubuntu Pro ESM offers an old `crowdsec` package | server-prep pins CrowdSec to its official repo at priority 900 and upgrades it. Re-run `--only ips` |

To see what is still running apt:

```bash
pgrep -a -f 'apt|dpkg'
```

No output means apt is free. To see where CrowdSec comes from:

```bash
apt-cache policy crowdsec
```

The installed version should come from `packagecloud.io`, not from `esm`.

## Firewall and Docker

| Symptom | Cause | Fix |
|---|---|---|
| Audit FAIL "Firewall (UFW)": "UFW is installed but inactive" | UFW was never turned on (Debian installs it off), you turned it off, or the firewall step left it off on purpose ("UFW stays off", rows below): a `deny` or `reject` rule of yours would then refuse new SSH logins the answers let in | not a bare `sudo ufw enable`, which would apply such a rule at once: run `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only firewall --dry-run`, then without `--dry-run`. It turns UFW on, or names the rule that would refuse SSH and leaves UFW off: run the commands of its to-do first, then re-run it. When that rule refuses those logins on purpose (`deny from ::/0 to any port 822`: no SSH over IPv6), the to-do also names the SSH rule that still lets you in (`limit 822/tcp (IPv4)`): once you log in through it, run `sudo ufw enable` yourself |
| Audit FAIL "Docker vs firewall" right after a full run (80/443 reachable even though UFW blocks them) | before v1.1.1, the ufw-docker rules were skipped when Docker was already running | update server-prep, then re-run `--only firewall` |
| Firewall step FAILED: "ufw-docker rules not loaded: Docker ports still bypass UFW" | ufw-docker could not be downloaded from raw.githubusercontent.com, its checksum did not match, or its rules did not load | read the log named in the report, fix the cause, then re-run `--only firewall` |
| `docker ps` can't reach `~/.docker/desktop/docker.sock` | a Docker Desktop context is active | `docker context use default`, or remove Docker Desktop |
| Firewall step FAILED: "UFW rules of earlier answers kept" | an `ADMIN_IPS` or `PANEL_IP` entry is not an IP address or network, or is every address (`0.0.0.0/0`), or a new rule could not be added (for example a bad `EXTRA_PORTS` entry, or "no new rule for 822/tcp (IPv6)": a `limit` rule on a kernel that cannot rate-limit IPv6, while an old rule on port 822 covers IPv6), so server-prep cannot tell which old rules to delete. Or a rule you added is in the place of a new SSH rule with another action (or, without SSH sources, of the `https` or `extra` rule that takes the place of the temporary rule of an old SSH port 443 or `EXTRA_PORTS` entry), or UFW's rule files do not show it (next row), or a `deny` or `reject` rule of yours comes before a new SSH rule and refuses it (see "comes first" below), or comes after an old SSH rule that lets in addresses the answers let in (see "lets ... in" below): the message names it, and the old rules on the SSH ports stay so SSH keeps an opening (the others are deleted) | fix the entry in `/etc/server-prep/server-prep.conf` (the message names it; leave `ADMIN_IPS` empty to open SSH to everyone), then re-run `--only firewall`, with `--dry-run` first. For "no new rule for 822/tcp (IPv6)" after ufw printed "Skipping unsupported IPv6 'limit' rule" in the log, a re-run skips it again (its `--dry-run` cannot tell: it lists the old rules to delete and warns that the run keeps them if ufw skips the rule): give SSH sources in `ADMIN_IPS` (or `PANEL_ACCESS=tailscale`), which get `allow` rules, or, only on a server that does not use IPv6, set `IPV6=no` in `/etc/default/ufw` and run `sudo ufw reload`, which applies it (UFW then drops all IPv6 traffic but loopback; until the reload, the IPv6 rules already loaded stay), then re-run `--only firewall`. For a rule of yours, see the next row |
| Firewall warning: "the answers ask for 'allow 80/tcp', but a UFW rule without the server-prep tag is in its place and stays" | a rule you (or a panel) added has the same port and source but another action, here `deny 80/tcp`. Or, when the warning says your rule is "not in /etc/ufw/user.rules or user6.rules (its IP versions are unknown)", UFW's rule files changed while the step read them, or server-prep could not read that rule's line in them, so it cannot tell whether your rule covers IPv4 and IPv6. When your rule is a `deny` or `reject` in the place of an SSH rule (`deny 822/tcp` where the answers ask for `limit 822/tcp`, for IPv4 or IPv6) and UFW is off, the step also leaves UFW off and fails ("UFW stays off"): your rule refuses no one yet, and turning UFW on would refuse those new SSH logins. server-prep never changes your rules | run the command of the to-do, which replaces your rule: `sudo ufw allow 80/tcp comment 'server-prep: http'`. Or keep your rule and change the answer. For "not in /etc/ufw/user.rules or user6.rules", re-run `--only firewall` first; if it says so again, run the to-do's command. While your rule is in the place of a new SSH rule (or, without SSH sources, of the `https` or `extra` rule of an old SSH port 443 or `EXTRA_PORTS` entry, until SSH has moved), a run that finds rules of earlier answers on the SSH ports keeps them and fails (row above), also for an `allow` where the answers ask for `limit`, and for a rule of yours with another action for IPv4 or IPv6 alone. For a rule of yours for IPv4 or IPv6 alone, the warning names it in the words that add it (`deny from ::/0 to any port 822 proto tcp`), the step adds the new rule for the other IP version, and the to-do's command replaces your rule for its IP version alone: `sudo ufw limit from ::/0 to any port 822 proto tcp comment 'server-prep: ssh'`. On another port, such as 80, or on an `EXTRA_PORTS` entry or range beside SSH rules with sources, the run only warns and still deletes the rules of earlier answers, unless your rule also comes before a new SSH rule and refuses it (see "comes first" below). When the step left UFW off, run the to-do's command, then re-run `--only firewall`: it turns UFW on. When your rule covers one IP version on purpose (no SSH over IPv6), the to-do of "UFW stays off" names the SSH rule that still lets you in for the other one: once you log in through it, run `sudo ufw enable` yourself; the next runs leave UFW on and warn |
| Firewall note: "a UFW rule without the server-prep tag left as it is, but it covers IPv6 only" | a rule you added has the port and action the answers ask for, but for one IP version: `sudo ufw limit from ::/0 to any port 822 proto tcp` (IPv6 only) or `from 0.0.0.0/0` (IPv4 only). `ufw show added` prints it like a rule for both, so the firewall step reads `/etc/ufw/user.rules` (IPv4) and `user6.rules` (IPv6) | nothing to do: the step added the rule the answers ask for, for the other IP version (`limit from 0.0.0.0/0 to any port 822 proto tcp comment 'server-prep: ssh'`), and left yours as it is. The next runs note "left as it is, for IPv6 only". A later run with other answers deletes its rule, never yours |
| Firewall warning: "the answers ask for 'allow from 192.168.1.50 to any port 822 proto tcp', but a UFW rule without the server-prep tag comes first for IPv4 and refuses it", or new SSH logins from an admin address are refused | a `deny` or `reject` rule of yours covers that address on the SSH port (to any address or to one of the server's, on any interface but loopback and Docker's bridges) and comes before server-prep's SSH rule for it, such as `deny from 192.168.1.0/24 to any port 822`, with no `allow` rule of yours that lets the address in before it: ufw applies the first rule that matches and adds new rules at the end. Several rules of yours that cover it together count too (`deny from 192.168.1.0/25` and `deny from 192.168.1.128/25` where `ADMIN_IPS=192.168.1.0/24`: the warning names the first), and so does such a rule before a rule of yours with the address and port of the SSH rule and another action that lets SSH in (a `limit` where the answers ask for `allow`). The firewall step warns, names your rule (a rule for one IP version in the words that add it: `deny from ::/0 to any port 822`) and its number, and while there are rules of earlier answers on the SSH ports, keeps them and fails, so an old SSH rule that comes first stays (the others are deleted, and the number is the one after those deletes). When UFW is off, it leaves UFW off and fails ("UFW stays off"): your rule refuses no one yet, and turning UFW on would refuse that address, so do not run `sudo ufw enable` before the to-do's commands. A rule you add after the run, or a re-run by an older server-prep, can still leave the address refused | from the console or a session still open, run the commands of the to-do (one per rule of yours): `sudo ufw status numbered`, then delete or change your rule (`sudo ufw delete <number>`), or move the SSH rule above it: `sudo ufw delete allow from 192.168.1.50 to any port 822 proto tcp`, then `sudo ufw insert <number of your rule> allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'` (for a rule of your own with that address and port, the to-do moves it without server-prep's comment). When the to-dos give several inserts (two rules of yours that each refuse an SSH rule, or one with the to-do of the row below), run them in the order given: they go from the highest number down together, and each number is the one you see once the inserts before it have run (each insert moves the rules after it down by one). While UFW is off, `sudo ufw status numbered` lists no rule (it prints `Status: inactive`): the number counts the rules of `/etc/ufw/user.rules`, then of `/etc/ufw/user6.rules`, in file order, as the to-do says (`sudo grep -h '^### tuple ###' /etc/ufw/user.rules /etc/ufw/user6.rules | cat -n` numbers them; the lines of one app rule count as one), and the `ufw delete` and `ufw insert` commands work with UFW off. Then re-run `--only firewall`: it deletes the rules of earlier answers, and turns UFW on when it was off. When your rule refuses those logins on purpose (`deny from ::/0 to any port 822`: no SSH over IPv6), no answer says so: the to-do of the kept rules of earlier answers gives the `sudo ufw delete` commands that delete them yourself, once you know the SSH rules that stay let you in, and when UFW is off, the to-do of "UFW stays off" names the SSH rule that still lets you in (`limit 822/tcp (IPv4)`): once you log in through it, run `sudo ufw enable` yourself; the next runs leave UFW on and warn of your rule |
| Firewall warning: "the UFW rule server-prep added for earlier answers 'allow from 192.168.1.50 to any port 822 proto tcp' lets 192.168.1.50 in on port 822 before a UFW rule without the server-prep tag, which refuses them" | a `deny` or `reject` rule of yours refuses a part of what the new SSH rule lets in, such as `deny from 192.168.1.0/24 to any port 822` once SSH is open to everyone, and comes after an old rule of server-prep's on the SSH port that let some of those addresses in: an SSH rule, or an old `EXTRA_PORTS` entry or range that holds the SSH port (`allow 822/tcp`, comment `server-prep: extra`). Deleting the old rule would refuse their new SSH logins. The firewall step keeps the rules of earlier answers on the SSH ports, deletes the others and fails | run one of the to-do's commands, then re-run `--only firewall`: keep the addresses in with a rule of your own above yours (`sudo ufw allow from 192.168.1.50 to any port 822 proto tcp comment 'kept: ssh admin'` makes the old rule yours, in its place; for a network or an old extra port, `sudo ufw insert <number of the old rule> allow from <network> to any port 822 proto tcp`; each insert moves the rules after it down by one, so run the inserts in the order the to-dos give, from the highest number down; when your rule has that network, port and protocol, `deny from 192.168.1.128/25 to any port 822 proto tcp`, ufw would skip the insert, so the to-do gives `sudo ufw allow from 192.168.1.128/25 to any port 822 proto tcp`, which ufw puts in your rule's place; when another rule has that network, port and protocol, the to-do first deletes it, a rule of server-prep's, or moves it above yours as it is, a rule of yours that lets them in), refuse them by deleting the old rule (`sudo ufw delete allow from 192.168.1.50 to any port 822 proto tcp comment 'server-prep: ssh admin'`), or delete or change your rule. With many such rules of yours (a block list after the old rule), the warnings and to-dos name the first five and count the rest, each one in the run's log: a re-run names the next ones, and deleting the old rule refuses them all |
| Firewall warning: "deleted the UFW rule server-prep added for earlier answers 'allow in on tailscale0 to any port 822 proto tcp': it let in new SSH logins that come in on tailscale0 from any address, and a UFW rule without the server-prep tag now refuses those from 192.168.1.0/24 (IPv4) first" | the answers no longer ask for the tailnet SSH rule, and a `deny` or `reject` rule of yours for another network (`deny from 192.168.1.0/24 to any port 822`) comes after it, before the SSH rule the answers ask for. The tailnet rule let in whatever came in on tailscale0: devices behind a Tailscale subnet router that keeps their own addresses (no SNAT), or a site-to-site link, came in through it with those addresses. server-prep does not keep the old rule for them: it waits only for the tailnet's own addresses (100.64.0.0/10, fd7a:115c:a1e0::/48), so a deny of another network never makes every re-run fail. It warns once, at the delete (the plan and `--dry-run` name it too): for the first five such rules of yours, the rest counted and named in the run's log. A `deny` of one address is a ban of that device: no warning | nothing to do when no device reaches the server on tailscale0 with such an address, the usual case. Otherwise run the to-do's command, which keeps them in above your rule: `sudo ufw insert <number of your rule> allow in on tailscale0 from 192.168.1.0/24 to any port 822 proto tcp` (for a rule of yours with that interface, network, port and protocol, the same rule without `insert <number>`, which ufw puts in its place), or delete or change your rule |
| A UFW rule you added is not deleted, although the answers no longer ask for its port | only rules with a comment that starts with `server-prep: ` (or an older server-prep rule with its exact comment and shape) are server-prep's | delete it yourself: `sudo ufw status numbered`, then `sudo ufw delete <number>` |

After the firewall step, check that Docker's ports go through UFW:

```bash
sudo iptables -S DOCKER-USER | head -3
sudo ip6tables -S DOCKER-USER | head -3
```

The first output must show `-j ufw-user-forward`, and the second `-j ufw6-user-forward` (the IPv6 rules). If the second
command says the chain does not exist, Docker forwards no port over IPv6 and there is nothing to check. If it shows the
chain without that line, check that `/etc/default/ufw` has `IPV6=yes`. After changing it, run
`sudo ufw disable && sudo ufw --force enable`, then the firewall step again (`--only firewall`): the disable also removes
the CrowdSec bouncer's rule from `DOCKER-USER`, and the step puts it back.

## Kernel settings and services

| Symptom | Cause | Fix |
|---|---|---|
| `log_martians` back to 0 after a reboot | `/etc/ufw/sysctl.conf` overrides it at boot | the `sysctl` step rewrites that file: re-run `--only sysctl` |
| `fs.suid_dumpable=2` after a reboot | apport (Ubuntu's crash reporter) forces it | `apport` is in `DISABLE_SERVICES`: re-run `--only services` |
| A re-run with `--config` didn't disable a newly added service | saved configs keep their old `DISABLE_SERVICES` list | edit `DISABLE_SERVICES` in `/etc/server-prep/server-prep.conf`, or disable it by hand: `sudo systemctl disable --now <service>` |
| A `--yes` re-run disabled services you had kept | answers saved by v1.1.1 or older hold an empty `DISABLE_SERVICES` when you kept every service, and with `--yes` an empty value means all of them: the plan, the to-do and `--validate` warn about it | set `DISABLE_SERVICES=none` in `/etc/server-prep/server-prep.conf` (or list only the services to disable), then turn each one back on: `sudo systemctl enable --now <service>` |
| A port or SSH source you removed from the answers is still open | the firewall step was not part of the run: the run's to-do names what the answers no longer give. Or the rule is not server-prep's (see the firewall rows above) | re-run `--only firewall`, with `--dry-run` first: the plan lists the rules server-prep added for earlier answers, and the run deletes them. Delete a rule of your own yourself: `sudo ufw status numbered`, then `sudo ufw delete <number>` |

Check the two values after a reboot:

```bash
sysctl net.ipv4.conf.all.log_martians fs.suid_dumpable
```

Expect `log_martians = 1` and `suid_dumpable = 0`.

## Passwords and sudo

| Symptom | Cause | Fix |
|---|---|---|
| `passwd`: "BAD PASSWORD: ... error loading dictionary" | `cracklib-runtime` was skipped, so the password dictionary is missing | re-run `--only auth`. Last resort: `sudo apt install --reinstall cracklib-runtime` then `sudo update-cracklib` |
| No `/var/log/sudo.log` on Ubuntu 26.04 | Ubuntu 26.04 uses **sudo-rs**, which has no log file option | nothing to fix: it logs to the journal and the audit counts it as PASS |

To read sudo-rs logs:

```bash
journalctl _COMM=sudo
```

## CrowdSec

| Symptom | Cause | Fix |
|---|---|---|
| Port 8080 conflict with the panel's Traefik dashboard (Coolify, Dokploy) | CrowdSec's local API uses 8080 by default | keep `CROWDSEC_LAPI_PORT=8091` |
| `cscli console enroll` returns 401 while the connection is fine | a problem on CrowdSec's side | retry later, or enroll from the CrowdSec web console |

To check CrowdSec's connection to its central service:

```bash
sudo cscli capi status
```

## Panels

| Symptom | Cause | Fix |
|---|---|---|
| Coolify loses the server right after you set up cloudflared | the server-level **Cloudflare Tunnel** option moved Coolify's SSH to the tunnel | turn it off, set the server's IP back to its Tailscale IP, and run cloudflared as a Coolify **Service** for apps |

More on this in [Panels](Panels) and [docs/cloudflare-tunnel.md](https://github.com/exceev-consulting/server-prep/blob/main/docs/cloudflare-tunnel.md).

## Monitoring

From [docs/monitoring.md](https://github.com/exceev-consulting/server-prep/blob/main/docs/monitoring.md):

| Symptom | Cause | Fix |
|---|---|---|
| Telegraf `--test` shows "permission denied" on disk mounts | some mounts (Docker, gvfs, netns) can't be read | harmless; you can extend `ignore_fs` in `[[inputs.disk]]` |
| Telegraf logs "Wrote batch" but the bucket stays empty | Cloudflare Access refused the service token and sent Telegraf to its login page, which answers OK | pass the `/ping` test with the token first (expect `204`), then check the bucket in Data Explorer |
| Telegraf doesn't start at all | `[[inputs.docker]]` can't reach `docker.sock` | `sudo usermod -aG docker telegraf && sudo systemctl restart telegraf`, or delete that block on a server without Docker |
| Coolify's InfluxDB starts empty with a public Get Started page | its template uses `INFLUXDB_INIT_*`, which the image ignores | rename them to `DOCKER_INFLUXDB_INIT_*` (with ORG and BUCKET set) before the first deploy |

## Laptops and desktops used as servers

| Symptom | Cause | Fix |
|---|---|---|
| Self-hosted GitHub runners use all the memory and the machine freezes | nothing limits the runners' memory | `sudo ./extras/github-runners/limit-runners-memory.sh` caps them at 40% of RAM |
| Audit WARN: many running services | normal on a desktop with GNOME | nothing to fix, or boot without the GUI with `HEADLESS=yes` |

## Audit noise

Some WARNs are normal on a prepared server: pending regular (non-security) updates, and "reboot pending" right after an upgrade. The SUID scan skips `/var/lib/docker` and `/var/lib/containerd`, so container files don't flood it.

## Still stuck

Ask in [Discussions](https://github.com/exceev-consulting/server-prep/discussions) with your OS, your server-prep version (first line of `./server-prep.sh --help`) and the audit summary (see [Providers and hardware](Providers-and-hardware) for a command that leaves out your host name and IP). Report bugs in [Issues](https://github.com/exceev-consulting/server-prep/issues). Report security problems privately, as [SECURITY.md](https://github.com/exceev-consulting/server-prep/blob/main/SECURITY.md) explains.
