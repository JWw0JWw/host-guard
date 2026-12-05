# AGENTS.md — SystemMaintenance (`sysmaint`) Engineering Guide

- **Tech Stack:** Python 3 (standard library + '.venv')


## Workflow Rules for All AI Agents
1. **Start of Session:** Always read `PROGRESS.md` and run `git status` before making any edits.
2. **Context Efficiency:** Use `git diff` to inspect recent changes instead of re-reading entire directories unless needed.
3. **Handoff / Checkpoint:** Whenever the user says "checkpoint" or before ending a session, update `PROGRESS.md` with:
   - What was just completed
   - Which files were modified
   - Any active bugs or blockers
   - The exact next step to take

   Then run `bash scripts/sync_txt_mirror.sh` as a mandatory part of every checkpoint or session end, so `SystemMaintenance_in_txt/` and `docs/SystemMaintenance_Tree.txt` stay current. `bash scripts/sync_txt_mirror.sh --check` reports drift without writing.
   
## 1. Project Identity & Core Philosophy
`SystemMaintenance` (`sysmaint`, currently **v0.5.0**) is a personal Linux system-health monitoring, diagnostic, and controlled-remediation toolkit targeting Ubuntu/Debian-based systems (`/home/jw/SystemMaintenance`).

Every change made to this repository must uphold three core principles:
1. **Read-Only Audits by Default:** Audit modules (`health`, `boot`, `network`, `storage`, `security`, `packages`, `maintenance` audit, `diagnostics`, `investigate`, `trends`, `changes`, `overview`) must **never** modify system state, alter permissions, or require interactive `sudo` prompts during routine inspection.
2. **Diagnostic-First Reporting:** A warning is a detection, not an automatic diagnosis. Every non-`PASS` finding must map to a stable `SYSMAINT_*` Finding ID in `config/diagnostic_catalog.json` so SysMaint can dynamically generate exact, context-aware investigation commands.
3. **Strict Tiered Safety for Remediation:** Destructive or system-altering operations must live in explicit action workflows (`maintenance_actions.sh`, `backup.sh`) with preview/dry-run output and explicit user confirmation unless an unattended flag (e.g., `--yes`) is intentionally passed by automation.

---

## 2. Language & Dependency Constraints
- **Allowed Languages:** Bash (`#!/usr/bin/env bash`), Python 3 (`#!/usr/bin/env python3`), and C (only if low-level system performance or binary inspection genuinely requires it). Do **not** introduce Node.js, Go, Rust, Ruby, or Perl.
- **Zero External Python Dependencies:** Python scripts must use the **Python 3 standard library only** (`json`, `os`, `pathlib`, `subprocess`, `hashlib`, `dataclasses`, `csv`, `re`, `argparse`, `shutil`, `datetime`). Do not require `pip` packages or virtual environments.
- **Defensive Bash:** Use `set -o nounset` in all scripts. Quote all variable expansions (`"$var"`). Check external binary availability with `command_exists` (from `lib/common.sh`) and gracefully skip or emit an `INFO` message when optional utilities are absent.

---

## 3. Repository Architecture

```text
/home/jw/SystemMaintenance/
├── sysmaint                          # Main CLI entrypoint and command router
├── config/
│   ├── diagnostic_catalog.json       # Central catalog of SYSMAINT_* IDs, significance, diagnostics & remediation
│   └── settings.conf                 # User-configurable thresholds and retention values
├── lib/
│   ├── common.sh                     # Shared logging, output helpers, and Bash findings API
│   ├── findings_engine.py            # Severity ranking, placeholder substitution, summary & catalog validator
│   ├── baseline_engine.py            # Point-in-time metric snapshots & trend delta engine
│   └── drift_engine.py               # Software (DEB/Snap) & persistence (systemd/cron) drift engine
├── modules/
│   ├── health/health_check.sh        # Disk, inodes, RAM/swap, CPU load, zombies, system/user units, reboot, journal
│   ├── boot/boot_audit.sh            # Boot timing (systemd-analyze), kernel fault signatures, /var/crash
│   ├── network/network_audit.sh      # Default gateway, DNS resolution, interface RX/TX errors
│   ├── storage/
│   │   ├── storage_audit.sh          # Filesystems, read-only mounts, /etc/fstab verification, large/old files
│   │   └── duplicate_scan.py         # Read-only size + SHA-256 duplicate scanner (TXT + CSV reports)
│   ├── security/security_audit.sh    # UID 0 accounts, UFW status, AppArmor, /tmp & /var/tmp perms, sockets
│   ├── packages/package_audit.sh     # dpkg/APT consistency, held packages, DEB/Snap/Flatpak counts
│   ├── diagnostics/diagnostics.sh    # Hardware & OS environment inventory
│   ├── maintenance/
│   │   ├── maintenance_audit.sh      # Reclaimable space & pending update audit
│   │   └── maintenance_actions.sh    # Confirmed cleanup/upgrade actions
│   ├── backup/
│   │   ├── backup.sh                 # Safe cross-filesystem backup creation & SHA-256/gzip/tar verification
│   │   └── auto_backup.sh            # Unattended external SSD backup runner (systemd user timer/path)
│   ├── investigate/investigate.sh    # Multi-stage deep dive by topic or SYSMAINT_* Finding ID
│   ├── overview/overview.sh          # Master orchestrator combining all modules + findings summary + diff
│   └── selftest/selftest.sh          # Toolkit self-audit (files, syntax, catalog cross-ref, pipeline test)
├── scripts/
│   └── sync_txt_mirror.sh            # Checkpoint sync: plain-text mirror + tracked-file repository tree
├── tests/
│   └── test_structure.sh             # Structural, syntax, CLI registration & guard test suite
├── snapshots/                        # JSON baselines (baseline_history.json, software_baseline.json)
├── reports/                          # Timestamped TXT/CSV audit outputs
├── logs/sysmaint.log                 # Runtime execution log
└── SystemMaintenance_in_txt/         # Plain-text mirror of source files for external reference
```

