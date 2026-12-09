#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Structural Test Suite
# File: tests/test_structure.sh
# Version: 0.7.0
# ============================================================

set -o nounset
set -o pipefail

ROOT="$(
    cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd
)"

PASS=0
FAIL=0

# True only when ROOT is itself the work-tree top level. A source extract
# nested inside an unrelated repository answers `--is-inside-work-tree` but is
# not that repository, and its empty `git ls-files` would prune every mirror.
is_work_tree() {
    local toplevel

    toplevel=$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null) || return 1
    [[ -n "$toplevel" ]] || return 1
    [[ "$toplevel" == "$(cd -- "$ROOT" && pwd -P)" ]]
}

pass() {
    printf '[PASS] %s\n' "$1"
    ((PASS += 1))
}

fail() {
    printf '[FAIL] %s\n' "$1"
    ((FAIL += 1))
}

check_file() {
    if [[ -f "$1" ]]; then
        pass "File exists: ${1#"$ROOT"/}"
    else
        fail "Missing file: ${1#"$ROOT"/}"
    fi
}

check_executable() {
    if [[ -x "$1" ]]; then
        pass "Executable: ${1#"$ROOT"/}"
    else
        fail "Not executable: ${1#"$ROOT"/}"
    fi
}

check_syntax() {
    if bash -n "$1" 2>/dev/null; then
        pass "Bash syntax: ${1#"$ROOT"/}"
    else
        fail "Bash syntax error: ${1#"$ROOT"/}"
    fi
}

check_py_syntax() {
    if python3 -m py_compile "$1" 2>/dev/null; then
        pass "Python syntax: ${1#"$ROOT"/}"
    else
        fail "Python syntax error: ${1#"$ROOT"/}"
    fi
}

check_command() {
    local command="$1"

    if grep -qE "^[[:space:]]*${command}\\)" "$ROOT/knownstate"; then
        pass "Main command registered: $command"
    else
        fail "Main command missing: $command"
    fi
}

check_action() {
    local action="$1"

    if grep -qE "^[[:space:]]*${action}\\)" \
        "$ROOT/modules/maintenance/maintenance_actions.sh"
    then
        pass "Maintenance action registered: $action"
    else
        fail "Maintenance action missing: $action"
    fi
}

printf '\nKNOWNSTATE STRUCTURAL TESTS v0.7.0\n'
printf '%s\n' "============================================================"

# Required files.
check_file "$ROOT/knownstate"
check_file "$ROOT/lib/common.sh"
check_file "$ROOT/lib/findings_engine.py"
check_file "$ROOT/lib/baseline_engine.py"
check_file "$ROOT/lib/drift_engine.py"
check_file "$ROOT/config/settings.conf"
check_file "$ROOT/config/diagnostic_catalog.json"
check_file "$ROOT/modules/health/health_check.sh"
check_file "$ROOT/modules/boot/boot_audit.sh"
check_file "$ROOT/modules/network/network_audit.sh"
check_file "$ROOT/modules/storage/storage_audit.sh"
check_file "$ROOT/modules/storage/duplicate_scan.py"
check_file "$ROOT/modules/diagnostics/diagnostics.sh"
check_file "$ROOT/modules/doctor/doctor.sh"
check_syntax "$ROOT/modules/doctor/doctor.sh"
check_file "$ROOT/modules/packages/package_audit.sh"
check_file "$ROOT/modules/security/security_audit.sh"
check_file "$ROOT/modules/hardware/hardware_audit.sh"
check_file "$ROOT/modules/backup/backup.sh"
check_file "$ROOT/modules/backup/auto_backup.sh"
check_file "$ROOT/modules/maintenance/maintenance_audit.sh"
check_file "$ROOT/modules/maintenance/maintenance_actions.sh"
check_file "$ROOT/modules/investigate/investigate.sh"
check_file "$ROOT/modules/overview/overview.sh"
check_file "$ROOT/modules/selftest/selftest.sh"
check_file "$ROOT/tests/test_structure.sh"

# Executable permissions.
check_executable "$ROOT/knownstate"
check_executable "$ROOT/tests/test_structure.sh"

# Bash syntax across all scripts.
while IFS= read -r sh_file; do
    check_syntax "$sh_file"
done < <(find "$ROOT" -maxdepth 3 \( -name '*.sh' -o -name 'knownstate' \) -type f | sort)

# Python syntax across all Python modules.
while IFS= read -r py_file; do
    check_py_syntax "$py_file"
done < <(find "$ROOT" -maxdepth 3 -name '*.py' -type f | sort)

# Main command registration.
for command in test selftest health boot network storage hardware duplicates backup security packages diagnostics maintenance overview trends investigate changes log; do
    check_command "$command"
done

# knownstate test must be a thin alias for selftest.
if awk '/^[[:space:]]*test\)/,/;;/' "$ROOT/knownstate" | grep -q 'modules/selftest/selftest.sh'; then
    pass "knownstate test aliases selftest"
else
    fail "knownstate test does not alias selftest"
fi

# Version output must match the current release.
version_output=$(bash "$ROOT/knownstate" --version 2>/dev/null || true)

if [[ "$version_output" == "Knownstate version 0.7.0" ]]; then
    pass "knownstate --version reports 0.7.0"
else
    fail "knownstate --version does not report 0.7.0"
fi

# Maintenance action registration.
for action in clean-cache autoremove journal-clean temp-clean clean-reports update-index upgrade; do
    check_action "$action"
done

# Unified findings engine investigation rendering.
if python3 "$ROOT/lib/findings_engine.py" render-investigate KNOWNSTATE_APT_CACHE_LARGE >/dev/null 2>&1; then
    pass "Findings engine render-investigate supports catalog lookups"
else
    fail "Findings engine render-investigate catalog lookup"
fi

if python3 "$ROOT/lib/findings_engine.py" render-investigate KNOWNSTATE_NOT_A_REAL_ID >/dev/null 2>&1; then
    fail "Findings engine render-investigate accepts unknown Finding ID"
else
    pass "Findings engine render-investigate rejects unknown Finding ID"
fi

# Diagnostic catalog validation.
if python3 "$ROOT/lib/findings_engine.py" validate-catalog "$ROOT/config/diagnostic_catalog.json" >/dev/null 2>&1; then
    pass "Diagnostic catalog validated"
else
    fail "Diagnostic catalog validation failed"
fi

# Verify non-destructive help and argument rejection guards.
if bash "$ROOT/modules/maintenance/maintenance_actions.sh" clean-cache --help >/dev/null 2>&1; then
    fail "Extra action arguments rejected safely"
else
    pass "Extra action arguments rejected safely"
fi

if bash "$ROOT/modules/maintenance/maintenance_actions.sh" clean-reports --bogus >/dev/null 2>&1; then
    fail "Unknown clean-reports option rejected"
else
    pass "Unknown clean-reports option rejected"
fi

# Opt-in Level 1 automation must stay disabled by default.
if grep -q '^AUTO_CLEAN_EXPIRED_REPORTS=false$' "$ROOT/config/settings.conf"; then
    pass "AUTO_CLEAN_EXPIRED_REPORTS defaults to false"
else
    fail "AUTO_CLEAN_EXPIRED_REPORTS default is not false"
