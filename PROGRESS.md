# PROGRESS.md — SystemMaintenance (`sysmaint`) Development Status & Roadmap

**Current Version:** `0.5.0`  
**Last Updated:** 2026-12-05  
**Status:** Core Unified Findings Engine, Diagnostic Catalog, Baseline Trends, Drift Tracking, Targeted Investigation, and Self-Test are operational and passing all checks.

---

## 1. Completed Milestones (v0.1.0 – v0.5.0)

- **Core CLI & Shared Library (`sysmaint`, `lib/common.sh`, `config/settings.conf`):**
  - Unified logging (`logs/sysmaint.log`), standardized output prefixes (`[INFO]`, `[NOTICE]`, `[PASS]`, `[WARN]`, `[CRITICAL]`, `[FAIL]`), and directory initialization (`sysmaint_init`).
- **Unified Findings & Diagnostic Engine (`lib/findings_engine.py`, `config/diagnostic_catalog.json`):**
  - Severity ranking (`CRITICAL` > `WARN` > `NOTICE` > `INFO` > `PASS`) + automatic `[ACTIONABLE]` detection.
  - Dynamic end-of-report `DIAGNOSTIC ACTIONS` generation from active `WARN`/`CRITICAL` findings with `{PLACEHOLDER}` context substitution (e.g., `{UNIT}`).
  - Catalog schema validator (`findings_engine.py validate-catalog`).
- **Audit Modules Integrated with Unified Findings:**
  - `health` (`modules/health/health_check.sh`): Root disk %, root inodes %, RAM/swap pressure, 5-min CPU load vs. core count, defunct zombie processes (`Z`), failed system **and** user systemd units, `/var/run/reboot-required`, and boot journal error count.
  - `boot` (`modules/boot/boot_audit.sh`): `systemd-analyze` boot timing + top 5 slowest units, kernel ring buffer fault signatures (`oom-kill`, `segfault`, `Call Trace`, `BUG:`, `MCE`, `I/O error`, `EXT4-fs error`), and `/var/crash` artifact detection.
  - `network` (`modules/network/network_audit.sh`): Interface summary, default route check, `/etc/resolv.conf` + `getent hosts` DNS check, and `/sys/class/net/*/statistics/{rx,tx}_errors` inspection.
  - `storage` (`modules/storage/storage_audit.sh` & `duplicate_scan.py`): Filesystem overview, read-only block mount detection, `/etc/fstab` vs. active mount verification, large home files, stale Downloads, and SHA-256 duplicate scan summary.
  - `security` (`modules/security/security_audit.sh`): UID 0 audit, UFW status, AppArmor kernel status, `/tmp` & `/var/tmp` `1777 root:root` permissions, and listening socket listing.
  - `packages` (`modules/packages/package_audit.sh`): `dpkg --audit`, non-standard `dpkg-query` package states, held packages (`apt-mark showhold`), and DEB/Snap/Flatpak counts.
  - `maintenance` (`maintenance_audit.sh` & `maintenance_actions.sh`): Audits and interactive cleanup for APT cache, `autoremove`, pending upgrades, journal disk usage, stale `/tmp` files, and expired SysMaint reports.
- **Historical Baseline & Drift Engines:**
  - `trends` (`lib/baseline_engine.py`): Saves rolling 50-snapshot history in `snapshots/baseline_history.json` and alerts on disk usage jumps (`>= +5%`), journal growth (`>= +100 MB`), and newly failed units.
  - `changes` (`lib/drift_engine.py`): Tracks DEB versions, Snap revisions, enabled system/user systemd units, and cron digests in `snapshots/software_baseline.json`.
- **Targeted Investigation & Backup Automation:**
  - `investigate` (`modules/investigate/investigate.sh`): Multi-stage read-only diagnostics by domain topic (`storage`, `services`, `boot`, `network`, `resources`, `security`) or directly by `SYSMAINT_*` Finding ID.
  - `backup` (`backup.sh`, `auto_backup.sh`): Cross-filesystem `tar.gz` creation with `gzip -t`, `tar -tzf`, `.sha256` sidecars, `--yes` flag for systemd user timer/path automation (`sysmaint-backup.path`, `sysmaint-backup.timer`).
- **Self-Test & Structural Suite (`selftest.sh`, `tests/test_structure.sh`):**
  - Verifies required files, executable bits, `bash -n`, `py_compile`, JSON catalog validity, cross-module `SYSMAINT_*` ID coverage, and findings pipeline rendering.

