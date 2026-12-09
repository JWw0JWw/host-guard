# Knownstate

[![CI](https://github.com/JWw0JWw/knownstate/actions/workflows/ci.yml/badge.svg)](https://github.com/JWw0JWw/knownstate/actions/workflows/ci.yml)
[![GitHub Release](https://img.shields.io/github/v/release/JWw0JWw/knownstate)](https://github.com/JWw0JWw/knownstate/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-Ubuntu%20%7C%20Debian-E95420)](#requirements)
[![Zero Dependencies](https://img.shields.io/badge/Dependencies-Zero%20(Bash%20%2B%20Python%203)-success)](#requirements)

Lightweight, read-first Linux health auditing, baseline drift detection, and
guarded remediation. Version **0.8.0**.

> Renamed from `sysmaint`. The old command name still works as an alias and will be removed at v1.0.

The project is read-only by default. Routine audits never modify system state,
never change permissions, and never prompt for a root password. Remediation is a
separate, explicit action workflow with a preview and confirmation gate.

## Principles

1. **Read-only audits by default.** Health, boot, network, storage, hardware,
   security, packages, diagnostics, maintenance audit, investigate, trends,
   changes, and overview never alter the system during inspection.
2. **Diagnostic-first reporting.** Every non-`PASS` result maps to a stable
   `KNOWNSTATE_*` finding ID in `config/diagnostic_catalog.json`, so reports can
   render exact investigation commands and compact terminal digests.
3. **Tiered remediation safety.** Destructive or system-altering actions live
   only in explicit action workflows such as `maintenance_actions.sh`,
   `backup.sh`, and `duplicate_scan.py --clean`. They preview, confirm, and
   verify; Level 4 findings are manual guidance only.
4. **Portability.** No personal usernames, hostnames, or host-specific mount
   UUIDs are required in tracked defaults. Host-specific values belong in the
   ignored `config/local.conf`.

## Why Knownstate?

- **No background daemons.** Nothing runs until you start it. Scheduled reports
  are opt-in, unprivileged `systemd --user` timers.
- **No external dependencies.** No `pip` packages, no virtual environment, no
  build step. Standard Ubuntu/Debian Bash and Python 3 run it as-is.
- **Readable by default.** A compact terminal digest for each report
  (`overview`, `health`, `security`, and the rest), a complete timestamped
  report saved under `reports/`, and `knownstate investigate <ID>` for the full
  drill-down on any finding.
- **Safe by design.** The 4-tier remediation model keeps every routine audit
  read-only: no state changes and no `sudo` prompt. Actions that change the
  system are separate, explicit, and always previewed and confirmed.

## Requirements

- Ubuntu or Debian with Bash and Python 3 (standard library only)
- No build step, no `pip` packages, and no virtual environment; Bash, Python 3,
  and the required core utilities are part of a standard Ubuntu/Debian install
- Optional utilities are detected gracefully: `systemctl`, `journalctl`, `ss`,
  `ip`, `sensors`, `smartctl`, `notify-send`, `tar`, `gzip`, `sha256sum`,
  `findmnt`, `dpkg-query`, and `apt-get`

## Installation

The repository and installed command are both named `knownstate`.

```bash
git clone https://github.com/JWw0JWw/knownstate.git
cd knownstate
./scripts/install.sh
```

You can also download a source archive from GitHub, extract it, open a terminal
in the extracted folder, and run `./scripts/install.sh`. If a ZIP download drops
the executable bit, run `chmod +x knownstate scripts/install.sh` first.

To run the toolkit directly from the checkout without installing it:

```bash
./knownstate help
./knownstate overview
```

The installer is unprivileged. It creates `~/.local/bin/knownstate` as a symlink
to this checkout and a `~/.local/bin/sysmaint` compatibility alias, reports
whether `~/.local/bin` is on `PATH`, initializes the runtime directories, and
adds best-effort bash-completion symlinks for both names under
`~/.local/share/bash-completion/completions/`. It never edits shell profiles,
never uses root, and never installs into `/usr/local/bin`.

If `~/.local/bin` is not on `PATH`, add it yourself:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Verify:

```bash
knownstate --version
knownstate help
```

Uninstall the symlinks without touching reports, snapshots, backups, or settings:

```bash
./scripts/install.sh --uninstall
```

The installer refuses to replace or delete an unrelated file or symlink.

### Upgrading from sysmaint

If you used the old `sysmaint` timers, stop and remove them before you enable the
new `knownstate-report-*` units:

```bash
systemctl --user disable --now sysmaint-report-*.timer
rm -f ~/.config/systemd/user/sysmaint-report-*.{service,timer}
systemctl --user daemon-reload
```

Old `SYSMAINT_*` environment variables are ignored. Use the matching
`KNOWNSTATE_*` names instead.

Re-run `./scripts/install.sh` to upgrade `~/.local/bin/sysmaint` into a
compatibility alias that points at `knownstate`. The alias remains until v1.0.

## Quickstart

```bash
knownstate doctor               # first-run setup & readiness check
knownstate overview              # all read-only audits, compact digest
knownstate health --json         # one machine-readable JSON document on stdout
knownstate overview --full       # stream the complete saved report
knownstate overview --quiet      # counts and report path only

knownstate health
knownstate boot
knownstate network
knownstate storage
knownstate hardware
knownstate security
knownstate packages
knownstate diagnostics
knownstate maintenance
knownstate maintenance audit
knownstate investigate services
knownstate duplicates
```

Every report-writing command saves its complete report under `reports/` and
prints a compact digest. Add `--full` for the complete report or `--quiet` for
counts and the saved path. `--notify` requests a one-time desktop notification
on a manual run.

Add `--json` for machine-readable output. stdout then carries exactly one JSON
document and nothing else, so it pipes straight into `jq` or
`python3 -m json.tool`:

```bash
knownstate health --json | jq '.counts, .findings[].id'
knownstate overview --json | jq '.modules'
```

The document has `schema_version` (`1.0`), `tool`, `version`, `command`,
`overall_status`, `counts` (`passed`, `info`, `notice`, `warn`, `critical`,
`actionable`), `report_path`, `modules` (the per-module roll-up, populated for
`overview`), and `findings`. Every finding carries `timestamp`, `module`,
`severity`, `id`, `title`, `category`, `message`, `evidence`, `context`,
`actionable`, `remediation_level`, `remediation_command`, and
`investigate_command`, sorted by severity. The complete human-readable report is
still saved, retention still runs, and `--notify` still works. `--json` conflicts
with `--full` and `--quiet` and exits `2`.

## Setup check

Run the read-only doctor before the first audit, or when a command fails:

```bash
./knownstate doctor
```

It checks the Bash and Python versions, the resolved checkout and
runtime-directory write access (`reports/`, `snapshots/`, `logs/`, `backups/`),
`knownstate` on `PATH` and Bash completion, `config/settings.conf` plus an
optional `config/local.conf`, catalog validation, the `systemd` user manager and
desktop notifications, and the core and optional system tools. A missing
optional tool names the audit module that skips it (for example `sensors` for
`hardware` thermal readings).

The last block prints `Ready`, `Optional missing`, and `Action needed` counts. It
exits `0` when the core runtime is usable, `1` when Python 3, catalog validation,
or a runtime directory fails, and `2` for invalid usage. No check modifies system
state or prompts for `sudo`.

## Sample Output

These are real read-outs from an Ubuntu host checked out at `~/knownstate`. The
home directory is abbreviated and report timestamps change on every run, so your
counts and finding IDs will differ.

### `knownstate overview` (Compact Terminal Digest)

```text
============================================================
  KNOWNSTATE OVERVIEW
============================================================
Overall Status : HEALTHY (Notices Available)
Summary Counts : 39 Passed | 2 Info | 1 Notice | 0 Warnings | 0 Critical | 0 Actionable
Report         : ~/knownstate/reports/overview_20261207_010612_298092327.txt

MODULE ROLL-UP
  boot               4 passed · 0 notice · 0 warn · 0 critical
  changes            1 passed · 0 notice · 0 warn · 0 critical
  diagnostics        1 passed · 0 notice · 0 warn · 0 critical
  hardware           3 passed · 0 notice · 0 warn · 0 critical
  health             8 passed · 0 notice · 0 warn · 0 critical
  maintenance        5 passed · 0 notice · 0 warn · 0 critical
  network            4 passed · 0 notice · 0 warn · 0 critical
  packages           1 passed · 0 notice · 0 warn · 0 critical
  security           8 passed · 0 notice · 0 warn · 0 critical
  storage            3 passed · 1 notice · 0 warn · 0 critical
  trends             1 passed · 0 notice · 0 warn · 0 critical

CONCERNS (1)
[NOTICE] KNOWNSTATE_DUPLICATE_FILES (storage) Latest duplicate scan lists 29 duplicate file entries
  → knownstate investigate KNOWNSTATE_DUPLICATE_FILES

Full detail: knownstate overview --full   (report keeps every item)
```

The digest prints one two-line block per `NOTICE`/`WARN`/`CRITICAL` concern, with
the exact `investigate` command for that finding ID. `PASS` and `INFO` results
only appear in the counts and the module roll-up.

### `knownstate investigate KNOWNSTATE_APT_CACHE_LARGE` (Catalog Drill-Down & Safety Tier)

```text
============================================================
  KNOWNSTATE - Linux System Maintenance Toolkit
============================================================


--- Catalog Lookup: KNOWNSTATE_APT_CACHE_LARGE ---
Category     : maintenance
Severity     : NOTICE
Title        : APT package cache exceeds warning threshold
Significance : Cached .deb installer files can be safely cleared to reclaim disk space.

Recommended Diagnostic Commands:
  1. du -sh /var/cache/apt/archives

Guided Remediation (Level 2, requires confirmation):
  Action   : Clear downloaded APT package archives
  Command  : knownstate maintenance clean-cache
  Dry-run  : du -sh /var/cache/apt/archives
  Verify   : du -sm /var/cache/apt/archives
```

Every investigation is read-only. The remediation block names its safety level,
the exact action command, the dry-run preview, and the check that verifies the
result afterwards. Level 2–3 actions always ask before running; Level 4 findings
print guidance only.

### `knownstate timer status` (Automated `systemd` User Schedules)

```text
--- KNOWNSTATE SCHEDULED REPORT TIMERS ---
  Report       State     OnCalendar                 Next run
  overview     disabled  Mon *-*-* 06:00:00         -
  health       disabled  *-*-* 06:00:00             -
  boot         disabled  *-*-* 06:00:00             -
  network      disabled  *-*-* 06:00:00             -
  storage      disabled  Mon *-*-* 06:00:00         -
  security     disabled  *-*-* 06:00:00             -
  packages     disabled  Mon *-*-* 06:00:00         -
  maintenance  disabled  *-*-* 06:00:00             -
  hardware     disabled  Mon *-*-* 06:00:00         -
  duplicates   disabled  *-*-01 06:00:00            -
[INFO] Unit directory: ~/.config/systemd/user
[INFO] Use 'knownstate timer enable <report>' to schedule a report.
```

Each row shows the configured default `OnCalendar=`; `timer enable <report>`
writes and starts the unprivileged user service and timer, and `Next run` then
shows the scheduled activation.

## The 11 modules

| Command | Purpose |
| --- | --- |
| `health` | Disk, inode, RAM/swap, CPU load, zombies, units, reboot state |
| `boot` | Boot timing, categorized kernel/journal faults, crashes |
| `network` | Gateway, DNS, interface errors, external-listener exposure |
| `storage` | Filesystems, read-only mounts, fstab, large files, duplicates |
| `hardware` | Thermal sensors, kernel throttling, SMART drive health |
| `security` | UID 0, firewall, AppArmor, tmp permissions, updates, drift |
| `packages` | dpkg/APT consistency, held packages, package inventory |
| `diagnostics` | Hardware and OS environment inventory |
| `maintenance` | Reclaimable space audit and catalog-driven actions |
| `investigate` | Targeted read-only deep dive by topic or Finding ID |
| `overview` | Master report combining all read-only audits |

`duplicates` is the storage module's duplicate scanner. It is read-only by
default and classifies duplicates into Tier 1 (same filename or download copy),
Tier 2 (cross-directory), and Tier 3 (hidden/system path). `--clean` is an
interactive Level 2 action that previews each group and keeps one verified copy.

`doctor` is not a report module: it is a read-only setup check that saves no
report and exits `0`/`1`/`2`.

## Exit codes and severity

- `0`: success or a deliberately cancelled interactive prompt
- `1`: runtime/operational failure, or an unknown finding ID
- `2`: invalid CLI usage, argument-count mismatch, or contract violation

Severities are `PASS`, `INFO`, `NOTICE`, `WARN`, and `CRITICAL`. `ACTIONABLE`
is derived for `NOTICE`/`WARN`/`CRITICAL` findings that have a Level 1–3
remediation entry.

## 4-tier remediation model

- **Level 1 — Safe automatic:** expired or count-exceeded reports and Knownstate
  staging files. `--auto` may be used only here.
- **Level 2 — Interactive cleanup:** APT cache, autoremove, journal vacuuming,
  `systemd-tmpfiles --clean`, duplicate review. Preview and ask `[y/N]`.
- **Level 3 — Guided remediation:** failed units, firewall/AppArmor, package DB
  or mount issues. Print diagnostics and repair commands; never auto-execute.
- **Level 4 — Manual intervention only:** thermal/SMART alerts, exposed ports,
  security drift, world-writable sensitive paths, filesystem corruption, kernel
  panics/OOMs, unexpected UID 0. Print guidance only.

Filesystem repair (`fsck`) is never run automatically on mounted filesystems.

## Scheduled report timers

Scheduled reports use unprivileged `systemd --user` timers:

```bash
knownstate timer status
knownstate timer enable overview
knownstate timer disable overview
knownstate timer interval health hourly
knownstate timer interval health default
knownstate timer reset overview
knownstate timer notify on
knownstate timer notify off
knownstate timer notify status
```

Supported reports are `overview`, `health`, `boot`, `network`, `storage`,
`security`, `packages`, `maintenance`, `hardware`, and `duplicates`. Intervals
accept `hourly`, `daily`, `weekly`, `monthly`, or a quoted systemd `OnCalendar=`
expression.

Timer units live in `~/.config/systemd/user/knownstate-report-<report>.{service,timer}`.
Scheduled services run with `--quiet`, so their reports match manual runs.
Notifications are toggled through `TIMER_NOTIFY_ENABLED` and a service drop-in.
The toggle is saved in `config/local.conf`, so the tracked `config/settings.conf`
keeps `TIMER_NOTIFY_ENABLED=false`. Existing `.service` units are never
regenerated.

`knownstate timer` must not run through `sudo`/root. Run it as your normal desktop
user. In headless or broken D-Bus sessions the command fails cleanly before
writing units. A user timer needs an active `systemd` user manager; consider
`loginctl enable-linger` if schedules must survive logout (a manual step; this
toolkit never asks for root).

## Report retention

Reports are bounded by both age and per-type count:

- `REPORT_RETENTION_DAYS=30` is the default age.
- `MAX_REPORTS_*` caps each type (overview 12, health 30, boot 30, network 30,
  storage 12, hardware 12, security 30, packages 12, diagnostics 12,
  maintenance 30, duplicates 6).
- A positive cap keeps the newest N reports of that type.
- `0` disables count pruning for that type; age retention still applies.
- Missing, empty, or invalid values use the built-in defaults.
- `REPORT_RETENTION_DAYS=0` keeps reports written today: the cutoff is today's
  midnight, so a just-written report survives automatic pruning.

Paired `.txt` and `.csv` reports are pruned together. Other report names and
non-report files are never touched. Retention runs automatically after every
saved report and on demand:

```bash
knownstate maintenance clean-reports --auto
```

## Desktop notifications

Desktop notifications are off by default (`TIMER_NOTIFY_ENABLED=false`).
`knownstate timer notify on|off` saves the preference in `config/local.conf`, so
the tracked default never changes. Scheduled runs notify only while enabled;
manual report commands notify only with `--notify`. The first report of a type establishes a baseline, and later
notifications show only new `NOTICE`/`WARN`/`CRITICAL` findings.

`notify-send` is optional. On a headless/SSH session, a missing `notify-send`, or
an unavailable D-Bus session, delivery is skipped with an `INFO` log and the
report exit code is unchanged. Tests use dry-run mode and a temporary state
directory, so they never send real popups.

## Configuration

Portable defaults are tracked in `config/settings.conf`. Put host-specific
overrides in `config/local.conf`, which is ignored by git and loaded immediately
after the tracked defaults:

```bash
# config/local.conf (never committed)
LARGE_FILE_EXCLUDE_PATHS="$HOME/snap/*:$HOME/Desktop/your-image.iso"
ALLOWED_EXTERNAL_PORTS="5353"
BACKUP_MOUNT_DIR="/media/$USER/backup-drive"
```

`ALLOWED_EXTERNAL_PORTS` is empty by default; list any external TCP/UDP ports
you intentionally expose. `BACKUP_MOUNT_DIR` is empty by default, which disables
the unattended external backup runner; set it to the mount point of the backup
drive to enable it. No personal mount UUID is required in tracked files.

Other useful keys include `DISK_WARN_PERCENT`, `TEMP_WARN_C`, `TEMP_CRIT_C`,
`LARGE_FILE_SIZE`, `TEMP_FILE_AGE_DAYS`, `TIMER_INTERVAL_*`, and the
`MAX_REPORTS_*` caps.

## Backups and automation

```bash
knownstate backup inspect
knownstate backup create DESTINATION project --yes
knownstate backup list DESTINATION
knownstate backup verify ARCHIVE
knownstate backup test-restore ARCHIVE
```

`auto_backup.sh` is the unattended external-drive runner. It reads
`BACKUP_MOUNT_DIR` from the settings/local layer and exits with an `INFO` no-op
when it is empty or the drive is not mounted. It never writes to a guessed mount
point.

## Safety boundaries

- Audits do not install packages, change firewall rules, edit system files, or
  kill processes.
- Remediation is limited to the four tiers above and always previews/confirms.
- Reports, snapshots, logs, and backups are runtime artifacts and are gitignored.
- There is no telemetry and no background network service.
- No root credentials are stored or requested for routine checks.

## Development

```bash
python3 lib/findings_engine.py validate-catalog config/diagnostic_catalog.json
./knownstate selftest
bash tests/test_structure.sh
bash scripts/sync_txt_mirror.sh
bash scripts/sync_txt_mirror.sh --check
```

`Knownstate_in_txt/` and `docs/Knownstate_Tree.txt` are generated
plain-text mirrors of tracked sources and the repository tree; keep them in sync at
every checkpoint. A GitHub source tarball or zip download has no `.git` metadata:
the helper then enumerates the extracted files, and the test suites report
`Skipped git mirror drift check (not a Git work tree)` while keeping strict
`--check` enforcement in a real checkout.

## License

MIT. See [LICENSE](LICENSE).
