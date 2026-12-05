# PROGRESS.md — SystemMaintenance (`sysmaint`) Development Status & Roadmap

**Current Version:** `0.5.0`  
**Last Updated:** 2026-12-05  
**Status:** Core Unified Findings Engine, Diagnostic Catalog, Baseline Trends, Drift Tracking, Targeted Investigation, Catalog-Driven Remediation, and Self-Test are operational and passing all checks.

---

## 1. Completed Milestones (v0.1.0 – v0.5.0)

- **Core CLI & Shared Library (`sysmaint`, `lib/common.sh`, `config/settings.conf`):**
  - Unified logging (`logs/sysmaint.log`), standardized output prefixes (`[INFO]`, `[NOTICE]`, `[PASS]`, `[WARN]`, `[CRITICAL]`, `[FAIL]`), and directory initialization (`sysmaint_init`).
- **Unified Findings & Diagnostic Engine (`lib/findings_engine.py`, `config/diagnostic_catalog.json`):**
  - Severity ranking (`CRITICAL` > `WARN` > `NOTICE` > `INFO` > `PASS`) + automatic `[ACTIONABLE]` detection.
  - Dynamic end-of-report `DIAGNOSTIC ACTIONS` generation from active `WARN`/`CRITICAL` findings with `{PLACEHOLDER}` context substitution (e.g., `{UNIT}`).
  - Catalog schema validator (`findings_engine.py validate-catalog`).
- **Audit Modules Integrated with Unified Findings:**
  - `health` (`modules/health/health_check.sh`): Root disk %, root inodes %, RAM/swap pressure, 5-min CPU load vs. core count, defunct zombie processes (`Z`), failed system **and** user systemd units, and `/var/run/reboot-required`. Boot-journal error ownership moved to the boot module to avoid duplicate findings.
  - `boot` (`modules/boot/boot_audit.sh`): `systemd-analyze` boot timing + top 5 slowest units; kernel ring buffer faults categorized into memory/OOM, storage/filesystem, hardware/firmware/driver and unclassified fault signatures; boot-journal errors categorized into mount/filesystem-check, systemd unit-start and uncategorized buckets; cross-boot recurring-signature detection; `/var/crash` artifact detection; failed-unit dedupe against the health module.
  - `network` (`modules/network/network_audit.sh`): Interface summary, default route check, `/etc/resolv.conf` + `getent hosts` DNS check, and `/sys/class/net/*/statistics/{rx,tx}_errors` inspection.
  - `storage` (`modules/storage/storage_audit.sh` & `duplicate_scan.py`): Filesystem overview, read-only block mount detection, `/etc/fstab` vs. active mount verification, large home files, stale Downloads, and SHA-256 duplicate scan summary. Scan root and minimum size come from `DUPLICATE_SCAN_DIR` / `DUPLICATE_MIN_SIZE_MIB` (`--scan-dir`, `--min-size-mib`, both MiB).
  - `security` (`modules/security/security_audit.sh`): UID 0 audit, UFW status, AppArmor kernel status, `/tmp` & `/var/tmp` `1777 root:root` permissions, and listening socket listing.
  - `packages` (`modules/packages/package_audit.sh`): `dpkg --audit`, non-standard `dpkg-query` package states, held packages (`apt-mark showhold`), and DEB/Snap/Flatpak counts.
  - `maintenance` (`maintenance_audit.sh` & `maintenance_actions.sh`): Audits and cleanup for APT cache, `autoremove`, pending upgrades, journal disk usage, stale `/tmp` files, and expired SysMaint reports. Actions read remediation tiers and verification checks from the catalog and run a Detect → Resolve → Verify loop; `AUTO_CLEAN_EXPIRED_REPORTS` is opt-in (default `false`).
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