---

## 2. Known Minor Bugs & Immediate Cleanup Queue

### Step 0 — Housekeeping & Foundations (COMPLETE 2026-12-05)

- [x] **`sysmaint` `selftest` argument forwarding:** Fixed `"{@:2}"` → `"${@:2}"`.
- [x] **Help text command name mismatch:** Help now advertises `sysmaint changes` (the registered command).
- [x] **Unused directory `modules/changes/`:** Removed (drift logic lives in `lib/drift_engine.py`).
- [x] **Standardized root resolution:** All 12 modules now derive `SYSMAINT_ROOT` from `${BASH_SOURCE[0]}` (`SCRIPT_DIR/../..`), matching `diagnostics.sh` and `backup.sh`. `sysmaint` itself still hardcodes `$HOME/SystemMaintenance` as the installed entrypoint, and `lib/common.sh` keeps that as the `${SYSMAINT_ROOT:-…}` fallback.
- [x] **Runtime artifacts untracked:** Added `reports/`, `snapshots/`, `logs/`, `backups/` to `.gitignore`; `git rm -r --cached reports snapshots` removed them from the index (files remain on disk).
- [x] **Verified:** `./sysmaint selftest` → 31/31 passed; `tests/test_structure.sh` → 75/75 passed.

### Still Open

- [ ] **Integrate `modules/diagnostics/diagnostics.sh` with Unified Findings:** `diagnostics.sh` still prints hardware/OS inventory without calling `init_findings` / `record_finding` / `finalize_findings`. Add lightweight `PASS`/`INFO` findings (e.g., `SYSMAINT_DIAG_INVENTORY_OK`, `SYSMAINT_FIRMWARE_UEFI` / `SYSMAINT_FIRMWARE_BIOS`) and register them in `config/diagnostic_catalog.json`.

### Active Issues Identified in Phase 5 Analysis

1. [x] **Step 1 — overview correctness (COMPLETE 2026-12-05):** `overview.sh` now exports `SYSMAINT_OVERVIEW_MODE=1` for all modules, so `diagnostics.sh` takes the no-report path (no `exec > >(tee …)`) and prints "Output included in the overview report." Verified: one overview run created exactly 1 `overview_*.txt` and 0 new `diagnostics_*.txt`; standalone `sysmaint diagnostics` still writes its own report.
2. [x] **Step 2 — engine unification (COMPLETE 2026-12-05):** `findings_engine.py` gained `render-investigate FINDING_ID [KEY=VALUE …] [--catalog PATH]`; `investigate.sh` now delegates to it (inline catalog reader removed). ACTIONABLE is defined once as a remediation at Level <= 3 (NOTICE/WARN/CRITICAL) and reused for counts, remediation candidates, and diagnostics rendering, which now also shows NOTICE actions in an "OPTIONAL / MAINTENANCE ACTIONS (ACTIONABLE NOTICES)" block tagged `[ACTIONABLE]`. `investigate` now exits 1 for unknown Finding IDs. Verified: selftest 36/36; test_structure 77/77; a real overview run reports `1 Actionable` with exactly 1 rendered actionable item.
3. [x] **Step 3 — contract hardening (COMPLETE 2026-12-05):** `init_findings` loads the findings contract once per process (valid IDs into an associative array via new `list-finding-ids`, declared placeholders via `list-placeholders`); `record_finding` rejects invalid severities and unregistered IDs with a clear `[FAIL]` and exit 2. The catalog declares `placeholder_schema.allowed` (schema_version 1.1) and `validate-catalog` rejects undeclared `{PLACEHOLDER}`s. `sysmaint test` is now a thin alias for `selftest` (`foundation_test` removed). Verified: selftest 41/41; test_structure 78/78; real overview exit 0 with `1 Actionable`.
4. [x] **Step 4 — remediation tiers as data (COMPLETE 2026-12-05):** the catalog now supports `remediation.level` 1–4 with `description`, `command` (Levels 1–3) or `guidance` (Level 4), `requires_confirm`, `dry_run` and `verify`. 15 entries carry remediation (6 backfilled: levels 1–2; 9 added: SERVICE_FAILURE, PACKAGE_DB_ISSUE, FIREWALL_INACTIVE, APPARMOR_DISABLED, TMP_PERMS_WARN, FSTAB_MISSING_MOUNT at Level 3, and DISK_SPACE_CRITICAL, SECURITY_UID0_EXTRA, RO_MOUNT_DETECTED at Level 4). Levels 1–3 render as ACTIONABLE with confirm/dry-run/verify labels; Level 4 renders under "MANUAL / HIGH-RISK GUIDANCE (LEVEL 4, NOT AUTO-EXECUTED)" and never increments ACTIONABLE. `validate-catalog` enforces every field and rejects a Level 4 executable `command`. Verified: selftest 48/48; test_structure 78/78; real overview `2 Actionable` with 2 rendered actionable items; Level 3 and Level 4 `investigate` rendering confirmed.
5. `BOOT_WARN_SECONDS` is missing from `config/settings.conf` (silent default 60); `DUPLICATE_SCAN_DIR` / `DUPLICATE_MIN_SIZE` are unused (`duplicate_scan.py` hardcodes `$HOME` and `--min-size-mib 1`).
6. `set -o pipefail` exists only in `backup.sh`; other pipe-heavy audit modules can mask failures.