---

## 4. Unified Findings Engine Contract
All audit modules must integrate with `lib/common.sh` and `lib/findings_engine.py`:

1. **Lifecycle in Bash Modules:**
   - Source `$SYSMAINT_ROOT/lib/common.sh` and `$SYSMAINT_ROOT/config/settings.conf`.
   - Call `init_findings "<module_name>"` near the top of the module.
   - Emit findings via:
     ```bash
     record_finding "<SEVERITY>" "<SYSMAINT_FINDING_ID>" "<message>" "<evidence>" "<KEY=VALUE;KEY2=VALUE2>"
     ```
   - Call `finalize_findings` as the final line of the module. (When run standalone, this renders the module summary and diagnostic commands; when run inside `overview.sh` via `SYSMAINT_SHARED_FINDINGS_FILE`, findings aggregate into the master overview.)
2. **Severity Levels:**
   - `PASS` (0), `INFO` (1), `NOTICE` (2), `WARN` (3), `CRITICAL` (4).
   - `ACTIONABLE` is computed automatically by `findings_engine.py` whenever a `NOTICE`, `WARN`, or `CRITICAL` finding references a catalog entry with a `"remediation"` object.
3. **Catalog Registration (`config/diagnostic_catalog.json`):**
   - Every `SYSMAINT_*` string literal used in any `.sh` module **must** exist in `config/diagnostic_catalog.json` (enforced automatically by `sysmaint selftest`).
   - Required JSON keys per finding: `"category"`, `"default_severity"`, `"title"`, `"significance"`, `"diagnostics"` (list of shell command strings; supports `{KEY}` context placeholders). Optional key: `"remediation": {"level": 1|2|3, "command": "...", "description": "..."}`.

---

## 5. Tiered Remediation Safety Model
- **Level 1 (Safe Automatic):** Expired SysMaint reports, temporary staging files owned by SysMaint.
- **Level 2 (Interactive Cleanup):** APT cache (`apt-get clean`), `apt-get autoremove`, journal vacuuming, `systemd-tmpfiles --clean`, duplicate file review. Must preview impact and ask `[y/N]` confirmation.
- **Level 3 (Guided Remediation):** Failed systemd services, firewall/AppArmor changes, package DB errors, mount issues. Print diagnostic/repair commands; **never** auto-execute.
- **Level 4 (Manual Intervention Only):** Hardware/SMART errors, filesystem corruption (`fsck` must **never** be run automatically on mounted filesystems), kernel panics/OOMs, unexpected UID 0 accounts.

---

## 6. Mandatory Verification & Maintenance Workflow
Before considering any task complete, agents **must** run and pass:
1. `sysmaint selftest` (verifies required files, `bash -n`, `py_compile`, JSON catalog schema, cross-module `SYSMAINT_*` ID registration, and synthetic findings rendering).
2. `bash ~/SystemMaintenance/tests/test_structure.sh` (verifies structural assertions, CLI command registration, and non-destructive CLI argument guards).
3. Whenever new files, commands, or maintenance actions are added, update `tests/test_structure.sh` and `modules/selftest/selftest.sh` to cover them.
4. Keep `~/SystemMaintenance/SystemMaintenance_in_txt/` synchronized: the mirror is not on-demand, because `bash scripts/sync_txt_mirror.sh` is a mandatory part of the checkpoint workflow above (and `bash scripts/sync_txt_mirror.sh --check` verifies freshness without writing).

