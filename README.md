<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/logo-dark.svg">
    <img src=".github/assets/logo.svg" width="72" height="72" alt="server-prep logo">
  </picture>
</p>

<h1 align="center">server-prep</h1>

<p align="center">
  <b>Harden a fresh Debian or Ubuntu server for your PaaS panel, and prove it with an audit.</b><br>
  VPS or dedicated server · Coolify, Dokploy, Openship · plain Bash, nothing left running on the server
</p>

<p align="center">
  <a href="https://github.com/exceev-consulting/server-prep/actions/workflows/lint.yml"><img src="https://github.com/exceev-consulting/server-prep/actions/workflows/lint.yml/badge.svg" alt="lint"></a>
  <a href="https://server-prep.exceev.com/e2e/main/"><img src="https://github.com/exceev-consulting/server-prep/actions/workflows/e2e.yml/badge.svg?branch=main" alt="end-to-end tests"></a>
  <a href="https://github.com/exceev-consulting/server-prep/releases/latest"><img src="https://img.shields.io/github/v/release/exceev-consulting/server-prep" alt="latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-0B1117.svg" alt="MIT license"></a>
</p>

<p align="center">
  <a href="https://server-prep.exceev.com/"><b>Setup console</b></a> ·
  <a href="https://github.com/exceev-consulting/server-prep/wiki">Docs</a> ·
  <a href="https://github.com/exceev-consulting/server-prep/discussions">Discussions</a> ·
  <a href="https://github.com/orgs/exceev-consulting/projects/7">Roadmap</a> ·
  <a href="https://github.com/exceev-consulting/server-prep/releases/latest">Releases</a>
</p>

---

A fresh server is scanned within minutes. server-prep closes the usual ways in (password SSH on port 22,
no firewall, Docker bypassing the firewall) and prepares the server for a self-hosted deployment panel.
An audit runs before and after, so you see exactly what changed.

## Highlights

- **Locked-down SSH.** Keys only, on a new port, with a 10-minute auto-rollback until a new login works.
- **A firewall that also covers Docker.** UFW denies by default, and published container ports obey it too.
- **Intrusion blocking and updates.** fail2ban, CrowdSec and automatic security updates.
- **Ready for your panel.** Root logs in only with the panel's key, and only from its route: Tailscale, a Cloudflare Tunnel or its IP.
- **Proof, not promises.** A read-only audit with 76 checks, a score, and an exit code for CI or cron.
- **Safe to run.** A dry run, a backup of every file it changes, a rollback script and a Markdown report. Every step can run twice.

## Quick start

On the new server:

```bash
git clone https://github.com/exceev-consulting/server-prep.git && cd server-prep
sudo ./server-preconfig.sh        # first boot: SSH, hostname, network, Tailscale
sudo ./server-audit.sh            # where you stand, changes nothing
sudo ./server-prep.sh --dry-run   # preview every change
sudo ./server-prep.sh             # apply
```