### Exact Next Step

Begin **Step 5 — the Detect → Resolve → Verify loop**: upgrade `modules/maintenance/maintenance_actions.sh` so `clean-cache`, `autoremove`, `journal-clean`, `temp-clean` and `clean-reports` record before/after values, log what was recovered, and run the catalog `verify` check afterwards to confirm the finding is resolved.

---

## 3. Prioritized Roadmap (Next Development Phases)

### Phase 5 — Action Verification Loop (`Detect -> Resolve -> Verify`)
- Upgrade `modules/maintenance/maintenance_actions.sh` so every cleanup action (`clean-cache`, `autoremove`, `journal-clean`, `temp-clean`, `clean-reports`) measures **before vs. after** values, logs space/items recovered, and re-runs the corresponding audit check to confirm the finding is resolved.
- Add optional Level 1 automatic report retention cleanup (`clean_old_reports --auto`) during `sysmaint overview` (configurable via `AUTO_CLEAN_EXPIRED_REPORTS=true|false` in `config/settings.conf`).

### Phase 6 — Boot, Kernel & Journal Error Categorization
- Upgrade `modules/boot/boot_audit.sh` and `modules/health/health_check.sh` to group and classify recurring `journalctl -p 3 -b` errors into categories (**Storage**, **Memory/OOM**, **Hardware/MCE**, **Graphics/GPU**, **Networking**, **Services**, **ACPI/Firmware**) instead of reporting only a raw line count.
- Add previous-boot error inspection (`journalctl -b -1 -p err`) when persistent journal logs are available.

### Phase 7 — Network & Security Posture Expansion
- **Network (`modules/network/network_audit.sh`):** Correlate listening sockets (`ss -tulnp`) with owning process names and classify exposure (`127.0.0.1` / `[::1]` localhost-only vs. `0.0.0.0` / `::` externally bound). Flag unexpected external listeners (`SYSMAINT_NET_EXPOSED_PORT`).
- **Security (`modules/security/security_audit.sh`):** Add checks for available security updates (`apt-get -s upgrade` matching `-security`), `sudo` group membership drift, world-writable files in sensitive paths, and baseline checksum drift for critical system files (`/etc/fstab`, `/etc/ufw/ufw.conf`, `/etc/ssh/sshd_config`).

### Phase 8 — Backup Restore Verification & Duplicate Tiered Classification
- Add `sysmaint backup test-restore ARCHIVE` to `modules/backup/backup.sh` that safely extracts an archive into an isolated `/tmp` staging directory, verifies file readability and structure, and cleans up the temporary directory automatically.
- Enhance `modules/storage/duplicate_scan.py` to classify duplicate groups (e.g., identical filenames in Downloads vs. cross-directory duplicates) and provide an interactive Level 2 review/cleanup mode.

### Phase 9 — Hardware Health & Thermal Audits (LOW PRIORITY / DEFERRED)
- **User Directive:** Keep hardware & thermal audits (`smartctl` drive attributes/wear, `lm-sensors` CPU/GPU temperatures, thermal throttling logs) at the **bottom** of the priority queue. The host already has an active live system monitor visible on desktop; prioritize software diagnostics, log intelligence, security drift, and remediation verification first.