fi

# Maintenance actions must read tier/verify metadata from the catalog engine.
if python3 "$ROOT/lib/findings_engine.py" get-remediation KNOWNSTATE_EXPIRED_REPORTS >/dev/null 2>&1; then
    pass "Findings engine exposes catalog remediation metadata"
else
    fail "Findings engine get-remediation unavailable"
fi

# Boot audit categorization guards.
if grep -q '^set -o pipefail$' "$ROOT/modules/boot/boot_audit.sh"; then
    pass "Boot audit enables pipefail"
else
    fail "Boot audit does not enable pipefail"
fi

if grep -q "grep -v '\^-- '" "$ROOT/modules/boot/boot_audit.sh"; then
    pass "Boot audit ignores journalctl -- No entries -- hints"
else
    fail "Boot audit does not filter journalctl hint lines"
fi

if grep -q 'KNOWNSTATE_JOURNAL_ERRORS' "$ROOT/modules/health/health_check.sh"; then
    fail "Health module duplicates boot journal categorization"
else
    pass "Health module leaves journal categorization to boot audit"
fi

if grep -q 'DUPLICATE_SCAN_DIR' "$ROOT/knownstate" \
    && grep -q 'DUPLICATE_MIN_SIZE_MIB' "$ROOT/knownstate"; then
    pass "Duplicate scan CLI honors DUPLICATE_* settings"
else
    fail "Duplicate scan CLI ignores DUPLICATE_* settings"
fi

if grep -q '^JOURNAL_WARN_DISTINCT_SIGNATURES=8$' "$ROOT/config/settings.conf" \
    && grep -q 'JOURNAL_WARN_DISTINCT_SIGNATURES' "$ROOT/modules/boot/boot_audit.sh"; then
    pass "Journal WARN threshold is configurable and used by boot audit"
else
    fail "Journal WARN threshold is not wired through settings"
fi

if grep -q '^IGNORED_BOOT_UNITS=' "$ROOT/config/settings.conf" \
    && grep -q 'IGNORED_BOOT_UNITS' "$ROOT/modules/boot/boot_audit.sh"; then
    pass "Ignored boot units are configurable and applied by boot audit"
else
    fail "Ignored boot units are not wired through settings"
fi

if grep -q '^IGNORED_JOURNAL_REGEX=' "$ROOT/config/settings.conf" \
    && grep -q 'IGNORED_JOURNAL_REGEX' "$ROOT/modules/boot/boot_audit.sh"; then
    pass "Ignored journal noise is configurable and applied by boot audit"
else
    fail "Ignored journal noise is not wired through settings"
fi

if grep -q 'LC_ALL=C sort -u' "$ROOT/modules/boot/boot_audit.sh"; then
    pass "Boot journal signatures sort under LC_ALL=C for comm"
else
    fail "Boot journal signatures do not force LC_ALL=C sorting"
fi

if grep -q 'IGNORED_JOURNAL_REGEX' "$ROOT/modules/investigate/investigate.sh" \
    && grep -q -- '-o cat' "$ROOT/modules/investigate/investigate.sh"; then
    pass "Investigate filters journal noise and groups message signatures"
else
    fail "Investigate ignores the journal noise filter"
fi

updates_severity=$(python3 - "$ROOT/config/diagnostic_catalog.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    catalog = json.load(handle)

print(
    catalog.get("findings", {})
    .get("KNOWNSTATE_UPDATES_AVAILABLE", {})
    .get("default_severity", "")
)
PY
)

if grep -q 'record_finding "INFO" "KNOWNSTATE_UPDATES_AVAILABLE"' \
    "$ROOT/modules/maintenance/maintenance_audit.sh" \
    && [[ "$updates_severity" == "INFO" ]]; then
    pass "Pending package upgrades are INFO, not a priority finding"
else
    fail "Pending package upgrades are not wired as INFO"
fi

if grep -q '^LARGE_FILE_EXCLUDE_PATHS=' "$ROOT/config/settings.conf" \
    && grep -q 'LARGE_FILE_EXCLUDE_PATHS' "$ROOT/modules/storage/storage_audit.sh"; then
    pass "Large-file exclusions are configurable and applied by storage audit"
else
    fail "Large-file exclusions are not wired through settings"
fi

if grep -q 'init_findings "diagnostics"' "$ROOT/modules/diagnostics/diagnostics.sh" \
    && grep -q '^finalize_findings$' "$ROOT/modules/diagnostics/diagnostics.sh"; then
    pass "Diagnostics module participates in the unified findings engine"
else
    fail "Diagnostics module is not wired into the findings engine"
fi

for module in diagnostics health boot network storage security packages maintenance; do
    script="$ROOT/modules/$module"
    if [[ "$module" == "maintenance" ]]; then
        script="$script/maintenance_audit.sh"
    elif [[ "$module" == "storage" ]]; then
        script="$script/storage_audit.sh"
    elif [[ "$module" == "packages" ]]; then
        script="$script/package_audit.sh"
    elif [[ "$module" != "diagnostics" ]]; then
        script="$script/${module}_audit.sh"
        if [[ "$module" == "health" ]]; then
            script="$ROOT/modules/health/health_check.sh"
        fi
    else
        script="$script/diagnostics.sh"
    fi

    if grep -q '^set -o pipefail$' "$script"; then
        pass "$module audit enables pipefail"
    else
        fail "$module audit does not enable pipefail"
    fi
done

if grep -q '^ALLOWED_EXTERNAL_PORTS=' "$ROOT/config/settings.conf" \
    && grep -q 'check_listening_exposure' "$ROOT/modules/network/network_audit.sh"; then
    pass "Network audit uses the external-port allowlist"
else
    fail "Network audit does not use the external-port allowlist"
fi

if grep -q 'check_security_updates' "$ROOT/modules/security/security_audit.sh" \
    && grep -q 'security-drift' "$ROOT/lib/drift_engine.py"; then
    pass "Security audit is wired to updates and drift checks"
else
    fail "Security audit is not wired to Phase 7 checks"
fi

if grep -q 'check_world_writable_paths' "$ROOT/modules/security/security_audit.sh" \
    && grep -q -- '-xdev' "$ROOT/modules/security/security_audit.sh" \
    && grep -q -- '-maxdepth' "$ROOT/modules/security/security_audit.sh"; then
    pass "Security audit scans world-writable paths with bounded find"
else
    fail "Security audit misses the bounded world-writable scan"
fi

if grep -q -- '! -type l' "$ROOT/modules/security/security_audit.sh" \
    && grep -q -- '-perm -1000' "$ROOT/modules/security/security_audit.sh"; then
    pass "World-writable scan skips symlinks and sticky directories"
else
    fail "World-writable scan misses symlink or sticky-directory exclusions"
fi