- [x] **Integrate `modules/diagnostics/diagnostics.sh` with Unified Findings (COMPLETE 2026-12-05):** `diagnostics.sh` calls `init_findings "diagnostics"` / `finalize_findings` and emits `SYSMAINT_DIAG_INVENTORY_OK` (PASS), `SYSMAINT_FIRMWARE_UEFI` or `SYSMAINT_FIRMWARE_BIOS` (INFO) and `SYSMAINT_DIAG_VIRTUALIZED` (INFO, when detected); all are registered in `config/diagnostic_catalog.json`.

### Active Issues Identified in Phase 5 Analysis

1. [x] **Step 1 — overview correctness (COMPLETE 2026-12-05):** `overview.sh` now exports `SYSMAINT_OVERVIEW_MODE=1` for all modules, so `diagnostics.sh` takes the no-report path (no `exec > >(tee …)`) and prints "Output included in the overview report." Verified: one overview run created exactly 1 `overview_*.txt` and 0 new `diagnostics_*.txt`; standalone `sysmaint diagnostics` still writes its own report.
2. [x] **Step 2 — engine unification (COMPLETE 2026-12-05):** `findings_engine.py` gained `render-investigate FINDING_ID [KEY=VALUE …] [--catalog PATH]`; `investigate.sh` now delegates to it (inline catalog reader removed). ACTIONABLE is defined once as a remediation at Level <= 3 (NOTICE/WARN/CRITICAL) and reused for counts, remediation candidates, and diagnostics rendering, which now also shows NOTICE actions in an "OPTIONAL / MAINTENANCE ACTIONS (ACTIONABLE NOTICES)" block tagged `[ACTIONABLE]`. `investigate` now exits 1 for unknown Finding IDs. Verified: selftest 36/36; test_structure 77/77; a real overview run reports `1 Actionable` with exactly 1 rendered actionable item.
3. [x] **Step 3 — contract hardening (COMPLETE 2026-12-05):** `init_findings` loads the findings contract once per process (valid IDs into an associative array via new `list-finding-ids`, declared placeholders via `list-placeholders`); `record_finding` rejects invalid severities and unregistered IDs with a clear `[FAIL]` and exit 2. The catalog declares `placeholder_schema.allowed` (schema_version 1.1) and `validate-catalog` rejects undeclared `{PLACEHOLDER}`s. `sysmaint test` is now a thin alias for `selftest` (`foundation_test` removed). Verified: selftest 41/41; test_structure 78/78; real overview exit 0 with `1 Actionable`.
4. [x] **Step 4 — remediation tiers as data (COMPLETE 2026-12-05):** the catalog now supports `remediation.level` 1–4 with `description`, `command` (Levels 1–3) or `guidance` (Level 4), `requires_confirm`, `dry_run` and `verify`. 15 entries carry remediation (6 backfilled: levels 1–2; 9 added: SERVICE_FAILURE, PACKAGE_DB_ISSUE, FIREWALL_INACTIVE, APPARMOR_DISABLED, TMP_PERMS_WARN, FSTAB_MISSING_MOUNT at Level 3, and DISK_SPACE_CRITICAL, SECURITY_UID0_EXTRA, RO_MOUNT_DETECTED at Level 4). Levels 1–3 render as ACTIONABLE with confirm/dry-run/verify labels; Level 4 renders under "MANUAL / HIGH-RISK GUIDANCE (LEVEL 4, NOT AUTO-EXECUTED)" and never increments ACTIONABLE. `validate-catalog` enforces every field and rejects a Level 4 executable `command`. Verified: selftest 48/48; test_structure 78/78; real overview `2 Actionable` with 2 rendered actionable items; Level 3 and Level 4 `investigate` rendering confirmed.
5. [x] **Step 5 — Detect → Resolve → Verify (COMPLETE 2026-12-05):** `maintenance_actions.sh` now reads `level`, `description`, `command`, `guidance`, `requires_confirm`, `dry_run` and `verify` from the catalog through the new `findings_engine.py get-remediation` command (no JSON parsing in Bash). Each action prints a Detect before-state, enforces the tier gate (Level 4 refused with guidance only; Level 2–3 always confirm after showing the dry-run preview; `--auto` accepted only for Level 1), executes the action, then runs the catalog `verify` check and compares numeric before/after metrics. `clean-reports --auto` is the Level 1 non-interactive path, and `AUTO_CLEAN_EXPIRED_REPORTS=false` (new in `config/settings.conf`) gates the optional overview-time cleanup. The `SYSMAINT_EXPIRED_REPORTS` catalog `verify` check was aligned with the actual deletion set (`*.txt`/`*.csv`, configurable `REPORT_RETENTION_DAYS` exported to the child shell) after diff review. Verified: selftest 54/54; test_structure 81/81; catalog validates (73 entries); an end-to-end `AUTO_CLEAN_EXPIRED_REPORTS=true` overview run removed a synthetic 40-day-old `.txt` report (`Resolved: 1 -> 0`) while preserving a non-report `.md`, with the setting restored to `false`; real `clean-reports --auto` reported 0 expired reports; `clean-cache` showed before-state and preview and left the cache untouched when declined.
6. [x] **Step 6A — Boot, Kernel & Journal Categorization (COMPLETE 2026-12-05):** `boot_audit.sh` now enables `pipefail` and replaces the single generic kernel/journal count with categories: `SYSMAINT_KERNEL_MEMORY_PRESSURE`, `SYSMAINT_KERNEL_STORAGE_ERRORS` (CRITICAL when filesystem corruption signatures appear), `SYSMAINT_KERNEL_HARDWARE_ERRORS`, the unclassified `SYSMAINT_KERNEL_ERRORS`, `SYSMAINT_BOOT_MOUNT_ERRORS`, `SYSMAINT_BOOT_UNIT_FAILURES` and `SYSMAINT_JOURNAL_RECURRING_ERRORS` (current vs. previous boot). Boot-journal unit failures already present in `systemctl --failed` are suppressed so health's `SYSMAINT_SERVICE_FAILURE` is not duplicated, and health's old journal count block was removed. All journal reads filter `-- No entries --` hints and kernel lines are excluded from the generic bucket. Six new catalog entries (79 total) carry full metadata and Level 4 manual guidance. Verified: `validate-catalog` 79 entries; selftest 55/55; test_structure 90/90; standalone `sysmaint boot` exit 0 (kernel PASS, 255 other error lines across 4 signatures, 5 recurring signatures; apport-autoreport start failures deduped while that unit was in the failed list); overview exit 0 with `25 Passed | 6 Notice | 2 Warnings | 2 Actionable` and exactly one journal finding. **Polish/tuning:** parsing simplified with a shared `journal_signatures` helper, `wc -l` counts, and `grep -qxF` unit dedupe; `JOURNAL_WARN_DISTINCT_SIGNATURES=8` added to `config/settings.conf`, so 4 distinct benign signatures now record `SYSMAINT_JOURNAL_ERRORS` as NOTICE (259 lines / 4 signatures) while WARN is reserved for >=8 distinct signatures. Re-verified after tuning: validate-catalog 79; selftest 55/55; test_structure 91/91; boot exit 0. A later boot run (after apport-autoreport recovered to inactive/success) correctly reported that unit as a transient boot-start WARN instead of deduping it.
7. [x] **Step 6B — diagnostics integration & config/pipefail hygiene (COMPLETE 2026-12-05):** `diagnostics.sh` now calls `init_findings "diagnostics"`/`finalize_findings`, emits inventory PASS plus firmware and virtualization INFO findings, and four new catalog IDs were registered (83 total). `BOOT_WARN_SECONDS=60` and `DUPLICATE_SCAN_DIR` / `DUPLICATE_MIN_SIZE_MIB=1` are now real settings; `duplicate_scan.py` accepts `--scan-dir`/`--min-size-mib`, and `sysmaint duplicates` sources `settings.conf` and passes both explicitly (explicit CLI flags still win). End-to-end probe with a temporary directory of two identical 2 MiB files: 1 duplicate group (2.00 MiB recoverable) at minimum size 1 MiB, 0 groups at 3 MiB, and `settings.conf` restored afterwards. `set -o pipefail` is enabled in every audit module plus `overview.sh` and `selftest.sh`, with `|| true` on head-terminated pipelines. Verified: validate-catalog 83; selftest 68/68; test_structure 101/101; diagnostics standalone exit 0 with `1 Passed | 1 Info`; overview exit 0 counting the diagnostics findings (27 Passed | 1 Info | 7 Notice | 1 Warning | 1 Actionable).
8. (closed) `set -o pipefail` hygiene is complete for all audit modules.

