# ANSSI BP-028

ANSSI, the French national cybersecurity agency, publishes a Linux hardening guide:
[Configuration recommendations of a GNU/Linux system](https://messervices.cyber.gouv.fr/guides/en-configuration-recommendations-gnulinux-system)
(BP-028, version 2.0). It has 80 recommendations, R1 to R80. Each one has a level:

- **M** (minimal): every system.
- **I** (intermediate): most systems.
- **E** (enhanced): systems that hold sensitive data.
- **H** (high): systems that need expert work and hardware support.

This page says, for each recommendation, what server-prep does on a Debian or Ubuntu server that runs a
Docker panel (Coolify, Dokploy, Openship...): what a step applies, what the audit checks, and what it leaves out and
why.

## Check a server

The audit checks what server-prep applies, and the ANSSI points it cannot change for you (sensitive files, files
without an owner, password hashes...). Run it with sudo: some of these checks need root.

```bash
sudo ./server-audit.sh --json audit.json --quiet --no-txt
jq -r '.checks[] | select(.id | test("^(acc|kern)\\.")) | "\(.status)\t\(.id)\t\(.message)"' audit.json
```

Expected on a prepared server: every line is PASS or INFO. A WARN or FAIL line ends with the command to run in its
`fix` field (`jq '.checks[] | select(.status == "WARN" or .status == "FAIL")' audit.json`).
The ids are listed in [JSON output](json-output.md#check-ids).

## How to read the tables

| Status | Meaning |
|---|---|
| **Applied** | a step of `server-prep.sh` sets it, and the audit checks it |
| **Checked** | server-prep does not change it, the audit checks it and gives the fix |
| **Partly** | part of the recommendation is applied or checked, the rest is said in the row |
| **Not applied** | left out on purpose, for the reason given |
| **Practice** | a habit for the admin, not a setting |
| **Out of scope** | hardware, firmware or the kernel build, or a feature Debian and Ubuntu do not use |

## Hardware and boot (R1 to R8)

| Rec. | Level | Topic | Status | What server-prep does |
|---|---|---|---|---|
| R1 | E | Hardware | Out of scope | The provider, or whoever buys the server, picks the hardware |
| R2 | I | BIOS/UEFI settings | Out of scope | A VPS has none to set. On a dedicated server, see [VPS or dedicated](https://github.com/exceev-consulting/server-prep/wiki/VPS-or-dedicated) |
| R3 | I | UEFI Secure Boot | Out of scope | server-prep does not change the boot chain. Debian and Ubuntu kernels are signed, so Secure Boot works when the firmware has it on: `mokutil --sb-state` |
| R4 | H | Own Secure Boot keys | Out of scope | |
| R5 | I | Bootloader password | Not applied | The provider's console and rescue mode give the same access as the GRUB menu, and a GRUB password set without `--unrestricted` stops unattended reboots |
| R6 | H | Signed kernel command line and initramfs | Out of scope | |
| R7 | E | IOMMU | Not applied | A boot parameter (`iommu=force`), see R8 |
| R8 | I | Memory boot parameters | Not applied | They need a GRUB change and a reboot, and some cost a lot: `mds=full,nosmt` turns off half the CPU threads, `slub_debug` and `page_poison` slow every memory allocation. Recent kernels turn on the CPU mitigations by default: `grep . /sys/devices/system/cpu/vulnerabilities/*` |

## Kernel settings (R9 to R27)

The `sysctl` step writes `/etc/sysctl.d/99-server-prep.conf`. The audit checks its values with `kern.sysctl` and
`kern.sysctl_anssi`.

| Rec. | Level | Topic | Status | What server-prep does |
|---|---|---|---|---|
| R9 | I | Kernel options | Applied | `kernel.dmesg_restrict=1`, `kptr_restrict=2`, `randomize_va_space=2`, `unprivileged_bpf_disabled=1`, `perf_cpu_time_max_percent=1`, `perf_event_max_sample_rate=1`, `sysrq=0`, and `perf_event_paranoid=3`, a Debian and Ubuntu value stricter than the guide's 2. Left out: `pid_max=65536` and `panic_on_oops=1` (see [Left out on purpose](#left-out-on-purpose)) |
| R10 | E | No more module loading | Partly | `kernel.modules_disabled=1` is not set. The rare protocols dccp, sctp, rds and tipc cannot be loaded (`/etc/modprobe.d/server-prep-blacklist.conf`), and auditd logs every module load (key `modules`) |
| R11 | I | Yama ptrace | Applied | `kernel.yama.ptrace_scope` = `PTRACE_SCOPE`, 2 by default (3 is stricter and cannot be lowered until a reboot) |
| R12 | I | IPv4 options | Applied | SYN cookies, RFC 1337, no redirects (sent or accepted), no source routing, `accept_local=0`, `shared_media=0`, `route_localnet=0`, `arp_filter=1` without Docker or Tailscale, martians logged, bogus ICMP errors ignored, ephemeral ports 32768 to 65535 (the default stops at 60999, see [Troubleshooting](#troubleshooting)), `bpf_jit_harden=2`. Left out: `ip_forward=0`, `rp_filter=1` and `arp_filter=1` with Docker or Tailscale (2 and 0 there), `arp_ignore=2` and `drop_gratuitous_arp=1` |
| R13 | I | Turn off IPv6 | Partly | IPv6 stays on: Docker networks (Coolify 4.7.7 and later), Tailscale and many providers use it. So it is secured, as the guide asks then: no redirects, no source routing, UFW filters IPv6, and ufw-docker covers the container ports over IPv6 (`fw.docker_bypass`) |
| R14 | I | File system options | Applied | `fs.suid_dumpable=0`, `protected_hardlinks=1`, `protected_symlinks=1`, `protected_fifos=2`, `protected_regular=2` |
| R15 to R27 | H | Kernel build options | Out of scope | server-prep keeps the distribution's kernel, which gets security updates (`unattended` step) |

## Disks, accounts and access (R28 to R57)

| Rec. | Level | Topic | Status | What server-prep does |
|---|---|---|---|---|
| R28 | I | Partitions and mount options | Not applied | Cloud images come as one partition, and splitting the disk of a running server is not safe to automate. `noexec` on `/tmp` breaks installers that run a script from there, `/var` holds Docker's data, and `hidepid` on `/proc` also hides processes from Telegraf and other agents that do not run as root |
| R29 | E | `/boot` closed to users | Not applied | `/boot` is rarely its own partition on cloud images, and unmounting it would stop kernel updates |
| R30 | M | Remove unused accounts | Checked | server-prep removes no account. `acc.uid0`, `acc.empty_passwords` and `acc.service_accounts` show the accounts that matter. Remove the others yourself: `sudo deluser <user>` |
| R31 | M | Password strength | Applied | `auth` step: `pam_pwquality` with 12 characters at least, one digit, upper case, lower case and other character, and the cracklib dictionary. SSH takes keys only (`ssh` step). Audit: `acc.password_policy`, `acc.password_dict`, `ssh.password_auth` |
| R32 | I | Close idle sessions | Applied | `auth` step: an idle bash prompt, on the console or over SSH, closes after `SESSION_TIMEOUT` seconds (900 by default, 0 = off), through `TMOUT` in `/etc/profile.d/server-prep-timeout.sh`. tmux panes, `sudo -i` and `su -` start login shells too, so they also close when idle, a tmux pane with its scrollback. A re-run from saved answers that have no `SESSION_TIMEOUT` applies the 900 s default. Audit: `acc.session_timeout`. A GNOME session on a laptop locks with GNOME's own setting |
| R33 | I | Know who did what | Applied | Each admin logs in with their own account, and root only with the panel's key from the panel's addresses (`users`, `ssh` steps). sudo logs to `/var/log/sudo.log` (sudo-rs: the journal). auditd logs every command an admin runs as root, `execve` and `execveat`, 32-bit programs too on x86_64 (key `admin_root_cmd`). Audit: `ssh.root_login`, `acc.sudo_log`, `mon.auditd` |
| R34 | I | No login for service accounts | Checked | `acc.service_accounts`: no system account (UID below `UID_MIN`, or `nobody`) has a login shell, root aside |
| R35 | I | One account per service | Practice | Left to the packages: each creates its own account where its service does not need root |
| R36 | E | `umask` 0077 and 0027 | Not applied | The panel logs in as root and writes files that containers running as another user must read. With 0077 they could not. The distribution's 022 stays |
| R37 | E | Mandatory access control | Checked | `kern.apparmor`: AppArmor is on (the default on Debian and Ubuntu; Docker gives each container its `docker-default` profile) |
| R38 | E | A group for sudo | Partly | The admin gets sudo through the `sudo` group. The `sudo` binary is not limited to that group (mode 4750): its rules already refuse everyone else |
| R39 | I | sudo settings | Partly | `env_reset` and `use_pty` are in the Debian and Ubuntu `sudoers`, `ignore_dot` is sudo's default, and server-prep adds the log file. Left out: `noexec` (it stops `sudo apt` from running `dpkg` and its scripts), `requiretty` (it breaks sudo in scripts and CI runners that have no terminal) and `umask=0077` (see R36) |
| R40 | I | Unprivileged sudo targets | Not applied | The admin account runs the server, so its sudo target is root. Add rules in `/etc/sudoers.d/` for other users |
| R41 | E | Few `EXEC` rules | Not applied | It follows from `noexec`, left out in R39 |
| R42 | I | No negation in sudo rules | Applied | server-prep writes no sudo rule, only the log file. `acc.nopasswd` lists the `NOPASSWD` rules |
| R43 | I | Arguments in sudo rules | Applied | As R42 |
| R44 | I | Edit files with `sudoedit` | Practice | `sudoedit /etc/ssh/sshd_config` instead of `sudo vim`: the editor then runs as you |
| R45 | E | AppArmor profiles | Checked | `kern.apparmor`. server-prep adds no profile |
| R46 to R49 | H | SELinux | Out of scope | Debian and Ubuntu use AppArmor (R45) |
| R50 | I | Sensitive files | Checked | `acc.sensitive_files`: `/etc/shadow`, `/etc/gshadow` and their `-` backups, the SSH host private keys and `sudoers` are owned by root and closed to other users. `kern.world_writable`: no file in `/etc` that every user can write, and no folder there that every user can write without the sticky bit |
| R51 | E | Change secrets early | Practice | server-prep never saves a token or key in its saved answers. Change a Tailscale key, CrowdSec enroll key or tunnel token in its own console. Cloud images make new SSH host keys at first boot |
| R52 | I | Sockets and pipes | Partly | `fs.protected_fifos=2` (R14). The Docker socket stays `root:docker` 660, and `dock.group` lists the members of the `docker` group, who are root in all but name |
| R53 | M | Files without an owner | Checked | `kern.unowned_files` lists the files whose user or group does not exist (INFO). A folder without an owner counts once, not the files in it, such as a container's bind mount |
| R54 | M | Sticky bit on shared folders | Checked | `kern.sticky_dirs`: every folder that every user can write to has the sticky bit and belongs to root. It does not look inside a folder whose owner or group has no name (`kern.unowned_files` lists that folder): give it an owner, then run the audit again. Under `/etc`, `kern.world_writable` also FAILs for a folder without the sticky bit, so it shows in both checks: fix it there with `sudo chmod o-w <folder>`, since with the sticky bit alone any user can still add files |
| R55 | I | A temporary folder per user | Not applied | A server with one admin gains little from it. Services that set `PrivateTmp=yes` get their own |
| R56 | M | Few setuid and setgid files | Checked | `kern.suid`: the setuid files outside the usual paths belong to a package. The `suid` step lists them for review |
| R57 | E | Few setuid root files | Checked | As R56. Remove the bit where nothing needs it: `sudo chmod u-s <file>` |

## Packages, services and logs (R58 to R80)

| Rec. | Level | Topic | Status | What server-prep does |
|---|---|---|---|---|
| R58 | M | Only the packages you need | Applied | Packages are installed with `--no-install-recommends`, and only when missing |
| R59 | M | Official repositories | Applied | Other software comes only from its maker's repository (Docker, CrowdSec, InfluxData, Cloudflare), with the key fingerprint checked, `signed-by` and a pin at 900. Audit: `upd.repo_keys` |
| R60 | E | Hardened repositories | Out of scope | Debian and Ubuntu have no separate hardened repository |
| R61 | M | Regular updates | Applied | `update` step, then daily security updates (`unattended` step). Audit: `upd.security`, `upd.unattended`, `upd.third_party`, `sys.reboot` |
| R62 | M | No needless services | Applied | `services` step (`DISABLE_SERVICES`: avahi, cups, bluetooth, ModemManager, apport). Audit: `svc.unneeded`, `svc.count` |
| R63 | I | No needless features | Partly | SSH: no X11 or agent forwarding, no user environment, 3 tries per connection (`ssh` step). Audit: `ssh.x11`, `ssh.max_auth` |
| R64 | E | Service privileges | Partly | Endlessh runs with `ProtectSystem=strict` and `ProtectHome=yes`. `dock.privileged` flags the containers that run privileged |
| R65 | E | Services kept apart | Partly | The panel runs each app in its own containers. `dock.privileged` as in R64 |
| R66 | H | Hardened isolation | Out of scope | |
| R67 | I | PAM with a remote directory | Out of scope | No remote user directory, and SSH takes keys only |
| R68 | M | Stored password hashes | Checked | `acc.password_hash`: yescrypt (the default since Debian 11 and Ubuntu 22.04), or SHA-512 with 65536 rounds or more. An older hash is made again at the next password change: `sudo passwd <user>` |
| R69 | I | Remote user databases | Out of scope | As R67 |
| R70 | I | Directory admin accounts | Out of scope | As R67 |
| R71 | E | A logging system | Applied | `logging` step: the journal kept across reboots, capped at 1 GB. Audit: `mon.journal` |
| R72 | E | A log per service | Partly | sudo in `/var/log/sudo.log`, fail2ban and CrowdSec in their own logs, container logs rotated (10 MB x 3) |
| R73 | E | auditd | Partly | `auditd` step: identity files, sudoers, SSH settings, root's SSH keys, Docker, cron, `/etc/hosts`, systemd units, UFW, module tools and calls, admin root commands. Left out from the guide's example: `-w /etc/ -p wa`, the `mount`, `open`, `unlink` and `rename` rules, and `-e 2` (see [Left out on purpose](#left-out-on-purpose)). Audit: `mon.auditd` |
| R74 | I | Local mail service | Out of scope | server-prep installs no mail server. `net.exposure` lists every port open to the internet |
| R75 | I | Mail aliases for service accounts | Out of scope | No local mail: login alerts and the daily report go to Telegram (`telegram` step) |
| R76 | H | File integrity | Applied | `aide` step: a baseline, then a daily check. rkhunter scans for rootkits every day. Audit: `mon.aide`, `mon.rkhunter` |
| R77 | H | Protect the integrity database | Not applied | The AIDE database stays on the server. Keep a copy elsewhere: `/var/lib/aide/aide.db` |
| R78 | E | Network services kept apart | Partly | Each app runs in its own containers, published by the panel's proxy |
| R79 | I | Harden and watch exposed services | Applied | fail2ban, CrowdSec and its firewall bouncer (`ips` step), the Endlessh tarpit on port 22. Audit: `ips.fail2ban`, `ips.crowdsec`, `ips.crowdsec_bouncer`, `ips.failed_logins` |
| R80 | M | Small attack surface | Applied | UFW refuses incoming traffic by default, SSH only from the admin addresses, the tailnet or the tunnel, 80 and 443 only with `EXPOSE_WEB=yes`, and ufw-docker so container ports obey UFW. Audit: `fw.status`, `fw.docker_bypass`, `net.exposure`, `net.sensitive_ports` |

## Left out on purpose

A server that runs Docker and Tailscale breaks with some of the guide's values. These stay as they are:

| Setting | Guide | server-prep | Why |
|---|---|---|---|
| `net.ipv4.ip_forward` | 0 | 1 | Docker routes the traffic of its containers |
| `net.ipv4.conf.*.rp_filter` | 1 | 2 with Docker or Tailscale | Strict mode drops the replies of Tailscale exit nodes and subnet routes, which come back on another interface |
| `net.ipv4.conf.all.arp_filter` | 1 | 0 with Docker or Tailscale | The same reverse-path test for ARP: with policy routing, such as a Tailscale exit node, the route back to the gateway leaves by another interface, so the server would stop answering its gateway's ARP and lose its network |
| `net.ipv4.conf.all.arp_ignore` | 2 | distribution default | A VPS with a /32 address and a gateway outside it would stop answering its gateway's ARP and lose its network |
| `net.ipv4.conf.all.drop_gratuitous_arp` | 1 | distribution default | Some providers move the gateway to another machine and announce it with a gratuitous ARP |
| `kernel.pid_max` | 65536 | distribution default | Many containers can run more processes and threads than that |
| `kernel.panic_on_oops` | 1 | distribution default | One driver error would stop every app until someone restarts the server |
| `kernel.modules_disabled` | 1 | not set | Docker and Tailscale load modules when a network or a VPN starts |
| Boot parameters (R7, R8) | many | not set | A GRUB change and a reboot, and `nosmt` costs half the CPU threads |
| `umask` (R36, R39) | 0077 | 022 | Containers that run as another user could not read the files the panel writes as root |
| sudo `noexec`, `requiretty` (R39) | on | off | `sudo apt` and sudo in scripts and CI runners stop working |
| auditd `-w /etc/ -p wa` (R73) | on | specific files | AIDE checks all of `/etc` every day, and every package update would flood the audit log |
| auditd `mount`, `open`, `unlink`, `rename` (R73) | on | off | Docker mounts and deletes files all day: the log would fill and hide what matters |
| auditd `-e 2` (R73) | on | off | Locked rules change only after a reboot, so a re-run of the `auditd` step could not load its rules |

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `kern.sysctl_anssi` WARN on a server prepared with an older release | the `sysctl` step of that release set fewer values | `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only sysctl --dry-run`, then the same without `--dry-run` |
| `acc.session_timeout` WARN | the server was prepared before `SESSION_TIMEOUT` existed | `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only auth --dry-run`, then the same without `--dry-run` |
| an idle shell closes while a long command runs in it | `TMOUT` counts only the time the prompt waits for input, so this is another tool | check for another `TMOUT` line: `grep -rn TMOUT /etc/profile /etc/profile.d/ /etc/bash.bashrc` |
| you installed Tailscale or Docker on a server prepared without them | the `sysctl` step picks `rp_filter` and `arp_filter` from what is installed when it runs, so both stay 1 (strict), and the audit still passes | `sudo ./server-prep.sh --config /etc/server-prep/server-prep.conf --only sysctl --dry-run`, then the same without `--dry-run`: they become 2 and 0 |
| you want idle shells to stay open | `SESSION_TIMEOUT` is 900 by default | set `SESSION_TIMEOUT="0"` in `/etc/server-prep/server-prep.conf`, then re-run the `auth` step. The audit then gives INFO |
| a service that listens on a port from 61000 to 65535 sometimes fails to start with "address already in use" | the `sysctl` step lets Linux pick the ports of outgoing connections from 32768 to 65535 (the default stops at 60999), so an outgoing connection can hold that port | move the service below 32768, or reserve its port in a file of `/etc/sysctl.d/` (`net.ipv4.ip_local_reserved_ports = 62000`), then `sudo sysctl --system` |
| `acc.password_hash` WARN or FAIL | a password was set before yescrypt became the default | `sudo passwd <user>` makes the hash again. A user with no password needs nothing |
| `kern.sticky_dirs` WARN | a folder that every user can write to has no sticky bit, or does not belong to root | `sudo chmod +t <folder>`, or `sudo chmod o-w <folder>` when other users need not write there |
| `kern.unowned_files` INFO | a user or group was deleted and its files stayed | give them an owner (`sudo chown root:root <file>`) or delete them |
| `acc.sensitive_files` FAIL | a mode or owner changed by hand or by another tool | run the command in the check's `fix` field |

## Official docs

- [ANSSI: Configuration recommendations of a GNU/Linux system](https://messervices.cyber.gouv.fr/guides/en-configuration-recommendations-gnulinux-system)
  ([PDF, version 2.0](https://messervices.cyber.gouv.fr/documents-guides/linux_configuration-en-v2.pdf))
- [Linux kernel: sysctl documentation](https://docs.kernel.org/admin-guide/sysctl/index.html)
- [Linux kernel: Yama](https://docs.kernel.org/admin-guide/LSM/Yama.html)
- [bash manual: TMOUT](https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html)
- [auditctl(8)](https://man7.org/linux/man-pages/man8/auditctl.8.html)
- [crypt(5): password hashing methods](https://manpages.debian.org/crypt.5)
- [sudoers(5)](https://www.sudo.ws/docs/man/sudoers.man/)
- [AppArmor on Debian](https://wiki.debian.org/AppArmor)