for finding in KNOWNSTATE_KERNEL_MEMORY_PRESSURE KNOWNSTATE_KERNEL_STORAGE_ERRORS \
    KNOWNSTATE_KERNEL_HARDWARE_ERRORS KNOWNSTATE_BOOT_MOUNT_ERRORS \
    KNOWNSTATE_BOOT_UNIT_FAILURES KNOWNSTATE_JOURNAL_RECURRING_ERRORS \
    KNOWNSTATE_NET_EXPOSED_PORT KNOWNSTATE_NET_NO_EXPOSED_PORTS \
    KNOWNSTATE_SECURITY_UPDATES_PENDING KNOWNSTATE_SECURITY_UPDATES_NONE \
    KNOWNSTATE_SECURITY_GROUPS_BASELINE KNOWNSTATE_SECURITY_GROUPS_OK \
    KNOWNSTATE_SECURITY_GROUP_DRIFT     KNOWNSTATE_SECURITY_CONFIG_BASELINE \
    KNOWNSTATE_SECURITY_CONFIG_OK KNOWNSTATE_SECURITY_CONFIG_DRIFT \
    KNOWNSTATE_SECURITY_WORLD_WRITABLE_OK KNOWNSTATE_SECURITY_WORLD_WRITABLE \
    KNOWNSTATE_THERMAL_OK KNOWNSTATE_THERMAL_HIGH KNOWNSTATE_THERMAL_CRITICAL \
    KNOWNSTATE_THERMAL_UNAVAILABLE KNOWNSTATE_THERMAL_THROTTLE_NONE \
    KNOWNSTATE_THERMAL_THROTTLE KNOWNSTATE_SMART_HEALTH_OK \
    KNOWNSTATE_SMART_HEALTH_FAIL KNOWNSTATE_SMART_UNAVAILABLE; do
    if grep -q "\"$finding\"" "$ROOT/config/diagnostic_catalog.json"; then
        pass "Catalog registers $finding"
    else
        fail "Catalog missing $finding"
    fi
done

if bash "$ROOT/modules/diagnostics/diagnostics.sh" --help >/dev/null 2>&1; then
    pass "Diagnostics help executes"
else
    fail "Diagnostics help execution"
fi

if bash "$ROOT/modules/investigate/investigate.sh" --help >/dev/null 2>&1; then
    pass "Investigate help executes"
else
    fail "Investigate help execution"
fi

if bash "$ROOT/modules/backup/backup.sh" verify "$ROOT/nonexistent-backup.tar.gz" >/dev/null 2>&1; then
    fail "Backup verification rejects missing archive"
else
    pass "Backup verification rejects missing archive"
fi

if grep -q 'test-restore' "$ROOT/modules/backup/backup.sh" \
    && grep -q 'mktemp -d' "$ROOT/modules/backup/backup.sh" \
    && grep -q 'STAGING_DIR' "$ROOT/modules/backup/backup.sh"; then
    pass "Backup test-restore stages extraction and cleans up"
else
    fail "Backup test-restore staging or cleanup missing"
fi

if bash "$ROOT/modules/backup/backup.sh" test-restore "$ROOT/nonexistent-backup.tar.gz" >/dev/null 2>&1; then
    fail "Backup test-restore accepts a missing archive"
else
    pass "Backup test-restore rejects a missing archive"
fi

if grep -q 'test-restore ARCHIVE' "$ROOT/knownstate" \
    && grep -q 'test-restore ARCHIVE' "$ROOT/modules/backup/backup.sh"; then
    pass "CLI help documents backup test-restore"
else
    fail "CLI help does not document backup test-restore"
fi

if grep -q 'classify_tier' "$ROOT/modules/storage/duplicate_scan.py" \
    && grep -q 'deletion_plan' "$ROOT/modules/storage/duplicate_scan.py" \
    && grep -q -- '--clean' "$ROOT/modules/storage/duplicate_scan.py"; then
    pass "Duplicate scanner classifies tiers with a last-copy cleanup guard"
else
    fail "Duplicate scanner lacks tier classification or cleanup guard"
fi

if grep -q 'Tier 3' "$ROOT/modules/storage/storage_audit.sh"; then
    pass "Storage audit summarizes the duplicate tier breakdown"
else
    fail "Storage audit misses the duplicate tier breakdown"
fi

if grep -q '^TEMP_WARN_C=80$' "$ROOT/config/settings.conf" \
    && grep -q '^TEMP_CRIT_C=95$' "$ROOT/config/settings.conf" \
    && grep -q 'TEMP_WARN_C' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'TEMP_CRIT_C' "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "Thermal thresholds are configurable and used by hardware audit"
else
    fail "Thermal thresholds are not wired through settings"
fi

if grep -q 'command_exists sensors' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'thermal_zone_readings' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q '/sys/class/thermal' "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "Hardware audit reads sensors with a sysfs thermal fallback"
else
    fail "Hardware audit misses the sensors or sysfs fallback"
fi

if grep -q 'journalctl -k -b' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'cpu clock throttled' "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "Hardware audit scans the current boot for thermal throttling"
else
    fail "Hardware audit misses the current-boot throttling scan"
fi

if grep -q 'smartctl -H' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q -- 'sudo -n smartctl' "$ROOT/modules/hardware/hardware_audit.sh" \
    && ! grep -qE '^[[:space:]]*sudo smartctl' "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "SMART health check only escalates non-interactively"
else
    fail "SMART health check may prompt for a sudo password"
fi

if grep -q 'KNOWNSTATE_SMART_UNAVAILABLE' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'Permission denied' "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "SMART permission failures are reported as unavailable"
else
    fail "SMART permission failures are not handled"
fi

if grep -q 'journal_has_entries' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'KNOWNSTATE_THERMAL_UNAVAILABLE' \
        "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "Failed or empty kernel logs are INFO, not a false no-throttling PASS"
else
    fail "Failed kernel logs can still report a false PASS"
fi

if grep -q 'lsblk -dn' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'disk_device_paths' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'zram' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q '/sys/block/' "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "Hardware audit enumerates only whole physical disks"
else
    fail "Hardware audit disk enumeration is incomplete or too broad"
fi

if grep -q 'record_finding "PASS" "KNOWNSTATE_SMART_HEALTH_OK"' \
        "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -q 'record_finding "INFO" "KNOWNSTATE_SMART_UNAVAILABLE"' \
        "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "Each drive records its own SMART PASS/INFO finding"
else
    fail "Mixed SMART states can hide one drive behind another"
fi

if grep -q 'modules/hardware/hardware_audit.sh' \
    "$ROOT/modules/overview/overview.sh"; then
    pass "Overview runs the hardware and thermal audit"
else
    fail "Overview does not run the hardware audit"
fi

if grep -q '^init_findings "hardware"$' "$ROOT/modules/hardware/hardware_audit.sh" \
    && grep -qE '^[[:space:]]*finalize_findings$' "$ROOT/modules/hardware/hardware_audit.sh"; then
    pass "Hardware audit uses the unified findings lifecycle"
else
    fail "Hardware audit lacks the findings lifecycle"
fi

# Plain-text mirror and repository tree synchronization.
check_file "$ROOT/scripts/sync_txt_mirror.sh"
check_executable "$ROOT/scripts/sync_txt_mirror.sh"

# A GitHub source tarball or zip extract has no .git directory, so there is no
# tracked set to compare against; drift stays strictly enforced when Git
# metadata is present. An extract nested inside an unrelated repository
# answers `--is-inside-work-tree` but is not itself a work tree, so compare
# against the top level.
if is_work_tree; then
    if bash "$ROOT/scripts/sync_txt_mirror.sh" --check >/dev/null 2>&1; then
        pass "Plain-text mirror and repository tree are in sync"
    else
        fail "Plain-text mirror or repository tree is stale (run scripts/sync_txt_mirror.sh)"
    fi