### Exact Next Step

Begin **Phase 7 — Network & Security Posture Expansion** (await explicit approval): correlate listening sockets with owning processes and flag unexpected external listeners (`SYSMAINT_NET_EXPOSED_PORT`), then add security-update availability, `sudo` group drift, world-writable sensitive paths, and critical-config checksum drift to `security_audit.sh`.

---

## 3. Prioritized Roadmap (Next Development Phases)

### Phase 5 — Action Verification Loop (`Detect -> Resolve -> Verify`) — COMPLETE 2026-12-05
- All cleanup actions (`clean-cache`, `autoremove`, `journal-clean`, `temp-clean`, `clean-reports`, `upgrade`) run Detect → Resolve → Verify using catalog tiers, dry-run previews, confirmation gates and `verify` checks.
- Level 1 report retention cleanup is available via `sysmaint maintenance clean-reports --auto`; `AUTO_CLEAN_EXPIRED_REPORTS=true` additionally runs it at the end of `sysmaint overview` (default `false`, so audits stay read-only).

### Phase 6 — Boot, Kernel & Journal Error Categorization — COMPLETE 2026-12-05
- Kernel faults are grouped into memory/OOM, storage/filesystem, hardware/firmware/driver and unclassified signatures; boot-journal errors into mount/filesystem-check, unit-start and uncategorized buckets with failed-unit dedupe.
- Cross-boot recurrence is detected by comparing normalized error-priority signatures with `journalctl -b -1 -p 3` when a previous boot is available.

