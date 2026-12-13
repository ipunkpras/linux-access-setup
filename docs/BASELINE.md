# System baseline

The **System baseline** menu applies a simple hardening baseline written for
Ubuntu 22.04 and adapted to other distros. Each item below is one module in the
menu; **Compliance check** (also part of `--review`) reports PASS / WARN / FAIL
for every row of the table at the end.

## 1. Password policy

| Setting | Value | Where |
|---|---|---|
| Minimum length | `minlen = 16` | `/etc/security/pwquality.conf` |
| Digit / uppercase / lowercase | `dcredit = -1`, `ucredit = -1`, `lcredit = -1` | same |
| History | last **10** passwords cannot be reused | `pam_pwhistory` |

* Debian/Ubuntu: installs `libpam-pwquality` if needed; history is enabled with a
  `pam-auth-update` profile (`/usr/share/pam-configs/linux-access-setup-pwhistory`),
  so it survives package updates. `common-*` files are never edited by hand.
* RHEL family: `authselect enable-feature with-pwhistory` and
  `/etc/security/pwhistory.conf`.
* `remember=` only works on `pam_pwhistory.so` (or `pam_unix.so`). On
  `pam_permit.so` it does nothing; the compliance check warns about that.

## 2. Account lockout (faillock)

| Setting | Value | Where |
|---|---|---|
| Failed attempts before lock | `deny = 10` | `/etc/security/faillock.conf` |
| Automatic unlock | `unlock_time = 900` (15 min) | same |

* Debian/Ubuntu: two `pam-auth-update` profiles (`preauth` / `authfail` and
  `account`). RHEL family: `authselect enable-feature with-faillock`.
* Wrong `sudo` passwords count too. `root` is not locked. Key-only accounts
  (agents) are not affected.
* Unlock an account: `faillock --user <name> --reset`.
* Auto-rollback of the PAM files after 180 s unless you confirm that a new login
  and `sudo` still work.

## 3. Temporary directories

| Mount | Options |
|---|---|
| `/tmp` | tmpfs, `nosuid,nodev,noexec` (`tmp.mount`, or `/etc/fstab` if `/tmp` is already there) |
| `/var/tmp` | bind mount of `/tmp` (`nosuid,nodev,noexec`) |
| `/dev/shm` | `nosuid,nodev`, optional `noexec` (remounted at once) |

`/etc/fstab` is validated with `findmnt --verify` and restored on error.
`/tmp` and `/var/tmp` need a reboot. `noexec` can break installers, update
scripts, Java and monitoring agents.

## 4. Sticky bit

Every world-writable directory on local file systems gets the sticky bit:

```bash
df --local -P | awk 'NR>1 {print $6}' | xargs -I '{}' \
  find '{}' -xdev -type d \( -perm -0002 -a ! -perm -1000 \) 2>/dev/null
```

## 5. Login banner

* `/etc/issue` (console) and `/etc/issue.net` (SSH), owner `root:root`, mode `644`.
* Text: a standard warning, a file (for example your organization's official
  text) or typed line by line.
* Optional: `Banner /etc/issue.net` in `sshd`.

## 6. Audit boot

`GRUB_CMDLINE_LINUX` gets `audit=1 audit_backlog_limit=8192` (existing parameters
are kept), then `update-grub`, `grub2-mkconfig` or `grubby --update-kernel=ALL`.
Needs a reboot. auditd itself is installed in **Set up groups & sudo**.

## SSH settings in the baseline

Applied with **Harden SSH**:

| Setting | Value |
|---|---|
| `PermitRootLogin` | `no` |
| `MaxAuthTries` | `3` |
| `LoginGraceTime` | `30` |
| `X11Forwarding` | `no` |
| `ClientAliveInterval` / `ClientAliveCountMax` | `300` / `2` |
| `Banner` | `/etc/issue.net` |
| `/etc/ssh/sshd_config` | owner root, `og-rwx` |
| fail2ban `sshd` jail | `maxretry 5`, `findtime 10m`, `bantime 1h` (optional) |

## Compliance check

| Check | PASS when |
|---|---|
| Password length / complexity | pwquality active, `minlen >= 16`, digit + upper + lower required |
| Password history | `pam_pwhistory` (or `pam_unix remember=`) with `remember >= 10` |
| Account lockout | `pam_faillock` in auth + account, `deny <= 10` |
| SSH settings | values in the table above |
| auditd | service active |
| Audit boot | `audit=1` in `/proc/cmdline` (WARN: configured, reboot pending) |
| `/tmp`, `/var/tmp`, `/dev/shm` | mounted with the options above |
| Sticky bit | no world-writable directory without it |
| Banner | custom text in `/etc/issue` and `/etc/issue.net`, root, no exec / group-other write |
| fail2ban | `sshd` jail active (WARN only) |

## Manual verification

```bash
sshd -T | grep -E 'permitrootlogin|maxauthtries|logingracetime|banner'
systemctl is-active auditd
grep -o 'audit=1' /proc/cmdline
findmnt /tmp; findmnt /var/tmp; findmnt /dev/shm
cat /etc/issue.net
faillock --user <name>
```