else
    pass "Skipped git mirror drift check (not a Git work tree)"
fi

if grep -qE '^[├└]── scripts/$' "$ROOT/docs/Knownstate_Tree.txt" \
    && grep -q 'sync_txt_mirror.sh' "$ROOT/docs/Knownstate_Tree.txt" \
    && grep -q 'Knownstate_Tree.txt' "$ROOT/docs/Knownstate_Tree.txt"; then
    pass "Repository tree lists the mirror sync helper and the tree copies"
else
    fail "Repository tree omits the mirror sync helper or the tree copies"
fi

# Both suites must tolerate a GitHub source tarball/zip extract while keeping
# --check strict, and the sync helper must fall back to a filesystem scan that
# honours the ignore rules (never publishing config/local.conf).
if grep -q 'rev-parse --show-toplevel' "$ROOT/modules/selftest/selftest.sh" \
    && grep -q 'rev-parse --show-toplevel' "$ROOT/tests/test_structure.sh" \
    && grep -q 'Skipped git mirror drift check (not a Git work tree)' \
        "$ROOT/modules/selftest/selftest.sh" \
    && grep -q 'Skipped git mirror drift check (not a Git work tree)' \
        "$ROOT/tests/test_structure.sh" \
    && [[ "$(type -t is_work_tree)" == "function" ]]; then
    pass "Both suites skip the git mirror check only outside a work tree"
else
    fail "A suite still fails the mirror check outside a Git work tree"
fi

if grep -q 'is_git_work_tree' "$ROOT/scripts/sync_txt_mirror.sh" \
    && grep -q 'list_repository_files' "$ROOT/scripts/sync_txt_mirror.sh" \
    && grep -q 'is_mirror_source' "$ROOT/scripts/sync_txt_mirror.sh" \
    && grep -q 'config/local\\.conf' "$ROOT/scripts/sync_txt_mirror.sh" \
    && grep -q "MIRROR_SUFFIXES=(sh bash py json conf md)" \
        "$ROOT/scripts/sync_txt_mirror.sh"; then
    pass "Mirror sync falls back to a filtered filesystem scan without Git"
else
    fail "Mirror sync cannot enumerate a non-Git source extract"
fi

# GitHub Actions must run the same release gates on every push and pull
# request, including both suites inside a relocated non-Git source export.
check_file "$ROOT/.github/workflows/ci.yml"
if [[ -f "$ROOT/.github/workflows/ci.yml" ]] \
    && grep -qE '^on:$' "$ROOT/.github/workflows/ci.yml" \
    && grep -qE '^  push:$' "$ROOT/.github/workflows/ci.yml" \
    && grep -qE '^  pull_request:$' "$ROOT/.github/workflows/ci.yml" \
    && grep -qF 'runs-on: ubuntu-latest' "$ROOT/.github/workflows/ci.yml" \
    && grep -qF 'validate-catalog config/diagnostic_catalog.json' \
        "$ROOT/.github/workflows/ci.yml" \
    && grep -qF 'bash scripts/sync_txt_mirror.sh --check' \
        "$ROOT/.github/workflows/ci.yml" \
    && grep -qF './knownstate selftest' "$ROOT/.github/workflows/ci.yml" \
    && grep -qF 'bash tests/test_structure.sh' \
        "$ROOT/.github/workflows/ci.yml" \
    && grep -qF 'git archive HEAD' "$ROOT/.github/workflows/ci.yml" \
    && grep -qF '/tmp/Knownstate-ci-export' \
        "$ROOT/.github/workflows/ci.yml" \
    && grep -qF 'bash "$EXPORT_DIR/knownstate" selftest' \
        "$ROOT/.github/workflows/ci.yml" \
    && grep -qF 'bash "$EXPORT_DIR/tests/test_structure.sh"' \
        "$ROOT/.github/workflows/ci.yml"; then
    pass "CI workflow runs the catalog, mirror, suite, and non-Git archive gates"
else
    fail "CI workflow is missing a core release gate or the non-Git archive run"
fi

# A plain (non-Git) copy of this checkout must sync to the same tree and mirror
# set as the checkout itself, and must never publish the host override file.
archive_sandbox=$(mktemp -d "/tmp/knownstate_archive.XXXXXX")
# Name the extract the way GitHub actually names its release tarballs, to prove
# the tree header does not depend on the checkout directory name.
archive_repo="$archive_sandbox/Knownstate-0.7.0"
mkdir -p "$archive_repo"
# Only .git and live runtime state are stripped: the host override must be
# filtered by the helper itself, otherwise the local.txt assertion proves
# nothing.
if tar -C "$ROOT" --exclude=.git \
    --exclude=reports --exclude=snapshots --exclude=logs --exclude=backups \
    --exclude=__pycache__ \
    -cf - . 2>/dev/null | tar -C "$archive_repo" -xf - 2>/dev/null \
    && printf 'BACKUP_MOUNT_DIR="/run/media/host-only"\n' \
        > "$archive_repo/config/local.conf" \
    && bash "$archive_repo/scripts/sync_txt_mirror.sh" >/dev/null 2>&1 \
    && bash "$archive_repo/scripts/sync_txt_mirror.sh" --check >/dev/null 2>&1 \
    && cmp -s "$archive_repo/Knownstate_in_txt/selftest.txt" \
        "$ROOT/Knownstate_in_txt/selftest.txt" \
    && cmp -s "$archive_repo/docs/Knownstate_Tree.txt" \
        "$ROOT/docs/Knownstate_Tree.txt" \
    && [[ ! -e "$archive_repo/Knownstate_in_txt/local.txt" ]]; then
    pass "Non-Git extract syncs to an identical mirror and tree"
else
    fail "Non-Git extract mirror/tree sync diverged from the checkout"
fi
rm -rf -- "$archive_sandbox"

# A source extract nested inside an unrelated repository must not be mistaken
# for that repository: `git ls-files` there is empty and would prune every
# mirror while reporting success.
nested_sandbox=$(mktemp -d "/tmp/knownstate_nested.XXXXXX")
nested_root="$nested_sandbox/parent/knownstate-0.7.0"
mkdir -p "$nested_root"
git -C "$nested_sandbox/parent" init -q . 2>/dev/null
if tar -C "$ROOT" --exclude=.git \
    --exclude=reports --exclude=snapshots --exclude=logs --exclude=backups \
    --exclude=__pycache__ \
    -cf - . 2>/dev/null \
    | tar -C "$nested_root" -xf - 2>/dev/null \
    && bash "$nested_root/scripts/sync_txt_mirror.sh" >/dev/null 2>&1; then
    nested_mirrors=$(find "$nested_root/Knownstate_in_txt" \
        -maxdepth 1 -name '*.txt' | wc -l)
    if (( nested_mirrors > 30 )) \
        && [[ -f "$nested_root/Knownstate_in_txt/selftest.txt" ]]; then
        pass "Extract nested in another repository keeps its mirrors"
    else
        fail "Nested extract pruned its mirrors (${nested_mirrors} left)"
    fi