### Phase 7 — Network & Security Posture Expansion
- **Network (`modules/network/network_audit.sh`):** Correlate listening sockets (`ss -tulnp`) with owning process names and classify exposure (`127.0.0.1` / `[::1]` localhost-only vs. `0.0.0.0` / `::` externally bound). Flag unexpected external listeners (`SYSMAINT_NET_EXPOSED_PORT`).
- **Security (`modules/security/security_audit.sh`):** Add checks for available security updates (`apt-get -s upgrade` matching `-security`), `sudo` group membership drift, world-writable files in sensitive paths, and baseline checksum drift for critical system files (`/etc/fstab`, `/etc/ufw/ufw.conf`, `/etc/ssh/sshd_config`).

### Phase 8 — Backup Restore Verification & Duplicate Tiered Classification
- Add `sysmaint backup test-restore ARCHIVE` to `modules/backup/backup.sh` that safely extracts an archive into an isolated `/tmp` staging directory, verifies file readability and structure, and cleans up the temporary directory automatically.
- Enhance `modules/storage/duplicate_scan.py` to classify duplicate groups (e.g., identical filenames in Downloads vs. cross-directory duplicates) and provide an interactive Level 2 review/cleanup mode.

### Phase 9 — Hardware Health & Thermal Audits (LOW PRIORITY / DEFERRED)
- **User Directive:** Keep hardware & thermal audits (`smartctl` drive attributes/wear, `lm-sensors` CPU/GPU temperatures, thermal throttling logs) at the **bottom** of the priority queue. The host already has an active live system monitor visible on desktop; prioritize software diagnostics, log intelligence, security drift, and remediation verification first.