Not sure what to answer? Build your setup in the **[setup console](https://server-prep.exceev.com/)**:
it shows the ports, the logins, the commands in order and a ready config file for your server and panel.
New to servers? Follow **[Start here](https://github.com/exceev-consulting/server-prep/wiki/Start-here)**.

Prefer a download? Get the scripts from the [latest release](https://github.com/exceev-consulting/server-prep/releases/latest)
and check them with `sha256sum -c SHA256SUMS`. Later, `./server-prep.sh --upgrade` brings a downloaded copy to the newest
release: it checks every file against the release's `SHA256SUMS` (a broken download, not a compromised GitHub account:
see [SECURITY.md](SECURITY.md#supported-versions)), shows what changes and asks first (in a git clone, use `git pull`). The audit tells you when a newer release fixes a security problem. To prepare many servers the same way, fill a copy of
[server-prep.conf.example](server-prep.conf.example) and run `sudo ./server-prep.sh --config web-01.conf --yes`.
`--yes` answers each question with its default, so a question whose default is no stays no: the SSH step is skipped
when the admin has no SSH key, and running containers are not restarted for Docker's log rotation (a to-do says when to).
Add `--force` to answer yes to those too; without `--yes`, `--force` does nothing. With `--yes` nobody tests a login from
a second terminal, so the SSH step checks it on the server before it closes the old port: sshd listens on the new port,
it allows the admin to log in with a key, the admin has a key, UFW (when it is on) lets the new port in and no rule of
yours refuses an SSH rule of the answers there (first, or in its place), and an SSH handshake on `127.0.0.1` works. When
`--force` went on with no key for the admin, the key check is skipped and logged (the admin can then log in only on the
console), and the others still run. If a check fails, the old port and its firewall rule stay, the 10-minute rollback
puts back the old SSH configuration, and the step fails with a to-do that names the check: finish with an interactive
run of `--only ssh,endlessh`. This check cannot see a firewall outside the server (a cloud security group) or the key on
your computer, so make the first run on a server interactive.
Check the file first, no root needed: `./server-prep.sh --config web-01.conf --validate` reads it without running it
and prints one line per problem, with its line number and what to do. It runs on Linux, or on any machine with bash 4
or later (the `/bin/bash` of macOS is too old: install a current bash first).

Every run saves its answers, without the secrets, in `/etc/server-prep/server-prep.conf`, and a re-run from them does
what the first run did: `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only <step>` asks the
questions with your answers as the defaults (add `--yes` to skip them). At a question that
shows `(- = ...)`, type `-` to empty an answer. `DISABLE_SERVICES=none` keeps every service, an empty value disables them
all. The saved answers can only be read by root: check them with `sudo`, which still changes nothing.

Run part of it only: `--only ssh,firewall` / `--skip aide,endlessh` (`--list-steps` prints the names).
An unknown step name is refused. Exit 0 means every selected step completed or was skipped. Exit 1 means
a step failed or the run stopped early (not root, unsupported OS, aborted, or invalid settings). Exit 2 is
a command-line usage error, including an unknown step name or a missing option value.
With `--validate`, exit 0 means the config has no error (warnings are allowed), 1 means it has at least one, and 2
means `--config` is missing or the file cannot be read.

## Documentation

| Guide | What it covers |
|---|---|
| [Start here](https://github.com/exceev-consulting/server-prep/wiki/Start-here) | From a rented server to "audit 0 FAIL, panel connected", step by step |
| [Concepts](https://github.com/exceev-consulting/server-prep/wiki/Concepts) | SSH keys, the firewall, Docker and UFW, Tailscale, tunnels, the audit score |
| [VPS or dedicated](https://github.com/exceev-consulting/server-prep/wiki/VPS-or-dedicated) | What changes between a cloud VPS, a dedicated server and a laptop |
| [Panels](https://github.com/exceev-consulting/server-prep/wiki/Panels) | Connect the server to Coolify, Dokploy or Openship |
| [First boot](server-preconfig.md) | `server-preconfig.sh`: SSH, hostname, a network that survives reboots, Tailscale, and `--check --json` for agents |
| [Cloudflare Tunnel](docs/cloudflare-tunnel.md) | Publish apps with no open port, from Coolify, with a Zero Trust login |
| [Monitoring](docs/monitoring.md) | Server and Docker metrics: Telegraf, InfluxDB and Grafana |
| [End-to-end tests](docs/e2e-tests.md) | How every system is tested in a VM like a real server, where the reports are, run it yourself |
| [JSON output](docs/json-output.md) | The audit's JSON report for agents and scripts: every field, the statuses, the score, every check id and the JSON Schema |
| [ANSSI BP-028](docs/anssi-bp028.md) | Each recommendation of ANSSI's Linux hardening guide: what server-prep applies, what the audit checks, and what it leaves out and why |
| [Troubleshooting](https://github.com/exceev-consulting/server-prep/wiki/Troubleshooting) | Known problems, their cause and the fix |
| [FAQ](https://github.com/exceev-consulting/server-prep/wiki/FAQ) | Lockouts, re-runs, undo, logs, ports and panels |
| [Working with AI agents](https://github.com/exceev-consulting/server-prep/wiki/Working-with-AI-agents) | Guided setups with the same skills in Claude Code and Codex, and the project rules every agent reads |

## Supported systems

Tested target: Ubuntu 22.04 / 24.04 / 26.04, Debian 12 / 13, on cloud VPS and on dedicated / on-premise servers.

Each of these systems also runs end to end on every change to the scripts, in a VM booted from its official cloud image:
[latest report](https://server-prep.exceev.com/e2e/main/) ([how it works](docs/e2e-tests.md)).

### VPS or dedicated server

Both work the same way. Only a few details change:

| | VPS | Dedicated / on-premise server |
|---|---|---|
| **Network** | keep the provider's config (netplan / cloud-init): `server-preconfig.sh` doesn't touch it, Enter = `keep` | save it so it survives reboots: `server-preconfig.sh --static-ip current`, or a DHCP reservation on the router |
| **Console if SSH breaks** | the provider's web console | IPMI / iDRAC / iLO / KVM, the host's rescue mode, or a screen and keyboard |
| **Power** | handled by the provider | BIOS *Restore on AC Power Loss* = **Power On** |
| **Reaching it** | public IP: open 80/443 (`EXPOSE_WEB=yes`) or use a tunnel | often behind NAT: Tailscale for SSH and the panel, a Cloudflare Tunnel for the apps |

## What server-prep does

<details>
<summary><b>All 20 steps</b>, in run order. Run some with <code>--only ssh,firewall</code> or skip some with <code>--skip aide,endlessh</code>.</summary>

| Step | Details |
|---|---|
| `update` | apt full-upgrade, base tools (curl, git, jq, ufw, chrony, vim...), timezone |
| `users` | admin user + your SSH key; the panel's key for root, restricted with `from="..."` to the panel's sources |
| `docker` | Docker CE from the official download.docker.com repo if missing (key fingerprint checked, pinned at 900; a Docker CE already installed from that repo gets the same check), container log rotation (10m x 3) added only for the `json-file` (default) and `local` log drivers; another driver (`journald`...) is left as it is |
| `firewall` | UFW deny-incoming; SSH only from admin IPs / tailnet / tunnel; optional 80/443; **[ufw-docker](https://github.com/chaifeng/ufw-docker) (pinned, checksum-verified) so published container ports obey UFW, over IPv4 and IPv6** (Docker networking untouched); a re-run deletes the rules server-prep added for earlier answers (comment `server-prep: ...`), never yours |
| `ssh` | port 822 (`Port` lines in other files commented out, so SSH listens only there), keys only, `PermitRootLogin no` + `Match Address <panel sources>` → root key login only from the panel, `AllowUsers`, MaxAuthTries 3, no X11/agent forwarding. Warns when a file sshd reads first (Dokploy's `00-dokploy.conf`) changes these settings. **10-minute auto-rollback** until you confirm a new login works; with `--yes`, the old port closes only after an automatic login check on the server |
| `ips` | fail2ban (sshd jail on the right port) + CrowdSec with firewall bouncer (INPUT + DOCKER-USER) from CrowdSec's official packagecloud repo (key fingerprint checked, pinned at 900, never the old distro/ESM build), panel/admin IPs whitelisted (the fail2ban whitelist is kept when a panel adds its own fail2ban file, such as Dokploy's `dokploy.local`), LAPI moved off 8080 |
| `unattended` | daily security updates (+ Docker CE, CrowdSec, cloudflared, Telegraf, Tailscale), optional auto-reboot |
| `sysctl` | ~40 kernel/network parameters, most of [ANSSI BP-028](docs/anssi-bp028.md) R9, R11, R12 and R14 (perf events, BPF JIT, source routing, redirects, ARP, FIFOs...), rare protocols blacklisted (Docker/Tailscale compatible) |
| `auth` | sudo log file (`/var/log/sudo.log`), pwquality minlen 12 + complexity, password dictionary built (`cracklib-runtime`) so `passwd` works, idle bash prompts close after `SESSION_TIMEOUT` (900 s, `TMOUT`) |
| `services` | disable the desktop services you choose (avahi, cups, bluetooth, ModemManager, apport); mask Ctrl-Alt-Del; optional headless boot |
| `laptop` | laptop used as a server: ignore lid close, mask sleep/suspend |
| `logging` | persistent journald (1 GB cap), swap file if none |
| `auditd` | audit rules: identity files, sudoers, SSH, Docker, cron, firewall, kernel module loads, admin root commands (`execve` and `execveat`, 32-bit calls too); with `PANEL=openship`, Openship's SSH key folders where they exist |
| `rkhunter` / `aide` | rootkit scan + file-integrity baseline, daily (rkhunter runs from cron, or from `server-prep-rkhunter.timer` on a server without cron, such as Debian's cloud images; its settings allow systemd's hidden files in `/etc` and match the `PermitRootLogin` line rkhunter reads in `sshd_config`; `WEB_CMD=/bin/false` stops `rkhunter --update`, which downloads as root, while CVE-2026-141142 is unfixed: leave it, and do not set `MIRRORS_MODE=0`, until a fixed package ships); with `PANEL=openship`, AIDE leaves out Openship's deploy files (`/var/lib/openship` except its SSH keys, the OpenResty configs, certbot's certificates) |
| `endlessh` | SSH tarpit on port 22 once SSH has moved |
| `telegraf` | Telegraf metrics agent from the official InfluxData repo (key fingerprint checked, pinned at 900); installed but left stopped until you configure it with `extras/telegraf/telegraf.conf.example` ([docs/monitoring.md](docs/monitoring.md)) |
| `telegram` | alert on every SSH login (except ignored users, e.g. the panel's root) + daily report at 09:00 |
| `cloudflared` | install the Cloudflare Tunnel connector from Cloudflare's official repo (key fingerprint checked, pinned at 900) with your token. With Coolify, you can run it as a service instead: [docs/cloudflare-tunnel.md](docs/cloudflare-tunnel.md) |
| `suid` | list SUID binaries outside standard paths (review only) |

Where things go (root only): the report in `/root/server-prep-reports/` as Markdown and as JSON for scripts and agents
(with a copy of both in your home), the log in
`/var/log/server-prep/`, backups and `rollback.sh` in `/var/lib/server-prep/backups/<date>/`, and your answers
(no secrets) in `/etc/server-prep/server-prep.conf`.

</details>

<details>
<summary><b>The audit</b>: what <code>server-audit.sh</code> checks and how it differs from vps-audit.</summary>

`server-audit.sh` is read-only. It writes text, Markdown, JSON and TSV, and exits with `1` when any check FAILs.

```bash
sudo ./server-audit.sh --md audit.md --json audit.json
```

The JSON format, every check id and the score formula are in [docs/json-output.md](docs/json-output.md).

It is a rework of [vps-audit](https://github.com/nuver-labs/vps-audit) v0.2.0. It reads sshd's effective config
(`sshd -T`), counts a port as exposed only when the bind address and the firewall both allow it, detects Docker
bypassing UFW, separates security updates from regular ones, and adds CrowdSec, fail2ban, sysctl, AppArmor,
auditd, rkhunter, AIDE, account and Docker checks plus a panel-readiness section.

</details>

## Safety

- Make sure you can reach a console before you start: the provider's web console, IPMI/KVM, rescue mode or a screen.
- To undo a run, run its `rollback.sh` from the console, not over SSH: `sudo bash /var/lib/server-prep/backups/<date>/rollback.sh`.
  It puts back the files the run changed and deletes the ones it created. Before SSH goes back to its old port, it allows
  that port in UFW from the run's SSH addresses; when that port is 22, it also stops Endlessh and deletes the Endlessh
  rule, which allowed port 22 from anywhere. When UFW was already on before the run, it also puts back the UFW rules
  of that time. It does not remove packages, undo service changes or turn UFW off: it prints what it leaves in place.
- Add your SSH key before the SSH step: password login is turned off.
- `--dry-run` changes nothing, and every step can be re-run safely.
- A firewall re-run makes UFW match the current answers. It deletes the rules server-prep added for earlier ones: an
  address removed from `ADMIN_IPS`, SSH from anywhere once you give sources, 80/443 after `EXPOSE_WEB=no`, a removed
  extra port. The plan lists them before you confirm, and `--dry-run` shows them. It adds the new rules first, and
  deletes nothing while a new rule is missing. A rule of yours for the same source and port with another action, for
  IPv4 or IPv6, gets a warning; when it is in the place of an SSH rule the answers ask for (or, without SSH sources, of
  the `https` or `extra` rule of an old SSH port, below), the old rules on the SSH ports (the new one, and the old one
  until SSH has moved) also stay until the answer applies, and the others go. A new rule missing for one IP version
  alone (ufw skips an IPv6 `limit` rule the kernel cannot apply) holds the deletes back only when an old rule on its
  port covers that IP version. The plan and `--dry-run` cannot tell this beforehand: they list those deletes, and say
  they may stay when UFW's files show that `limit` rule for IPv4 alone. When a rule of yours for the same source and
  port covers only one IP version (`from 0.0.0.0/0` or `from ::/0`), it adds the new rule for the other one, whatever
  your rule's action, and leaves yours as it is. ufw applies the first rule that matches and adds new rules at the end.
  So a `deny` or `reject` rule of yours that covers a new SSH source on the SSH port and comes first, such as
  `deny from 192.168.1.0/24 to any port 822` before the new rule for `192.168.1.50`, refuses that source, unless an
  `allow` or `limit` rule lets it in before; so do several such rules that cover it together. The run then keeps the old
  rules on the SSH ports too (the others go), warns, and its to-do gives the `sudo ufw insert` command that puts the SSH
  rule above yours. When UFW is off, the run leaves it off until then (do not run `sudo ufw enable` before), as it does
  for a `deny` or `reject` rule of yours with the source and port of a new SSH rule, such as `deny 822/tcp` where the
  answers ask for `limit 822/tcp`. When your rule refuses those logins on purpose (no SSH over IPv6) and an SSH rule of
  the answers on the new SSH port still lets you in for the other IP version, the to-do names that rule: once you log in
  through it, turn UFW on yourself. It also keeps an old rule of its own on the SSH port (an SSH rule, or an extra port
  or range that holds it) that comes before such a rule of yours and lets in a source the new answers let in, such as
  `allow from 192.168.1.50` before your `deny from 192.168.1.0/24` once SSH is open to everyone: deleting it would
  refuse that source, so the old rules on the SSH ports stay (the others go), and the to-do says how to keep it in or
  refuse it. An old tailnet SSH rule counts as the tailnet's addresses there: when the run deletes it while such a rule
  of yours for another network comes after it, it warns once that devices that come in on tailscale0 with those
  addresses (behind a subnet router that keeps their own addresses) are refused from now on, and its to-do gives the
  `sudo ufw insert` command that keeps them in. It never moves or changes your rules. It deletes only its own rules: the
  ones with a comment that starts with `server-prep: ` (`sudo ufw status`), or from an older version, with one of its
  old comments on the exact rule it added. A rule you added yourself stays, unless you gave it such a comment. The
  temporary rules of the old SSH port stay until the SSH step finishes moving SSH to its new port, also when the login
  check of `--yes` failed. Without SSH sources, when that old port is 443 (`EXPOSE_WEB=yes`) or one of `EXTRA_PORTS`,
  the `https` or `extra` rule takes the place of its temporary rule, and a rule of yours there counts as for an SSH rule
  until then.
- Found a security problem? Report it privately: see [SECURITY.md](SECURITY.md).

## Community

- **Questions:** [Q&A](https://github.com/exceev-consulting/server-prep/discussions/categories/q-a). **Ideas:** [Ideas](https://github.com/exceev-consulting/server-prep/discussions/categories/ideas). **Your setup:** [Show and tell](https://github.com/exceev-consulting/server-prep/discussions/categories/show-and-tell).
- **A compatibility report:** the [compatibility form](https://github.com/exceev-consulting/server-prep/issues/new?template=compatibility_report.yml). **Another panel:** the [panel request form](https://github.com/exceev-consulting/server-prep/issues/new?template=panel_request.yml).
- **Bugs:** [Issues](https://github.com/exceev-consulting/server-prep/issues). **What is next:** the [roadmap board](https://github.com/orgs/exceev-consulting/projects/7).
- Everyone follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## Contributing

Contributions are welcome: tests on other providers and hardware, fixes, more panels and clearer docs.
Read [CONTRIBUTING.md](CONTRIBUTING.md), then pick an item from the board. The *Agent-ready* view lists tasks
that Claude Code or Codex can take on. Changes are listed in [CHANGELOG.md](CHANGELOG.md).
Need help? See [SUPPORT.md](SUPPORT.md). How decisions are made and who maintains the project: [GOVERNANCE.md](GOVERNANCE.md).
The phases and milestones: [ROADMAP.md](ROADMAP.md).

## Credits

`server-audit.sh` is derived from [vps-audit](https://github.com/nuver-labs/vps-audit) (MIT). The UFW/Docker fix
uses [ufw-docker](https://github.com/chaifeng/ufw-docker) (GPL-3.0), downloaded at runtime and not bundled.
Some ideas come from [vps-secure](https://github.com/rockballslab/vps-secure). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

[MIT](LICENSE) © 2026 [Exceev Consulting](https://exceev.com). Built and maintained by Exceev Consulting, who use it
to set up their clients' servers. Need help with yours? [Get in touch](https://exceev.com/contact).