else
    fail "Nested extract sync failed"
fi
rm -rf -- "$nested_sandbox"

if cmp -s "$ROOT/docs/Knownstate_Tree.txt" \
    "$ROOT/Knownstate_in_txt/Knownstate_Tree.txt"; then
    pass "Committed tree copies are identical"
else
    fail "Committed tree copies differ"
fi

# CLI argument contract: unexpected arguments are usage errors (exit 2).
for script in "$ROOT/modules/health/health_check.sh" \
              "$ROOT/modules/network/network_audit.sh" \
              "$ROOT/modules/packages/package_audit.sh" \
              "$ROOT/modules/security/security_audit.sh" \
              "$ROOT/modules/storage/storage_audit.sh" \
              "$ROOT/modules/boot/boot_audit.sh" \
              "$ROOT/modules/hardware/hardware_audit.sh" \
              "$ROOT/modules/maintenance/maintenance_audit.sh"; do
    if bash "$script" --unexpected >/dev/null 2>&1; then
        fail "$(basename "$script") accepted an unexpected argument"
    else
        pass "$(basename "$script") rejects unexpected arguments"
    fi
done

if bash "$ROOT/modules/maintenance/maintenance_audit.sh" help >/dev/null 2>&1; then
    pass "Maintenance audit help exits 0 without auditing"
else
    fail "Maintenance audit help failed"
fi

if bash "$ROOT/modules/overview/overview.sh" --help >/dev/null 2>&1; then
    pass "Overview help exits 0"
else
    fail "Overview help failed"
fi

if bash "$ROOT/modules/investigate/investigate.sh" KNOWNSTATE_NOT_A_REGISTERED_ID >/dev/null 2>&1; then
    fail "Investigate accepted an unknown Finding ID"
else
    pass "Investigate rejects unknown Finding IDs"
fi

# pipefail parity for the remaining scripts.
for script in "$ROOT/modules/investigate/investigate.sh" \
              "$ROOT/modules/overview/overview.sh" \
              "$ROOT/modules/doctor/doctor.sh" \
              "$ROOT/modules/hardware/hardware_audit.sh" \
              "$ROOT/modules/backup/backup.sh" \
              "$ROOT/modules/maintenance/maintenance_actions.sh" \
              "$ROOT/modules/backup/auto_backup.sh" \
              "$ROOT/scripts/sync_txt_mirror.sh" \
              "$ROOT/tests/test_structure.sh" \
              "$ROOT/knownstate"; do
    if grep -q '^set -o pipefail$' "$script"; then
        pass "$(basename "$script") enables pipefail"
    else
        fail "$(basename "$script") does not enable pipefail"
    fi
done

# Report capture: full report on disk, compact terminal digest.
if grep -q 'knownstate_report_module' "$ROOT/lib/common.sh" \
    && grep -q 'render-digest' "$ROOT/lib/findings_engine.py"; then
    pass "Report capture and digest rendering are wired"
else
    fail "Report capture or digest rendering is missing"
fi

if grep -q 'KNOWNSTATE_TERMINAL_DETAIL' "$ROOT/modules/overview/overview.sh" \
    && grep -q -- '--full' "$ROOT/modules/overview/overview.sh" \
    && grep -q -- '--quiet' "$ROOT/modules/overview/overview.sh"; then
    pass "Overview accepts --full and --quiet in any position"
else
    fail "Overview flag handling is missing"
fi

if grep -q 'knownstate_report_module "security"' \
    "$ROOT/modules/security/security_audit.sh" \
    && grep -q 'knownstate_report_module "maintenance"' \
    "$ROOT/modules/maintenance/maintenance_audit.sh"; then
    pass "Security and maintenance write full reports with compact digests"
else
    fail "Security or maintenance report capture is missing"
fi

if grep -q 'KNOWNSTATE_OVERVIEW_MODE' \
    "$ROOT/modules/security/security_audit.sh" \
    && grep -q 'KNOWNSTATE_OVERVIEW_MODE' \
    "$ROOT/modules/maintenance/maintenance_audit.sh"; then
    pass "Security and maintenance honour the overview-mode guard"
else
    fail "Overview-mode guard is missing"
fi

if grep -q -- '--full' "$ROOT/modules/storage/duplicate_scan.py" \
    && grep -q -- '--quiet' "$ROOT/modules/storage/duplicate_scan.py" \
    && grep -q -- '--progress' "$ROOT/modules/storage/duplicate_scan.py"; then
    pass "Duplicate scan folds phases and accepts --full/--quiet/--progress"
else
    fail "Duplicate scan output flags are missing"
fi

if grep -q -- '--full|--quiet' "$ROOT/knownstate"; then
    pass "knownstate maintenance routes --full/--quiet to the audit"
else
    fail "knownstate maintenance flag routing is missing"
fi

# Report capture parity for the five terminal-only audits.
for entry in \
    "health|$ROOT/modules/health/health_check.sh" \
    "boot|$ROOT/modules/boot/boot_audit.sh" \
    "network|$ROOT/modules/network/network_audit.sh" \
    "storage|$ROOT/modules/storage/storage_audit.sh" \
    "packages|$ROOT/modules/packages/package_audit.sh"; do
    module="${entry%%|*}"
    module_script="${entry#*|}"

    if grep -q "knownstate_report_module \"$module\"" "$module_script" \
        && grep -q -- '--full' "$module_script" \
        && grep -q -- '--quiet' "$module_script" \
        && grep -q 'KNOWNSTATE_OVERVIEW_MODE' "$module_script"; then
        pass "Report capture wired: $module"
    else
        fail "Report capture missing: $module"
    fi
done

# Scheduled report timers.
check_file "$ROOT/lib/timer_engine.py"
check_file "$ROOT/modules/timers/report_timers.sh"
check_syntax "$ROOT/modules/timers/report_timers.sh"
check_py_syntax "$ROOT/lib/timer_engine.py"

if grep -q "Version: 0.7.0" "$ROOT/lib/timer_engine.py" \
    && grep -q "Version: 0.7.0" "$ROOT/modules/timers/report_timers.sh" \
    && grep -q '^set -o pipefail$' "$ROOT/modules/timers/report_timers.sh"; then
    pass "Timer files carry v0.7.0 headers and pipefail"
else
    fail "Timer files are missing version headers or pipefail"
fi

if grep -q 'modules/timers/report_timers.sh' "$ROOT/knownstate"; then
    pass "knownstate registers the timer command"
else
    fail "knownstate does not route the timer command"
fi

if grep -q 'knownstate timer status' "$ROOT/knownstate" \
    && grep -q 'Manage scheduled systemd user report timers' "$ROOT/knownstate"; then
    pass "knownstate help documents the timer command"
else
    fail "knownstate help does not document the timer command"
fi

if grep -q 'systemctl --user' "$ROOT/modules/timers/report_timers.sh" \
    && ! grep -qE '^[[:space:]]*sudo([[:space:]]|$)' \
        "$ROOT/modules/timers/report_timers.sh" \
    && grep -q '%h/Knownstate/knownstate' "$ROOT/lib/timer_engine.py"; then
    pass "Timers use only unprivileged systemctl --user and portable paths"
