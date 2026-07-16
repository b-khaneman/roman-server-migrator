# Roman Server Migrator

**Production-grade Ubuntu → Ubuntu server migration utility**

| English | فارسی |
|---------|-------|
| Pure Bash tool for migrating Ubuntu servers with rsync over SSH. Run on the **destination** server; data is **pulled** from the **source**. | ابزار مهاجرت سرور اوبونتو به اوبونتو با Bash خالص و rsync از طریق SSH. روی **سرور مقصد** اجرا می‌شود و داده از **سرور مبدأ** **کشیده** می‌شود. |

**Version:** 1.1.0

---

## Table of Contents / فهرست

1. [Features](#features--ویژگی‌ها)
2. [Architecture](#architecture--معماری)
3. [Requirements](#requirements--پیش‌نیازها)
4. [Installation](#installation--نصب)
5. [Usage](#usage--نحوه-استفاده)
6. [Important Warnings](#important-warnings--هشدارهای-مهم)
7. [Paths](#paths--مسیرها)
8. [Troubleshooting](#troubleshooting--عیب‌یابی)

---

## Features / ویژگی‌ها

### English

- **Full server migration** — phased pipeline: detect → DB dump → filesystem → SSL → apps → VPN → Docker → users → cron → services → DB restore → verify
- **Incremental sync** — filesystem-only delta sync for cutover windows
- **Backup & restore** — local tar archives with optional DB dumps
- **Resume** — interrupted migrations continue from the last completed phase
- **Automatic rollback** — pre-migration snapshot with rollback on failure
- **Destination network preserved** — public IP, gateway, interface, hostname, and `machine-id` stay on the destination
- **Smart detection** — Pasarguard, pg-node, MySQL/MariaDB, PostgreSQL, SQLite, Let's Encrypt, acme.sh, WireGuard, OpenVPN, GRE tunnels, iptables/nftables, Docker
- **Interactive TUI** — menu-driven operation (options 1–8)
- **CLI mode** — scriptable commands with flags
- **Logging & verification** — timestamped logs and post-migration health report

### فارسی

- **مهاجرت کامل سرور** — خط لوله مرحله‌ای: شناسایی → dump دیتابیس → فایل‌سیستم → SSL → اپلیکیشن‌ها → VPN → Docker → کاربران → cron → سرویس‌ها → بازگردانی DB → تأیید
- **همگام‌سازی افزایشی** — فقط فایل‌سیستم برای پنجره cutover
- **پشتیبان‌گیری و بازیابی** — آرشیو tar محلی همراه dump دیتابیس
- **ادامه از قطع** — ادامه مهاجرت از آخرین فاز تکمیل‌شده
- **بازگشت خودکار** — snapshot قبل از مهاجرت و rollback در صورت خطا
- **حفظ شبکه مقصد** — IP عمومی، gateway، interface، hostname و `machine-id` روی مقصد باقی می‌ماند
- **شناسایی هوشمند** — Pasarguard، pg-node، MySQL/MariaDB، PostgreSQL، SQLite، Let's Encrypt، acme.sh، WireGuard، OpenVPN، تونل GRE، iptables/nftables، Docker
- **منوی تعاملی TUI** — گزینه‌های ۱ تا ۸
- **حالت CLI** — دستورات قابل اسکریپت با فلگ‌ها
- **لاگ و تأیید** — لاگ با timestamp و گزارش سلامت پس از مهاجرت

---

## Architecture / معماری

```
┌─────────────────────────────────────────────────────────────┐
│                    DESTINATION SERVER                        │
│  (where you run server-migrator.sh as root)                  │
│                                                              │
│   ┌──────────────┐    SSH + rsync     ┌──────────────┐      │
│   │  Migrator    │ ─────────────────► │   SOURCE     │      │
│   │  (pull)      │    pulls data      │   SERVER     │      │
│   └──────────────┘                    └──────────────┘      │
│                                                              │
│   • Destination IP / netplan / hostname preserved            │
│   • Rollback snapshot stored locally on destination          │
│   • State file tracks completed phases for resume            │
└─────────────────────────────────────────────────────────────┘
```

| English | فارسی |
|---------|-------|
| Always install and run the script on the **new (destination) server**. | اسکریپت را همیشه روی **سرور جدید (مقصد)** نصب و اجرا کنید. |
| The destination **pulls** files from the source via `rsync` over SSH. | مقصد فایل‌ها را با `rsync` از طریق SSH از مبدأ **می‌کشد**. |
| Network identity (IP, gateway, hostname) of the destination is **never overwritten** from the source. | هویت شبکه مقصد (IP، gateway، hostname) از مبدأ **هرگز بازنویسی نمی‌شود**. |
| Live database directories are excluded from raw rsync; databases are migrated via dump/restore. | دایرکتوری‌های دیتابیس زنده از rsync خام مستثنی‌اند؛ DB با dump/restore منتقل می‌شود. |

---

## Requirements / پیش‌نیازها

### English

| Item | Details |
|------|---------|
| **OS** | Ubuntu **20.04**, **22.04**, or **24.04** (destination; source should also be Ubuntu) |
| **Privileges** | **root** (`sudo`) |
| **SSH** | Key-based access from destination → source (`BatchMode=yes`; password auth will fail) |
| **Core tools** | `rsync`, `ssh`, `tar`, `gzip`, `awk`, `sed`, `grep`, `find`, `systemctl`, `base64` |
| **Optional tools** | `mysqldump`, `mysql`, `pg_dumpall`, `psql`, `sqlite3`, `docker`, `iptables`, `nft`, `wg`, `certbot` |
| **Disk space** | Enough free space on destination for full copy + rollback snapshot + DB dumps |
| **Network** | Stable SSH between destination and source (port 22 or custom) |

### فارسی

| مورد | جزئیات |
|------|--------|
| **سیستم‌عامل** | اوبونتو **۲۰.۰۴**، **۲۲.۰۴** یا **۲۴.۰۴** (مقصد؛ مبدأ هم بهتر است اوبونتو باشد) |
| **دسترسی** | **root** (`sudo`) |
| **SSH** | دسترسی با کلید از مقصد به مبدأ (`BatchMode=yes`؛ احراز با رمز عبور کار نمی‌کند) |
| **ابزارهای اصلی** | `rsync`، `ssh`، `tar`، `gzip`، `awk`، `sed`، `grep`، `find`، `systemctl`، `base64` |
| **ابزارهای اختیاری** | `mysqldump`، `mysql`، `pg_dumpall`، `psql`، `sqlite3`، `docker`، `iptables`، `nft`، `wg`، `certbot` |
| **فضای دیسک** | فضای کافی روی مقصد برای کپی کامل + snapshot بازگشت + dump دیتابیس |
| **شبکه** | SSH پایدار بین مقصد و مبدأ (پورت ۲۲ یا سفارشی) |

---

## Installation / نصب

### English

```bash
# On the DESTINATION server
git clone https://github.com/YOUR_USERNAME/roman-server-migrator.git
cd roman-server-migrator
chmod +x server-migrator.sh

# Optional: install missing base packages
apt update && apt install -y rsync openssh-client
```

### فارسی

```bash
# روی سرور مقصد
git clone https://github.com/YOUR_USERNAME/roman-server-migrator.git
cd roman-server-migrator
chmod +x server-migrator.sh

# اختیاری: نصب بسته‌های پایه
apt update && apt install -y rsync openssh-client
```

### SSH key setup / راه‌اندازی کلید SSH

```bash
# On destination — generate key if needed
ssh-keygen -t ed25519 -f /root/.ssh/migrator_key -N ""

# Copy public key to source
ssh-copy-id -i /root/.ssh/migrator_key.pub root@SOURCE_IP

# Test (must succeed without password prompt)
ssh -i /root/.ssh/migrator_key -o BatchMode=yes root@SOURCE_IP echo ok
```

---

## Usage / نحوه استفاده

### Interactive TUI / منوی تعاملی

```bash
sudo ./server-migrator.sh
```

| # | English | فارسی |
|---|---------|-------|
| **1** | Full Server Migration | مهاجرت کامل سرور |
| **2** | Incremental Sync | همگام‌سازی افزایشی |
| **3** | Backup | پشتیبان‌گیری محلی |
| **4** | Restore | بازیابی از پشتیبان |
| **5** | Verify | اجرای بررسی سلامت |
| **6** | Resume Interrupted Migration | ادامه مهاجرت قطع‌شده |
| **7** | Logs | مشاهده لاگ‌ها |
| **8** | Exit | خروج |

### CLI commands / دستورات CLI

```bash
# Show help
sudo ./server-migrator.sh --help

# Full migration (non-interactive source)
sudo ./server-migrator.sh full -s 10.0.0.5 -u root -p 22 -i /root/.ssh/migrator_key -v

# Incremental filesystem sync
sudo ./server-migrator.sh incremental -s 10.0.0.5 -i /root/.ssh/migrator_key

# Create local backup
sudo ./server-migrator.sh backup

# Restore from backup
sudo ./server-migrator.sh restore
sudo ./server-migrator.sh restore /var/lib/roman-migrator/backups/backup-20260101-120000

# Resume after interruption
sudo ./server-migrator.sh resume

# Run verification
sudo ./server-migrator.sh verify

# View logs
sudo ./server-migrator.sh logs

# Manual rollback to pre-migration snapshot
sudo ./server-migrator.sh rollback

# Dry-run (rsync simulation)
sudo ./server-migrator.sh full -s 10.0.0.5 -n
```

### CLI options / گزینه‌های CLI

| Flag | English | فارسی |
|------|---------|-------|
| `-s, --source HOST` | Source server IP/hostname | IP/hostname سرور مبدأ |
| `-u, --user USER` | SSH user (default: root) | کاربر SSH (پیش‌فرض: root) |
| `-p, --port PORT` | SSH port (default: 22) | پورت SSH (پیش‌فرض: ۲۲) |
| `-i, --identity KEY` | SSH private key path | مسیر کلید خصوصی SSH |
| `-v, --verbose` | Verbose output | خروجی پرجزئیات |
| `-d, --debug` | Debug output | خروجی دیباگ |
| `-n, --dry-run` | rsync dry-run (no changes) | شبیه‌سازی rsync بدون تغییر |
| `-j, --jobs N` | Parallelism hint | تعداد job موازی |

### Recommended migration workflow / گردش کار پیشنهادی

| Step | English | فارسی |
|------|---------|-------|
| 1 | Set up SSH key from destination → source | راه‌اندازی کلید SSH از مقصد به مبدأ |
| 2 | Run **Backup** on destination (safety net) | اجرای **پشتیبان** روی مقصد |
| 3 | Run **Full Migration** during maintenance window | اجرای **مهاجرت کامل** در پنجره نگهداری |
| 4 | Run **Verify** and check logs | اجرای **تأیید** و بررسی لاگ |
| 5 | Point DNS / traffic to destination IP | تغییر DNS / ترافیک به IP مقصد |
| 6 | Optional: **Incremental Sync** before final cutover | اختیاری: **همگام‌سازی افزایشی** قبل از cutover نهایی |

---

## Important Warnings / هشدارهای مهم

### English

> **This tool modifies production systems. Always test on staging first.**

- **Backup first** — use menu option 3 or your own snapshot before migrating.
- **SSH keys required** — password authentication is disabled (`BatchMode=yes`).
- **Localhost warning** — if both source and destination are `localhost`, the script warns you; it will sync the host onto itself.
- **Rollback uses disk space** — a full copy snapshot is created before migration (not hardlinks).
- **Database credentials** — MySQL dump uses `mysqldump --all-databases`; ensure `debian-sys-maint` or root access works on the source.
- **SSL certificates** — Let's Encrypt certs are copied; verify renewal timers after migration.
- **Firewall rules** — iptables/nftables rules are applied on destination; confirm you won't lock yourself out.
- **Reboot may be needed** — after network restore, especially if `netplan apply` fails.
- **Do not run two instances** — a lock file prevents concurrent runs.
- **Source stays online** — the source server is read-only during pull; plan DNS cutover separately.

### فارسی

> **این ابزار سیستم‌های production را تغییر می‌دهد. حتماً ابتدا روی محیط تست امتحان کنید.**

- **ابتدا پشتیبان** — گزینه ۳ منو یا snapshot خودتان قبل از مهاجرت.
- **کلید SSH الزامی** — احراز با رمز عبور غیرفعال است (`BatchMode=yes`).
- **هشدار localhost** — اگر مبدأ و مقصد هر دو `localhost` باشند، هشدار می‌دهد؛ سرور روی خودش sync می‌شود.
- **rollback فضا می‌خواهد** — snapshot کپی کامل قبل از مهاجرت ساخته می‌شود (نه hardlink).
- **اعتبارنامه دیتابیس** — dump با `mysqldump --all-databases`؛ دسترسی `debian-sys-maint` یا root روی مبدأ لازم است.
- **گواهی SSL** — گواهی Let's Encrypt کپی می‌شود؛ timer تمدید را بعد از مهاجرت بررسی کنید.
- **قوانین فایروال** — قوانین iptables/nftables روی مقصد اعمال می‌شود؛ قفل شدن دسترسی را در نظر بگیرید.
- **ممکن است reboot لازم باشد** — بعد از بازگردانی شبکه، به‌ویژه اگر `netplan apply` شکست بخورد.
- **دو نمونه همزمان اجرا نکنید** — فایل قفل از اجرای همزمان جلوگیری می‌کند.
- **مبدأ آنلاین می‌ماند** — مبدأ در حین pull فقط خوانده می‌شود؛ cutover DNS را جداگانه برنامه‌ریزی کنید.

---

## Paths / مسیرها

| Path | English | فارسی |
|------|---------|-------|
| `/var/log/roman-migrator/` | Daily logs (`migrator-YYYYMMDD.log`) and verify reports | لاگ روزانه و گزارش‌های تأیید |
| `/var/lib/roman-migrator/` | State, backups, rollback snapshots | state، پشتیبان‌ها، snapshot بازگشت |
| `/var/lib/roman-migrator/migration.state` | Phase completion state (resume) | وضعیت فازها (ادامه) |
| `/var/lib/roman-migrator/migrator.lock` | Single-instance lock | قفل تک‌نمونه |
| `/var/lib/roman-migrator/backups/` | Local backup archives | آرشیوهای پشتیبان محلی |
| `/var/lib/roman-migrator/snapshots/` | Pre-migration rollback + network snapshots | snapshot بازگشت و شبکه |
| `/var/tmp/roman-migrator/` | Temporary exports (DB dumps, Docker, firewall) | export موقت (dump DB، Docker، فایروال) |

### Migration phases / فازهای مهاجرت

`detect` → `db_dump` → `filesystem` → `ssl` → `pasarguard` → `pg_node` → `vpn` → `docker` → `users` → `cron` → `services` → `db_restore`

Each completed phase is saved in `migration.state`. Use **Resume** (option 6) to continue after interruption.

---

## Troubleshooting / عیب‌یابی

### SSH connection fails / خطای اتصال SSH

| English | فارسی |
|---------|-------|
| Verify key is on source: `cat ~/.ssh/authorized_keys` on source | کلید روی مبدأ: `cat ~/.ssh/authorized_keys` |
| Test manually: `ssh -i KEY -o BatchMode=yes root@SOURCE echo ok` | تست دستی با همان دستور |
| Check firewall on source allows destination IP on SSH port | فایروال مبدأ IP مقصد را روی پورت SSH باز کند |
| Confirm correct port with `-p` flag | پورت صحیح با `-p` |

### Migration interrupted / قطع شدن مهاجرت

```bash
sudo ./server-migrator.sh resume
```

Check `migration.state` and logs at `/var/log/roman-migrator/`.

### Automatic rollback triggered / فعال شدن rollback خودکار

If a phase fails during active migration, the script restores the pre-migration snapshot. Review:

```bash
sudo tail -100 /var/log/roman-migrator/migrator-$(date +%Y%m%d).log
sudo ./server-migrator.sh rollback   # manual rollback if needed
```

### MySQL/PostgreSQL restore errors / خطای بازگردانی DB

| English | فارسی |
|---------|-------|
| Check dump files in `/var/tmp/roman-migrator/exports/databases/` | فایل‌های dump در مسیر بالا |
| Ensure `mysql` / `psql` clients exist on destination | کلاینت `mysql` / `psql` روی مقصد نصب باشد |
| Start DB service: `systemctl start mysql` or `postgresql` | سرویس DB را start کنید |

### Network lost after migration / از دست رفتن شبکه

The script restores destination network config from `/var/lib/roman-migrator/snapshots/dest-network/`. If connectivity is lost:

1. Use provider console (VNC/IPMI)
2. Restore netplan manually from snapshot
3. Reboot if `netplan apply` failed

### Another instance running / نمونه دیگر در حال اجرا

```bash
# Check lock
cat /var/lib/roman-migrator/migrator.lock
# If stale (process not running), remove:
rm -f /var/lib/roman-migrator/migrator.lock
```

### View logs / مشاهده لاگ

```bash
sudo ./server-migrator.sh logs
# or
sudo tail -f /var/log/roman-migrator/migrator-$(date +%Y%m%d).log
```

---

## License / مجوز

MIT — use at your own risk. Always test before production migrations.

---

## Author / نویسنده

Roman Server Migrator — Bash-native Ubuntu migration utility.
