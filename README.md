<div align="center">

# 🔐 linux-access-setup

**Groups, users, sudo, SSH hardening and a system baseline — one interactive script.**

Menu-driven Bash tool to create auditable admin and agent accounts, harden
`sshd` with an automatic safety net, and apply a simple Ubuntu 22.04 hardening
baseline on any major Linux distro.

[![Version](https://img.shields.io/badge/version-1.0.0-blue.svg)](./linux-access-setup.sh)
[![Bash](https://img.shields.io/badge/bash-4%2B-green.svg)](https://www.gnu.org/software/bash/)
[![Platform](https://img.shields.io/badge/platform-Linux-lightgrey.svg)](#-requirements)
[![License](https://img.shields.io/badge/license-MIT-orange.svg)](./LICENSE)

**Quick start →** `sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/linux-access-setup.sh)"`

</div>

---

## ✨ Features

| | Feature | What it does |
|---|---|---|
| 🧭 | **Interactive menu** | Arrow keys, Space / Enter, Clack-style prompts; pick lists instead of free typing |
| 🔎 | **Review first** | Read-only report of SSH, sudo, groups, users, keys, services, sessions and baseline compliance |
| 👥 | **Group-based access** | Role groups for admins, SSH-only users and agents, plus your own groups with their own SSH and sudo rights |
| 🤖 | **Agent accounts** | Non-human, key-only users in a separate group, separate sudo log |
| 🧾 | **Auditable sudo** | Drop-in sudoers files validated with `visudo`, I/O logging, auditd rules per command |
| 🛡️ | **SSH hardening** | Root login, passwords vs keys, per-group `Match` rules, AllowGroups, port (SELinux + firewall), modern crypto, banner, limits |
| ⏱️ | **Safety net** | Lockout checks, `sshd -t`, and an **auto-rollback** unless you confirm that a new login works |
| 🧱 | **System baseline** | Password policy + history, account lockout (faillock), `/tmp` `/var/tmp` `/dev/shm` mount options, sticky bit, login banner, audit boot |
| ✅ | **Compliance check** | PASS / WARN / FAIL table for the baseline |
| ♻️ | **Rollback everywhere** | Every change backs up the files it touches and writes a `rollback.sh` |

## 📦 Menu overview

| # | Menu item | Notes |
|---|---|---|
| 1 | **Review configuration** | Read-only, recommended first |
| 2 | **Set up groups & sudo** | Role group names, sudo policy, auditd |
| 3 | **Manage groups** | Custom groups: SSH, login method, forwarding, sudo (none / password / NOPASSWD / command list) |
| 4 | **Add human user** | One account per person, password and/or SSH key |
| 5 | **Add agent user** | Non-human, key-only |
| 6 | **Add SSH key to a user** | Pick a `.pub` file, paste or give a path |
| 7 | **Harden SSH** | Step by step, preview, auto-rollback |
| 8 | **System baseline** | Password policy, lockout, temp dirs, sticky bit, banner, audit boot, compliance check |
| 9 | **Access summary** | Members, status, sessions, inactive users |
| 10–12 | **Disable / Re-enable / Delete user** | Delete backs up the home directory |
| 13 | **Help** | Explains every feature inside the tool |

## 🚀 Usage

### One-liner (recommended — no download, no git clone)

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/linux-access-setup.sh)"
```

Read-only review, with arguments after `--`:

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/linux-access-setup.sh)" -- --review
```

Without curl:

```bash
sudo bash -c "$(wget -qO- https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/linux-access-setup.sh)"
```

### Download first (to read it before running)

```bash
curl -fsSLO https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/linux-access-setup.sh
less linux-access-setup.sh
sudo bash linux-access-setup.sh
```

### Options

```
sudo bash linux-access-setup.sh                 interactive
sudo bash linux-access-setup.sh --review        read-only report
sudo bash linux-access-setup.sh --review FILE   also save the report to FILE
bash linux-access-setup.sh --help | --version
```

| Environment variable | Purpose |
|---|---|
| `ADMIN_GROUP`, `SSHONLY_GROUP`, `AGENT_GROUP` | Override the role group names |
| `BL_MINLEN`, `BL_REMEMBER`, `BL_DENY`, `BL_UNLOCK`, `BL_BACKLOG` | Baseline defaults (16, 10, 10, 900, 8192) |
| `NO_COLOR=1`, `ASCII=1` | No colors / plain ASCII symbols |

With the one-liner, pass variables through `sudo`, for example
`sudo ADMIN_GROUP=ops-admin bash -c "$(curl -fsSL …)"`.

## 📋 Requirements

| | |
|---|---|
| **Distros** | Debian / Ubuntu, RHEL / Rocky / Alma / CentOS / Fedora, openSUSE / SLES, Arch, Alpine |
| **Shell** | Bash 4+, run as root (`sudo`) |
| **Packages** | Installed on demand: `sudo`, `openssh-server`, `auditd`, `fail2ban`, `libpam-pwquality` |
| **PAM baseline modules** | Debian/Ubuntu with `pam-auth-update`, or the RHEL family with `authselect`. `pam_faillock` needs Linux-PAM 1.4+ (Ubuntu 22.04, RHEL 8.2+) |

## 🗂️ Files

| Path | Content |
|---|---|
| `/var/log/linux-access-setup.log` | Every change, with who ran it |
| `/var/backups/linux-access-setup/<date-time>/` | Copies of changed files + `rollback.sh` |
| `/var/lib/linux-access-setup/` | Group registry, saved group names, disabled users |
| `/etc/sudoers.d/05-access-audit`, `10-*`, `20-*`, `30-*` | sudo policy and logging |
| `/etc/ssh/sshd_config.d/10-hardening.conf` | SSH settings |

## ⚠️ Notes

* **Test on a lab VM first** and take a snapshot before you change production.
* Keep a **second SSH session** open while hardening SSH or changing PAM.
  Both have an auto-rollback (180 s) unless you confirm that a new login works.
* `/tmp` with `noexec` can break installers, update scripts, Java or monitoring
  agents. `/tmp`, `/var/tmp` and audit boot need a reboot.
* The baseline is described in [docs/BASELINE.md](docs/BASELINE.md).
* Always review a script before running it as root. You can pin a release
  instead of `main` by replacing `main` with a tag in the URL.

## 🗺️ Changelog

<details open><summary><b>1.0.0</b> — first public release</summary>

* Groups & users (human / agent), custom groups with SSH and sudo permissions
* sudo + auditd auditing, `visudo` validation with safe restore
* Interactive SSH hardening with lockout checks and auto-rollback
* System baseline: password policy + history, faillock, temp dirs, sticky bit,
  banner, audit boot, compliance check
* Review mode (`--review`) and built-in help
* One-liner support (`bash -c "$(curl …)"` and `curl … | sudo bash`)

</details>

## 📄 License

[MIT](./LICENSE)