else
    fail "Timer management is not unprivileged or is host-specific"
fi

missing_timer_keys=""
for report in overview health boot network storage security packages maintenance hardware duplicates; do
    key="TIMER_INTERVAL_${report^^}"
    grep -q "^${key}=" "$ROOT/config/settings.conf" || missing_timer_keys+="$key "
done
if [[ -z "$missing_timer_keys" ]]; then
    pass "settings.conf defines all ten timer intervals"
else
    fail "settings.conf is missing: $missing_timer_keys"
fi

timer_help_status=0
bash "$ROOT/modules/timers/report_timers.sh" help >/dev/null 2>&1 || timer_help_status=$?
timer_usage_status=0
bash "$ROOT/modules/timers/report_timers.sh" --bogus >/dev/null 2>&1 || timer_usage_status=$?
timer_sandbox=$(mktemp -d)
timer_report_status=0
KNOWNSTATE_TIMER_UNIT_DIR="$timer_sandbox" bash "$ROOT/modules/timers/report_timers.sh" \
    enable no-such-report >/dev/null 2>&1 || timer_report_status=$?
rm -rf -- "$timer_sandbox"

if (( timer_help_status == 0 )) && (( timer_usage_status == 2 )) \
    && (( timer_report_status == 2 )); then
    pass "timer help exits 0 and invalid input exits 2"
else
    fail "timer CLI exit-code contract is broken"
fi

doctor_help_status=0
bash "$ROOT/knownstate" doctor --help >/dev/null 2>&1 || doctor_help_status=$?
doctor_bad_status=0
bash "$ROOT/knownstate" doctor --bogus >/dev/null 2>&1 || doctor_bad_status=$?
doctor_run_status=0
bash "$ROOT/knownstate" doctor >/dev/null 2>&1 || doctor_run_status=$?
if (( doctor_help_status == 0 )) && (( doctor_bad_status == 2 )) \
    && (( doctor_run_status == 0 )) \
    && grep -q 'modules/doctor/doctor.sh' "$ROOT/knownstate" \
    && grep -q 'doctor' "$ROOT/scripts/knownstate-completion.bash" \
    && grep -q 'doctor/doctor.sh' "$ROOT/AGENTS.md" \
    && grep -q '^## Setup check' "$ROOT/README.md"; then
    pass "Doctor is registered, completed, documented, and follows the exit-code contract"
else
    fail "Doctor routing, completion, documentation, or exit codes are missing"
fi

check_file "$ROOT/lib/report_retention.py"
check_file "$ROOT/lib/notify_engine.py"

missing_retention_keys=""
for report in overview health boot network storage security packages hardware diagnostics maintenance duplicates; do
    key="MAX_REPORTS_${report^^}"
    grep -q "^${key}=" "$ROOT/config/settings.conf" || missing_retention_keys+="$key "
done
if [[ -z "$missing_retention_keys" ]] \
    && grep -q '^REPORT_RETENTION_DAYS=' "$ROOT/config/settings.conf" \
    && grep -q '^TIMER_NOTIFY_ENABLED=false' "$ROOT/config/settings.conf"; then
    pass "settings.conf defines age retention, eleven report caps, and notify default off"
else
    fail "settings.conf is missing retention or notification keys: $missing_retention_keys"
fi

if grep -q 'knownstate_prune_reports' "$ROOT/lib/common.sh" \
    && grep -q 'knownstate_prune_reports' "$ROOT/modules/overview/overview.sh" \
    && grep -q 'knownstate_prune_reports' "$ROOT/modules/diagnostics/diagnostics.sh" \
    && grep -q 'prune_type' "$ROOT/modules/storage/duplicate_scan.py" \
    && grep -q 'KNOWNSTATE_RETENTION_ENGINE' "$ROOT/modules/maintenance/maintenance_actions.sh" \
    && grep -q 'KNOWNSTATE_RETENTION_ENGINE' "$ROOT/modules/maintenance/maintenance_audit.sh"; then
    pass "Dual retention is wired into all report writers, audit, and clean-reports"
else
    fail "Dual retention is not wired into every required report path"
fi

if grep -q 'txt|csv' "$ROOT/lib/report_retention.py" \
    && grep -q 'would-remove' "$ROOT/lib/report_retention.py" \
    && ! grep -q 'find .* -delete' "$ROOT/modules/maintenance/maintenance_actions.sh"; then
    pass "Retention uses strict paired names and has no unsafe find -delete"
else
    fail "Retention selection or deletion safety is broken"
fi

if grep -q 'knownstate_prune_reports' "$ROOT/lib/common.sh" \
    && grep -q 'KNOWNSTATE_REPORTS_DIR' "$ROOT/lib/common.sh" \
    && grep -q 'KNOWNSTATE_REPORTS_DIR' "$ROOT/modules/overview/overview.sh" \
    && grep -q 'KNOWNSTATE_REPORTS_DIR' "$ROOT/modules/diagnostics/diagnostics.sh" \
    && grep -q 'KNOWNSTATE_REPORTS_DIR' "$ROOT/modules/storage/duplicate_scan.py"; then
    pass "All report writers honor the sandboxable report directory"
else
    fail "A report writer ignores KNOWNSTATE_REPORTS_DIR"
fi

if grep -q 'knownstate_notify_report' "$ROOT/lib/common.sh" \
    && grep -q 'knownstate_notify_report' "$ROOT/modules/overview/overview.sh" \
    && grep -q 'notify_duplicates' "$ROOT/modules/storage/duplicate_scan.py" \
    && grep -q 'KNOWNSTATE_OVERVIEW_MODE' "$ROOT/lib/common.sh"; then
    pass "Notifications are wired with overview-mode suppression"
else
    fail "Notification wiring or overview suppression is incomplete"
fi

if grep -q 'notify)' "$ROOT/modules/timers/report_timers.sh" \
    && grep -q 'set-notify' "$ROOT/lib/timer_engine.py" \
    && grep -q 'with_name("local.conf")' "$ROOT/lib/timer_engine.py" \
    && grep -q 'Environment=KNOWNSTATE_TIMER_NOTIFY=1' "$ROOT/modules/timers/report_timers.sh" \
    && grep -q 'notify_dropin' "$ROOT/modules/timers/report_timers.sh"; then
    pass "Timer notify persists local.conf and reconciles systemd drop-ins"
else
    fail "Timer notification toggle or drop-in handling is missing"
fi

if grep -q 'command_exists "$notify_bin"' "$ROOT/lib/common.sh" \
    && grep -q 'shutil.which' "$ROOT/lib/notify_engine.py" \
    && grep -q 'DBUS_SESSION_BUS_ADDRESS' "$ROOT/lib/common.sh"; then
    pass "notify-send and session checks are guarded"
else
    fail "notify-send is not guarded by command and session checks"
fi

missing_notify_flags=""
for module in health/health_check.sh boot/boot_audit.sh network/network_audit.sh storage/storage_audit.sh hardware/hardware_audit.sh security/security_audit.sh packages/package_audit.sh maintenance/maintenance_audit.sh; do
    grep -q -- '--notify)' "$ROOT/modules/$module" || missing_notify_flags+="$module "
done
if [[ -z "$missing_notify_flags" ]] \
    && grep -q -- '--notify' "$ROOT/modules/overview/overview.sh" \
    && grep -q -- '--notify' "$ROOT/modules/storage/duplicate_scan.py" \
    && grep -q -- '--json|--full|--quiet' "$ROOT/knownstate"; then
    pass "All timed report commands accept --notify"
else
    fail "Missing --notify support: $missing_notify_flags"
fi

json_modules=""
for module in health/health_check.sh boot/boot_audit.sh network/network_audit.sh \
    storage/storage_audit.sh hardware/hardware_audit.sh security/security_audit.sh \
    packages/package_audit.sh maintenance/maintenance_audit.sh overview/overview.sh; do
    grep -q -- '--json' "$ROOT/modules/$module" || json_modules+="$module "
done
if [[ -z "$json_modules" ]] \
    && grep -q 'render-json' "$ROOT/lib/findings_engine.py" \
    && grep -q 'knownstate_resolve_terminal_detail' "$ROOT/lib/common.sh" \
    && grep -q -- '--multi-module' "$ROOT/modules/overview/overview.sh" \
    && grep -q -- '--json' "$ROOT/scripts/knownstate-completion.bash" \
    && grep -q -- '--json' "$ROOT/knownstate" \
    && grep -q -- '--json' "$ROOT/README.md" \
    && grep -q -- '--json' "$ROOT/AGENTS.md"; then
    pass "--json is wired through the engine, every report writer, CLI, completion, and docs"
else
    fail "--json support is missing: $json_modules"
fi

json_quiet_status=0
bash "$ROOT/knownstate" health --json --quiet >/dev/null 2>&1 || json_quiet_status=$?
json_full_status=0
bash "$ROOT/knownstate" overview --json --full >/dev/null 2>&1 || json_full_status=$?
json_output_status=0
bash "$ROOT/knownstate" health --json 2>/dev/null | python3 -m json.tool >/dev/null 2>&1 \
    || json_output_status=$?
if (( json_quiet_status == 2 )) && (( json_full_status == 2 )) \
    && (( json_output_status == 0 )); then
    pass "--json emits parseable JSON and rejects --quiet/--full with exit 2"
else
    fail "--json output or conflicting-flag exit codes are broken"
fi

if grep -q 'Path(__file__).resolve()' "$ROOT/lib/report_retention.py" \
    "$ROOT/lib/notify_engine.py"; then
    pass "New retention and notification fallbacks derive from the repository"
else
    fail "New retention or notification fallback still assumes a host path"
fi

# Public release portability and ergonomics.
if grep -q 'readlink -f' "$ROOT/knownstate" \
    && grep -q 'readlink -f' "$ROOT/tests/test_structure.sh" \
    && grep -q 'knownstate_source_settings' "$ROOT/lib/common.sh"; then
    pass "CLI and tests resolve their root dynamically and share settings loading"
else
    fail "CLI or tests still assume a fixed checkout location"
fi

missing_settings_helper=""
for module in overview/overview.sh health/health_check.sh boot/boot_audit.sh \
    network/network_audit.sh storage/storage_audit.sh security/security_audit.sh \
    packages/package_audit.sh hardware/hardware_audit.sh \
    investigate/investigate.sh maintenance/maintenance_audit.sh \
    maintenance/maintenance_actions.sh backup/backup.sh \
    backup/auto_backup.sh diagnostics/diagnostics.sh \
    timers/report_timers.sh; do
    grep -q 'knownstate_source_settings' "$ROOT/modules/$module" \
        || missing_settings_helper+="$module "
done
if [[ -z "$missing_settings_helper" ]] \
    && grep -q 'knownstate_source_settings' "$ROOT/knownstate"; then
    pass "Every settings consumer loads config/local.conf after settings.conf"
else
    fail "Settings consumers skipping the local override: $missing_settings_helper"
fi

if grep -qx 'config/local.conf' "$ROOT/.gitignore" \
    && grep -qx 'ALLOWED_EXTERNAL_PORTS=""' "$ROOT/config/settings.conf" \
    && grep -qx 'BACKUP_MOUNT_DIR=""' "$ROOT/config/settings.conf" \
    && grep -Fqx 'LARGE_FILE_EXCLUDE_PATHS="$HOME/snap/*"' "$ROOT/config/settings.conf" \
    && ! grep -q 'Desktop/Xubuntu' "$ROOT/config/settings.conf" \
    && ! grep -q '/run/media' "$ROOT/modules/backup/auto_backup.sh"; then
    pass "Tracked defaults are portable and host overrides are gitignored"
else
    fail "Tracked settings still contain host-specific values or local.conf is tracked"
fi

local_tmp=$(mktemp -d)
cat > "$local_tmp/settings.conf" <<'EOF'
REPORT_RETENTION_DAYS=30
TIMER_NOTIFY_ENABLED=false
EOF
cat > "$local_tmp/local.conf" <<'EOF'
REPORT_RETENTION_DAYS=0
TIMER_NOTIFY_ENABLED=true
EOF
local_values=$(env -u KNOWNSTATE_ROOT python3 - "$ROOT" "$local_tmp/settings.conf" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]) / "lib"))
import report_retention

values, _warnings = report_retention.load_settings(sys.argv[2])
print(values.get("REPORT_RETENTION_DAYS"))
PY
)
local_hash=$(sha256sum "$local_tmp/settings.conf" | cut -d' ' -f1)
notify_status=0
python3 "$ROOT/lib/timer_engine.py" set-notify \
    --settings "$local_tmp/settings.conf" off >/dev/null 2>&1 || notify_status=$?
if [[ "$local_values" == "0" ]] && (( notify_status == 0 )) \
    && grep -qx 'REPORT_RETENTION_DAYS=0' "$local_tmp/local.conf" \
    && grep -qx 'TIMER_NOTIFY_ENABLED=false' "$local_tmp/local.conf" \
    && grep -qx 'REPORT_RETENTION_DAYS=30' "$local_tmp/settings.conf" \
    && grep -qx 'TIMER_NOTIFY_ENABLED=false' "$local_tmp/settings.conf" \
    && [[ "$(sha256sum "$local_tmp/settings.conf" | cut -d' ' -f1)" == "$local_hash" ]]; then
    pass "local.conf overrides settings.conf for Python readers and timer notify"
else
    fail "local.conf is not the highest-precedence override layer"
fi
rm -rf -- "$local_tmp"

# The notify toggle is host-specific: it must create or extend local.conf and
# leave the tracked settings.conf byte-for-byte at TIMER_NOTIFY_ENABLED=false.
create_dir=$(mktemp -d)
printf 'REPORT_RETENTION_DAYS=30\nTIMER_NOTIFY_ENABLED=false\n' > "$create_dir/settings.conf"
create_hash=$(sha256sum "$create_dir/settings.conf" | cut -d' ' -f1)
create_status=0
python3 "$ROOT/lib/timer_engine.py" set-notify \
    --settings "$create_dir/settings.conf" on >/dev/null 2>&1 || create_status=$?
created_ok=1
(( create_status == 0 )) || created_ok=0
grep -qx 'TIMER_NOTIFY_ENABLED=true' "$create_dir/local.conf" || created_ok=0
grep -q '^# Local host overrides' "$create_dir/local.conf" || created_ok=0
[[ "$(sha256sum "$create_dir/settings.conf" | cut -d' ' -f1)" == "$create_hash" ]] || created_ok=0

append_dir=$(mktemp -d)
printf 'TIMER_NOTIFY_ENABLED=false\n' > "$append_dir/settings.conf"
append_hash=$(sha256sum "$append_dir/settings.conf" | cut -d' ' -f1)
printf 'ALLOWED_EXTERNAL_PORTS="5353"\n' > "$append_dir/local.conf"
append_status=0
python3 "$ROOT/lib/timer_engine.py" set-notify \
    --settings "$append_dir/settings.conf" on >/dev/null 2>&1 || append_status=$?
appended_ok=1
(( append_status == 0 )) || appended_ok=0
grep -qx 'TIMER_NOTIFY_ENABLED=true' "$append_dir/local.conf" || appended_ok=0
grep -qx 'ALLOWED_EXTERNAL_PORTS="5353"' "$append_dir/local.conf" || appended_ok=0
[[ "$(sha256sum "$append_dir/settings.conf" | cut -d' ' -f1)" == "$append_hash" ]] || appended_ok=0

if (( created_ok == 1 )) && (( appended_ok == 1 )); then
    pass "timer notify writes local.conf only and never edits settings.conf"
else
    fail "timer notify rewrote settings.conf or failed to create/append local.conf"
fi
rm -rf -- "$create_dir" "$append_dir"

if grep -q 'EUID == 0' "$ROOT/modules/timers/report_timers.sh" \
    && grep -q 'require_user_manager' "$ROOT/modules/timers/report_timers.sh" \
    && grep -q 'systemctl --user show-environment' \
        "$ROOT/modules/timers/report_timers.sh"; then
    pass "Timer commands reject root and preflight the user manager before writes"
else
    fail "Timer commands lack a root guard or user-manager preflight"
fi

check_file "$ROOT/scripts/install.sh"
check_executable "$ROOT/scripts/install.sh"
check_syntax "$ROOT/scripts/install.sh"
check_file "$ROOT/scripts/knownstate-completion.bash"
check_syntax "$ROOT/scripts/knownstate-completion.bash"
check_file "$ROOT/README.md"
check_file "$ROOT/LICENSE"

install_help_status=0
bash "$ROOT/scripts/install.sh" --help >/dev/null 2>&1 || install_help_status=$?
install_bad_status=0
bash "$ROOT/scripts/install.sh" --bogus >/dev/null 2>&1 || install_bad_status=$?
if (( install_help_status == 0 )) && (( install_bad_status == 2 )) \
    && grep -q 'complete -F _knownstate knownstate' \
        "$ROOT/scripts/knownstate-completion.bash" \
    && grep -q 'complete -F _knownstate sysmaint' \
        "$ROOT/scripts/knownstate-completion.bash" \
    && grep -q '~/.local/bin/knownstate' "$ROOT/scripts/install.sh" \
    && ! grep -q '/usr/local/bin' "$ROOT/scripts/install.sh" \
    && grep -q '^## Installation' "$ROOT/README.md" \
    && grep -q '^## 4-tier remediation model' "$ROOT/README.md" \
    && grep -q '^MIT License$' "$ROOT/LICENSE"; then
    pass "Installer, completion, README, and MIT license follow the public contract"
else
    fail "Installer, completion, README, or license contract is incomplete"
fi

public_link_dir=$(mktemp -d)
ln -s "$ROOT/knownstate" "$public_link_dir/knownstate"
public_version=$(cd /tmp && HOME="$public_link_dir/home" \
    bash "$public_link_dir/knownstate" --version 2>/dev/null || true)
if [[ "$public_version" == "Knownstate version 0.7.0" ]]; then
    pass "Symlinked CLI resolves the real KNOWNSTATE_ROOT from any directory"
else
    fail "Symlinked CLI did not resolve the real checkout"
fi
rm -rf -- "$public_link_dir"

personal_home="/home/j""w"
personal_mount="/run/media/j""w"
personal_host="jacob""PC"
if is_work_tree; then
    personal_hits=$(git -C "$ROOT" grep -I -l -F \
        -e "$personal_home" -e "$personal_mount" -e "$personal_host" -- . 2>/dev/null || true)
else
    # Tarball/zip extracts have no index, so scan the extracted tree instead
    # and skip runtime state plus the gitignored host override file.
    personal_hits=$(grep -rIl -F \
        --exclude-dir=.git --exclude-dir=.agents \
        --exclude-dir=reports --exclude-dir=snapshots \
        --exclude-dir=logs --exclude-dir=backups --exclude-dir=__pycache__ \
        --exclude=local.conf \
        -e "$personal_home" -e "$personal_mount" -e "$personal_host" \
        "$ROOT" 2>/dev/null || true)
    personal_hits="${personal_hits//"$ROOT/"}"
fi
if [[ -z "$personal_hits" ]]; then
    pass "Tracked files contain no personal home, mount, or host-name literals"
else
    fail "Tracked files still contain personal host literals: $personal_hits"
fi

# Repository paths must resolve from the checkout, never from a fixed
# home-directory layout: CI clones into a directory named knownstate (or any
# custom name), where that path does not exist. The literals are split so this
# guard cannot match itself.
home_default='$HOME/'"Knownstate"
python_default='Path.home() / '"\"Knownstate\""
approved_fallback='${KNOWNSTATE_ROOT:-$HOME/'"Knownstate}"
if is_work_tree; then
    path_hits=$(git -C "$ROOT" grep -I -n -F \
        -e "$home_default" -e "$python_default" \
        -- lib modules config tests 2>/dev/null || true)
else
    path_hits=$(grep -rnF \
        --exclude-dir=__pycache__ --exclude=local.conf \
        -e "$home_default" -e "$python_default" \
        "$ROOT/lib" "$ROOT/modules" "$ROOT/config" "$ROOT/tests" 2>/dev/null || true)
    path_hits="${path_hits//"$ROOT/"/}"
fi
# An explicit ${KNOWNSTATE_ROOT:-$HOME/Knownstate} fallback is the
# approved portable form; only occurrences outside it are hardcoded.
hardcoded_hits=""
while IFS= read -r path_line; do
    [[ -n "$path_line" ]] || continue
    remaining="${path_line//"$approved_fallback"/}"
    if [[ "$remaining" == *"$home_default"* || "$remaining" == *"$python_default"* ]]; then
        hardcoded_hits+="$path_line"$'\n'
    fi
done <<< "$path_hits"
hardcoded_hits="${hardcoded_hits%$'\n'}"
if [[ -z "$hardcoded_hits" ]]; then
    pass "No hardcoded home-directory repository defaults remain"
else
    fail "Hardcoded home-directory repository defaults remain: $hardcoded_hits"
fi

# Final results.
printf '\n%s\n' "============================================================"
printf 'PASSED: %d\n' "$PASS"
printf 'FAILED: %d\n' "$FAIL"

if (( FAIL == 0 )); then
    printf '\nALL STRUCTURAL TESTS PASSED.\n'
    exit 0
else
    printf '\nSTRUCTURAL TESTS FAILED.\n'
    exit 1
fi
