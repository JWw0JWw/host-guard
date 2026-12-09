#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Toolkit Self-Test & Integrity Verification
# File: modules/selftest/selftest.sh
# Version: 0.7.0
# Verifies syntax, catalog integrity, and findings engine logic
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

# Keep every report/notification artifact in a sandbox. Automatic retention
# runs during module tests and must never prune the user's live reports.
KNOWNSTATE_REPORTS_DIR=$(mktemp -d "/tmp/knownstate_selftest_reports.XXXXXX")
KNOWNSTATE_NOTIFY_STATE_DIR=$(mktemp -d "/tmp/knownstate_selftest_notify.XXXXXX")
KNOWNSTATE_LOG_FILE="$KNOWNSTATE_NOTIFY_STATE_DIR/knownstate.log"
export KNOWNSTATE_REPORTS_DIR KNOWNSTATE_NOTIFY_STATE_DIR
# Tests reassign these variables while exercising sandboxes, so the cleanup
# trap must hold its own copies or it deletes the wrong (or no) directories.
SELFTEST_SANDBOX_REPORTS="$KNOWNSTATE_REPORTS_DIR"
SELFTEST_SANDBOX_NOTIFY="$KNOWNSTATE_NOTIFY_STATE_DIR"
trap 'rm -rf -- "$SELFTEST_SANDBOX_REPORTS" "$SELFTEST_SANDBOX_NOTIFY"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

record_pass() {
    success "$1"
    ((PASS_COUNT += 1))
}

record_fail() {
    error "$1"
    ((FAIL_COUNT += 1))
}

# True only when KNOWNSTATE_ROOT is itself the work-tree top level. A source
# extract nested inside an unrelated repository answers `--is-inside-work-tree`
# but is not that repository, and its empty `git ls-files` would prune every
# mirror.
is_work_tree() {
    local toplevel

    toplevel=$(git -C "$KNOWNSTATE_ROOT" rev-parse --show-toplevel 2>/dev/null) || return 1
    [[ -n "$toplevel" ]] || return 1
    [[ "$toplevel" == "$(cd -- "$KNOWNSTATE_ROOT" && pwd -P)" ]]
}

# ------------------------------------------------------------
# 1. Core file and executable checks
# ------------------------------------------------------------

test_core_files() {
    section "1. Core Files & Executables"

    local -a required_files=(
        "$KNOWNSTATE_ROOT/knownstate"
        "$KNOWNSTATE_ROOT/lib/common.sh"
        "$KNOWNSTATE_ROOT/lib/findings_engine.py"
        "$KNOWNSTATE_ROOT/config/settings.conf"
        "$KNOWNSTATE_ROOT/config/diagnostic_catalog.json"
        "$KNOWNSTATE_ROOT/scripts/sync_txt_mirror.sh"
    )

    local f
    for f in "${required_files[@]}"; do
        if [[ -f "$f" ]]; then
            record_pass "Found: ${f#$KNOWNSTATE_ROOT/}"
        else
            record_fail "Missing required file: ${f#$KNOWNSTATE_ROOT/}"
        fi
    done

    if [[ -x "$KNOWNSTATE_ROOT/knownstate" ]]; then
        record_pass "knownstate entrypoint is executable"
    else
        record_fail "knownstate entrypoint is not executable"
    fi
}

# ------------------------------------------------------------
# 2. Shell and Python syntax checks
# ------------------------------------------------------------

test_code_syntax() {
    section "2. Shell & Python Syntax Verification"

    local sh_file
    while IFS= read -r sh_file; do
        if bash -n "$sh_file" 2>/dev/null; then
            record_pass "Bash syntax OK: ${sh_file#$KNOWNSTATE_ROOT/}"
        else
            record_fail "Bash syntax ERROR: ${sh_file#$KNOWNSTATE_ROOT/}"
        fi
    done < <(find "$KNOWNSTATE_ROOT" -maxdepth 3 \( -name '*.sh' -o -name 'knownstate' \) -type f | sort)

    local py_file
    while IFS= read -r py_file; do
        if python3 -m py_compile "$py_file" 2>/dev/null; then
            record_pass "Python syntax OK: ${py_file#$KNOWNSTATE_ROOT/}"
        else
            record_fail "Python syntax ERROR: ${py_file#$KNOWNSTATE_ROOT/}"
        fi
    done < <(find "$KNOWNSTATE_ROOT" -maxdepth 3 -name '*.py' -type f | sort)
}

# ------------------------------------------------------------
# 3. Diagnostic catalog and cross-reference verification
# ------------------------------------------------------------

test_catalog_integrity() {
    section "3. Diagnostic Catalog & ID Cross-Reference"

    if python3 "$KNOWNSTATE_FINDINGS_ENGINE" validate-catalog "$KNOWNSTATE_CATALOG_FILE" >/dev/null 2>&1; then
        record_pass "Diagnostic catalog JSON schema is valid"
    else
        record_fail "Diagnostic catalog JSON validation failed"
        return
    fi

    local missing_ids
    missing_ids=$(python3 - "$KNOWNSTATE_ROOT" "$KNOWNSTATE_CATALOG_FILE" <<'PY'
import json, re, sys
from pathlib import Path

root = Path(sys.argv[1])
catalog = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8")).get("findings", {})
pattern = re.compile(r'"(KNOWNSTATE_[A-Z0-9_]+)"')
missing = set()

for path in root.rglob("*.sh"):
    if "selftest" in path.parts:
        continue
    for match in pattern.findall(path.read_text(encoding="utf-8")):
        if match != "KNOWNSTATE_UNCLASSIFIED" and match not in catalog:
            missing.add(f"{match} ({path.relative_to(root)})")

for item in sorted(missing):
    print(item)
PY
)


    if [[ -z "$missing_ids" ]]; then
        record_pass "All module finding IDs are registered in diagnostic_catalog.json"
    else
        record_fail "Unregistered finding IDs found in modules:"
        printf '%s\n' "$missing_ids"
    fi

    local declared_placeholders
    declared_placeholders=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" \
        list-placeholders "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null | tr '\n' ' ' || true)
    if [[ -n "$declared_placeholders" ]]; then
        record_pass "Catalog placeholder schema declares: ${declared_placeholders% }"
    else
        record_fail "Catalog placeholder schema is missing or empty"
    fi

    local tmp_catalog
    tmp_catalog=$(mktemp "/tmp/knownstate_catalog.XXXXXX")
    python3 - "$KNOWNSTATE_CATALOG_FILE" "$tmp_catalog" <<'PY'
import json, sys
from pathlib import Path

source = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
first_id = next(iter(source["findings"]))
source["findings"][first_id].setdefault("diagnostics", []).append(
    "echo {UNDECLARED_PLACEHOLDER_CHECK}"
)
Path(sys.argv[2]).write_text(json.dumps(source), encoding="utf-8")
PY

    if python3 "$KNOWNSTATE_FINDINGS_ENGINE" validate-catalog "$tmp_catalog" >/dev/null 2>&1; then
        record_fail "Catalog validation accepted an undeclared {PLACEHOLDER}"
    else
        record_pass "Catalog validation rejects undeclared {PLACEHOLDER}"
    fi
    rm -f -- "$tmp_catalog"
}

# ------------------------------------------------------------
# 5. record_finding runtime contract
# ------------------------------------------------------------

test_record_finding_contract() {
    section "5. record_finding Runtime Contract"

    local probe_file
    probe_file=$(mktemp "/tmp/knownstate_contract.XXXXXX")

    if ( export KNOWNSTATE_SHARED_FINDINGS_FILE="$probe_file"
         source "$KNOWNSTATE_ROOT/lib/common.sh"
         init_findings probe
         record_finding "BOGUS" "KNOWNSTATE_DISK_SPACE_OK" "invalid severity"
    ) >/dev/null 2>&1; then
        record_fail "Invalid severity was accepted by record_finding"
    else
        record_pass "Invalid severity rejected by record_finding"
    fi

    if ( export KNOWNSTATE_SHARED_FINDINGS_FILE="$probe_file"
         source "$KNOWNSTATE_ROOT/lib/common.sh"
         init_findings probe
         record_finding "PASS" "KNOWNSTATE_NOT_IN_CATALOG" "unregistered ID"
    ) >/dev/null 2>&1; then
        record_fail "Unregistered Finding ID was accepted by record_finding"
    else
        record_pass "Unregistered Finding ID rejected by record_finding"
    fi

    if ( export KNOWNSTATE_SHARED_FINDINGS_FILE="$probe_file"
         source "$KNOWNSTATE_ROOT/lib/common.sh"
         init_findings probe
         record_finding "PASS" "KNOWNSTATE_DISK_SPACE_OK" "valid finding"
    ) >/dev/null 2>&1; then
        record_pass "Registered Finding ID with valid severity accepted"
    else
        record_fail "Valid finding was rejected by record_finding"
    fi

    rm -f -- "$probe_file"
}

# ------------------------------------------------------------
# 4. Synthetic findings engine end-to-end test
# ------------------------------------------------------------

test_findings_engine_pipeline() {
    section "4. Findings Engine Pipeline & Placeholder Test"

    local tmp_findings
    tmp_findings=$(mktemp "/tmp/knownstate_selftest.XXXXXX")

    cat > "$tmp_findings" <<'EOF'
2026-01-01 00:00:00	selftest	PASS	KNOWNSTATE_DISK_SPACE_OK	Synthetic pass check
2026-01-01 00:00:00	selftest	NOTICE	KNOWNSTATE_APT_CACHE_LARGE	Synthetic actionable notice
2026-01-01 00:00:00	selftest	WARN	KNOWNSTATE_SERVICE_FAILURE	Synthetic unit failure	unit=demo.service	UNIT=demo.service
2026-01-01 00:00:00	selftest	CRITICAL	KNOWNSTATE_SECURITY_UID0_EXTRA	Synthetic critical finding	uid0=root,fake
2026-01-01 00:00:00	selftest	CRITICAL	KNOWNSTATE_RO_MOUNT_DETECTED	Synthetic read-only mount
EOF

    local counts_out diag_out priority_out actionable_count rendered_actionable
    counts_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-overview counts "$tmp_findings" "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null || true)
    diag_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-overview diagnostics "$tmp_findings" "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null || true)
    priority_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-overview priority "$tmp_findings" "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null || true)
    rm -f -- "$tmp_findings"

    if [[ "$counts_out" == "CRITICAL (Immediate Investigation Required)"$'\t'"1"$'\t'"0"$'\t'"1"$'\t'"1"$'\t'"2"$'\t'"2" ]]; then
        record_pass "Severity ranking, counts, and [ACTIONABLE] detection verified"
    else
        record_fail "Unexpected findings engine counts output: $counts_out"
    fi

    if [[ "$diag_out" == *"systemctl status demo.service --no-pager -l"* ]]; then
        record_pass "Context placeholder substitution ({UNIT} -> demo.service) verified"
    else
        record_fail "Context placeholder substitution failed in diagnostic output"
    fi

    actionable_count="${counts_out##*$'\t'}"
    rendered_actionable=$(printf '%s\n' "$diag_out" | grep -cE '^\[(CRITICAL|WARN|NOTICE)\] KNOWNSTATE_[A-Z0-9_]+ \[ACTIONABLE\]' || true)
    if [[ "$actionable_count" == "$rendered_actionable" ]]; then
        record_pass "ACTIONABLE count ($actionable_count) matches rendered actionable diagnostics"
    else
        record_fail "ACTIONABLE count ($actionable_count) != rendered actionable diagnostics ($rendered_actionable)"
    fi

    if [[ "$diag_out" == *"[NOTICE] KNOWNSTATE_APT_CACHE_LARGE"*"[ACTIONABLE]"* ]]; then
        record_pass "ACTIONABLE NOTICE rendered in the optional/maintenance section"
    else
        record_fail "ACTIONABLE NOTICE missing from diagnostic actions"
    fi

    if [[ "$priority_out" == *"MANUAL / HIGH-RISK GUIDANCE (LEVEL 4, NOT AUTO-EXECUTED)"* \
        && "$priority_out" == *"Manual filesystem repair and remount"* \
        && "$priority_out" == *"Guidance:"* ]]; then
        record_pass "Level 4 remediation renders as manual guidance"
    else
        record_fail "Level 4 manual guidance missing from priority render"
    fi

    if [[ "$diag_out" != *"KNOWNSTATE_RO_MOUNT_DETECTED [ACTIONABLE]"* ]]; then
        record_pass "Level 4 finding is not tagged ACTIONABLE"
    else
        record_fail "Level 4 finding was tagged ACTIONABLE"
    fi

    local investigate_out investigate_ctx_out
    investigate_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate KNOWNSTATE_APT_CACHE_LARGE 2>&1 || true)
    if [[ "$investigate_out" == *"du -sh /var/cache/apt/archives"* && "$investigate_out" == *"Guided Remediation (Level 2, requires confirmation)"* ]]; then
        record_pass "render-investigate renders catalog diagnostics and remediation"
    else
        record_fail "render-investigate output incomplete: $investigate_out"
    fi

    investigate_ctx_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate KNOWNSTATE_SERVICE_FAILURE UNIT=demo.service 2>&1 || true)
    if [[ "$investigate_ctx_out" == *"systemctl status demo.service --no-pager -l"* ]]; then
        record_pass "render-investigate applies {KEY} context substitution"
    else
        record_fail "render-investigate context substitution failed"
    fi

    if python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate KNOWNSTATE_NOT_A_REAL_ID >/dev/null 2>&1; then
        record_fail "render-investigate accepted an unknown Finding ID"
    else
        record_pass "render-investigate rejects unknown Finding IDs"
    fi
}

# ------------------------------------------------------------
# 6. Remediation tiers (Level 1-4)
# ------------------------------------------------------------

test_remediation_tiers() {
    section "6. Remediation Tiers (Levels 1-4)"

    local manual_out level3_out
    manual_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate KNOWNSTATE_RO_MOUNT_DETECTED 2>&1 || true)
    if [[ "$manual_out" == *"Guided Remediation (Level 4"* \
        && "$manual_out" == *"MANUAL ONLY"* \
        && "$manual_out" != *"Command  :"* ]]; then
        record_pass "Level 4 renders manual guidance without an executable command"
    else
        record_fail "Level 4 rendered an executable command or missed guidance"
    fi

    level3_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate KNOWNSTATE_SERVICE_FAILURE UNIT=demo.service 2>&1 || true)
    if [[ "$level3_out" == *"Guided Remediation (Level 3, requires confirmation)"* \
        && "$level3_out" == *"systemctl restart demo.service"* \
        && "$level3_out" == *"Dry-run  :"* \
        && "$level3_out" == *"Verify   :"* ]]; then
        record_pass "Level 3 renders confirmation, dry-run, and verify fields"
    else
        record_fail "Level 3 rendering incomplete: $level3_out"
    fi

    local tier_file tier_counts tier_actionable
    tier_file=$(mktemp "/tmp/knownstate_tiers.XXXXXX")
    printf '2026-01-01 00:00:00\tselftest\tCRITICAL\tKNOWNSTATE_RO_MOUNT_DETECTED\tSynthetic L4 finding\t\t\n' > "$tier_file"
    tier_counts=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-overview counts "$tier_file" "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null || true)
    rm -f -- "$tier_file"
    tier_actionable="${tier_counts##*$'\t'}"

    if [[ "$tier_actionable" == "0" ]]; then
        record_pass "Level 4 finding excluded from ACTIONABLE count"
    else
        record_fail "Level 4 finding incremented ACTIONABLE count: $tier_counts"
    fi

    local bad_level bad_l4_catalog
    bad_level=$(mktemp "/tmp/knownstate_badlevel.XXXXXX")
    bad_l4_catalog=$(mktemp "/tmp/knownstate_badl4.XXXXXX")
    python3 - "$KNOWNSTATE_CATALOG_FILE" "$bad_level" "$bad_l4_catalog" <<'PY'
import json, sys
from pathlib import Path

source = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
first_id = next(iter(source["findings"]))

bad_level = json.loads(json.dumps(source))
bad_level["findings"][first_id]["remediation"] = {
    "level": 5,
    "command": "true",
    "description": "invalid level",
    "requires_confirm": False,
    "dry_run": None,
    "verify": None,
}
Path(sys.argv[2]).write_text(json.dumps(bad_level), encoding="utf-8")

bad_l4 = json.loads(json.dumps(source))
bad_l4["findings"][first_id]["remediation"] = {
    "level": 4,
    "command": "true",
    "guidance": "manual only",
    "description": "level 4 must not carry a command",
    "requires_confirm": True,
    "dry_run": None,
    "verify": None,
}
Path(sys.argv[3]).write_text(json.dumps(bad_l4), encoding="utf-8")
PY

    if python3 "$KNOWNSTATE_FINDINGS_ENGINE" validate-catalog "$bad_level" >/dev/null 2>&1; then
        record_fail "Invalid remediation level 5 accepted"
    else
        record_pass "Invalid remediation level 5 rejected"
    fi

    if python3 "$KNOWNSTATE_FINDINGS_ENGINE" validate-catalog "$bad_l4_catalog" >/dev/null 2>&1; then
        record_fail "Level 4 executable command accepted"
    else
        record_pass "Level 4 executable command rejected"
    fi

    rm -f -- "$bad_level" "$bad_l4_catalog"
}

test_module_wiring() {
    section "8. Module Wiring & Config Hygiene"

    local diagnostics_script="$KNOWNSTATE_ROOT/modules/diagnostics/diagnostics.sh"

    if grep -q 'init_findings "diagnostics"' "$diagnostics_script" \
        && grep -q '^finalize_findings$' "$diagnostics_script"; then
        record_pass "Diagnostics module uses init/finalize findings lifecycle"
    else
        record_fail "Diagnostics module lacks findings lifecycle wiring"
    fi

    local settings_config="$KNOWNSTATE_ROOT/config/settings.conf"

    if grep -qE '^BOOT_WARN_SECONDS=[0-9]+$' "$settings_config"; then
        record_pass "BOOT_WARN_SECONDS is defined in settings.conf"
    else
        record_fail "BOOT_WARN_SECONDS missing from settings.conf"
    fi

    if grep -q '^DUPLICATE_MIN_SIZE_MIB=1$' "$settings_config" \
        && grep -q 'DUPLICATE_MIN_SIZE_MIB' \
            "$KNOWNSTATE_ROOT/modules/storage/duplicate_scan.py"; then
        record_pass "Duplicate scan settings use matching MiB units"
    else
        record_fail "Duplicate scan settings are not wired consistently"
    fi

    if grep -q 'DUPLICATE_SCAN_DIR' "$KNOWNSTATE_ROOT/knownstate" \
        && grep -q 'DUPLICATE_MIN_SIZE_MIB' "$KNOWNSTATE_ROOT/knownstate"; then
        record_pass "Duplicate scan CLI honors DUPLICATE_* settings"
    else
        record_fail "Duplicate scan CLI ignores DUPLICATE_* settings"
    fi

    local module script
    for module in diagnostics health boot network security packages maintenance hardware \
        overview investigate maintenance_actions backup auto_backup sync_txt_mirror \
        entrypoint selftest; do
        case "$module" in
            diagnostics) script="$KNOWNSTATE_ROOT/modules/diagnostics/diagnostics.sh" ;;
            health) script="$KNOWNSTATE_ROOT/modules/health/health_check.sh" ;;
            boot) script="$KNOWNSTATE_ROOT/modules/boot/boot_audit.sh" ;;
            network) script="$KNOWNSTATE_ROOT/modules/network/network_audit.sh" ;;
            security) script="$KNOWNSTATE_ROOT/modules/security/security_audit.sh" ;;
            packages) script="$KNOWNSTATE_ROOT/modules/packages/package_audit.sh" ;;
            maintenance) script="$KNOWNSTATE_ROOT/modules/maintenance/maintenance_audit.sh" ;;
            hardware) script="$KNOWNSTATE_ROOT/modules/hardware/hardware_audit.sh" ;;
            investigate) script="$KNOWNSTATE_ROOT/modules/investigate/investigate.sh" ;;
            maintenance_actions) script="$KNOWNSTATE_ROOT/modules/maintenance/maintenance_actions.sh" ;;
            backup) script="$KNOWNSTATE_ROOT/modules/backup/backup.sh" ;;
            auto_backup) script="$KNOWNSTATE_ROOT/modules/backup/auto_backup.sh" ;;
            sync_txt_mirror) script="$KNOWNSTATE_ROOT/scripts/sync_txt_mirror.sh" ;;
            entrypoint) script="$KNOWNSTATE_ROOT/knownstate" ;;
            overview) script="$KNOWNSTATE_ROOT/modules/overview/overview.sh" ;;
            selftest) script="$KNOWNSTATE_ROOT/modules/selftest/selftest.sh" ;;
        esac

        if grep -q '^set -o pipefail$' "$script"; then
            record_pass "$(basename "$script") enables pipefail"
        else
            record_fail "$(basename "$script") does not enable pipefail"
        fi
    done
}

test_phase7_posture() {
    section "9. Network Exposure & Security Posture"

    if grep -q 'check_listening_exposure' "$KNOWNSTATE_ROOT/modules/network/network_audit.sh" \
        && grep -q 'ALLOWED_EXTERNAL_PORTS' "$KNOWNSTATE_ROOT/modules/network/network_audit.sh"; then
        record_pass "Network audit classifies listeners with the external-port allowlist"
    else
        record_fail "Network audit misses listener exposure classification"
    fi

    if grep -q 'check_security_updates' "$KNOWNSTATE_ROOT/modules/security/security_audit.sh" \
        && grep -q 'apt-get -s upgrade' "$KNOWNSTATE_ROOT/modules/security/security_audit.sh"; then
        record_pass "Security audit checks pending security updates read-only"
    else
        record_fail "Security audit misses pending security updates"
    fi

    if grep -q 'check_security_drift' "$KNOWNSTATE_ROOT/modules/security/security_audit.sh" \
        && grep -q 'security-drift' "$KNOWNSTATE_ROOT/lib/drift_engine.py"; then
        record_pass "Security audit reads group/config drift from the baseline engine"
    else
        record_fail "Security audit is not wired to the security drift engine"
    fi

    if grep -q '^ALLOWED_EXTERNAL_PORTS=' "$KNOWNSTATE_ROOT/config/settings.conf"; then
        record_pass "ALLOWED_EXTERNAL_PORTS is defined in settings.conf"
    else
        record_fail "ALLOWED_EXTERNAL_PORTS missing from settings.conf"
    fi
}

test_maintenance_remediation_loop() {
    section "7. Maintenance Detect -> Resolve -> Verify Loop"

    local actions="$KNOWNSTATE_ROOT/modules/maintenance/maintenance_actions.sh"
    local engine_out

    engine_out=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" get-remediation \
        KNOWNSTATE_EXPIRED_REPORTS --catalog "$KNOWNSTATE_CATALOG_FILE" 2>&1 || true)
    if [[ "$engine_out" == *$'level\t1'* \
        && "$engine_out" == *$'verify\t'* \
        && "$engine_out" == *$'requires_confirm\tfalse'* ]]; then
        record_pass "get-remediation exposes catalog level, confirmation, and verify fields"
    else
        record_fail "get-remediation output incomplete: $engine_out"
    fi

    local verify_cmd
    verify_cmd=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" get-remediation \
        KNOWNSTATE_EXPIRED_REPORTS --catalog "$KNOWNSTATE_CATALOG_FILE" |
        awk -F'\t' '$1 == "verify" {print $2}')
    if [[ "$verify_cmd" == *"report_retention.py"* \
        && "$verify_cmd" == *" count "* \
        && "$verify_cmd" == *"--all"* \
        && "$verify_cmd" == *'${REPORT_RETENTION_DAYS:-30}'* \
        && "$verify_cmd" == *'${KNOWNSTATE_SETTINGS_FILE:-'* ]]; then
        record_pass "Expired-report verify uses the dual-retention engine"
    else
        record_fail "Expired-report verify does not match deletion semantics: $verify_cmd"
    fi

    if (source "$actions"; remediation_gate KNOWNSTATE_RO_MOUNT_DETECTED false 0) \
        >/dev/null 2>&1; then
        record_fail "Level 4 action was not refused"
    else
        record_pass "Level 4 action refused (manual guidance only)"
    fi

    if (source "$actions"; remediation_gate KNOWNSTATE_SERVICE_FAILURE true 0) \
        >/dev/null 2>&1; then
        record_fail "--auto accepted for Level 3 remediation"
    else
        record_pass "--auto refused for Level 3 remediation"
    fi

    if (source "$actions"; remediation_gate KNOWNSTATE_EXPIRED_REPORTS true 0) \
        >/dev/null 2>&1; then
        record_pass "Level 1 remediation permits non-interactive --auto"
    else
        record_fail "Level 1 remediation rejected --auto"
    fi

    if (source "$actions"; load_remediation KNOWNSTATE_JOURNAL_SIZE_LARGE \
        && [[ -n "${REMEDIATION[verify]}" ]]); then
        record_pass "maintenance_actions reads catalog verification steps"
    else
        record_fail "maintenance_actions could not read catalog verification steps"
    fi

    if (source "$actions"; [[ "$AUTO_CLEAN_EXPIRED_REPORTS" == "false" ]]); then
        record_pass "AUTO_CLEAN_EXPIRED_REPORTS defaults to false"
    else
        record_fail "AUTO_CLEAN_EXPIRED_REPORTS default is not false"
    fi
}

test_phase8_backup_test_restore() {
    section "10. Backup Test-Restore Verification"

    local backup_module="$KNOWNSTATE_ROOT/modules/backup/backup.sh"
    local workdir archive corrupt output status
    local staging_before staging_after

    workdir=$(mktemp -d "/tmp/knownstate_testrestore.XXXXXX")
    archive="$workdir/knownstate-selftest.tar.gz"
    corrupt="$workdir/knownstate-selftest-corrupt.tar.gz"

    printf 'alpha content\n' > "$workdir/one.txt"
    mkdir -p "$workdir/nested"
    printf 'beta content\n' > "$workdir/nested/two.txt"

    tar -czf "$archive" --directory="$workdir" one.txt nested
    (
        cd -- "$workdir" &&
        sha256sum "$(basename "$archive")" > "$(basename "$archive").sha256"
    )

    staging_before=$(
        find "${TMPDIR:-/tmp}" -maxdepth 1 -type d \
            -name 'knownstate-restore.*' 2>/dev/null | wc -l || true
    )

    output=$(bash "$backup_module" test-restore "$archive" 2>&1)
    status=$?

    staging_after=$(
        find "${TMPDIR:-/tmp}" -maxdepth 1 -type d \
            -name 'knownstate-restore.*' 2>/dev/null | wc -l || true
    )

    if (( status == 0 )) \
        && [[ "$output" == *"SHA-256 checksum verified"* ]] \
        && [[ "$output" == *"Test-Restore Complete"* ]] \
        && [[ "$output" == *"readable and non-empty"* ]]; then
        record_pass "Test-restore verifies checksum and extracts a readable archive"
    else
        record_fail "Test-restore failed on a valid archive: $output"
    fi

    if (( staging_after == staging_before )); then
        record_pass "Test-restore removes its isolated staging directory"
    else
        record_fail "Test-restore left staging directories behind"
    fi

    printf 'this is not a gzip stream\n' > "$corrupt"

    if output=$(bash "$backup_module" test-restore "$corrupt" 2>&1); then
        record_fail "Test-restore accepted a corrupted archive"
    else
        record_pass "Test-restore rejects a corrupted archive"
    fi

    rm -rf -- "$workdir"
}

test_phase8_duplicate_tiers() {
    section "11. Duplicate Tiers & Cleanup Safety"

    local engine="$KNOWNSTATE_ROOT/modules/storage/duplicate_scan.py"

    if python3 - "$engine" <<'PY'
import importlib.util
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("duplicate_scan", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

assert module.classify_tier([
    Path("/home/user/Downloads/photo.jpg"),
    Path("/home/user/Pictures/photo.jpg"),
]) == 1, "same filename must be tier 1"

assert module.classify_tier([
    Path("/home/user/Downloads/photo.jpg"),
    Path("/home/user/Pictures/other.jpg"),
]) == 1, "download copies must be tier 1"

assert module.classify_tier([
    Path("/home/user/Documents/photo.jpg"),
    Path("/home/user/Pictures/other.jpg"),
]) == 2, "cross-directory duplicates must be tier 2"

assert module.classify_tier([
    Path("/home/user/.config/photo.jpg"),
    Path("/home/user/Documents/photo.jpg"),
]) == 3, "hidden paths must be tier 3"

keeper, deletions = module.deletion_plan([
    Path("/home/user/a/photo.jpg"),
    Path("/home/user/b/photo.jpg"),
])
assert keeper == Path("/home/user/a/photo.jpg")
assert deletions == [Path("/home/user/b/photo.jpg")]
assert keeper not in deletions, "keeper must never be deleted"
assert module.deletion_plan([Path("/home/user/only.jpg")]) == (None, [])
PY
    then
        record_pass "Duplicate tiers classify and the last-copy guard keeps one file"
    else
        record_fail "Duplicate tier classification or last-copy guard failed"
    fi

    local workdir reports output status csv

    workdir=$(mktemp -d "/tmp/knownstate_tiers.XXXXXX")
    reports="$workdir/.knownstate-root"

    mkdir -p \
        "$workdir/Downloads" "$workdir/Pictures" "$workdir/Documents" \
        "$workdir/Archive" "$workdir/.hidden"

    printf 'same-name duplicates\n' > "$workdir/Downloads/photo.txt"
    printf 'same-name duplicates\n' > "$workdir/Pictures/photo.txt"

    printf 'cross-directory duplicates\n' > "$workdir/Documents/report.txt"
    printf 'cross-directory duplicates\n' > "$workdir/Archive/old-report.txt"

    printf 'hidden duplicates\n' > "$workdir/.hidden/secret.txt"
    printf 'hidden duplicates\n' > "$workdir/Documents/secret.txt"

    output=$(
        KNOWNSTATE_ROOT="$reports" KNOWNSTATE_REPORTS_DIR="$reports/reports" \
            python3 "$engine" \
            --scan-dir "$workdir" --min-size-mib 0 2>&1
    )
    status=$?
    csv=$(ls -1t "$reports"/reports/duplicates_*.csv 2>/dev/null | head -n 1 || true)

    if (( status == 0 )) && [[ -n "$csv" && -f "$csv" ]] \
        && grep -q ',1,/' "$csv" \
        && grep -q ',2,/' "$csv" \
        && grep -q ',3,/' "$csv"; then
        record_pass "Duplicate scan reports tier 1, tier 2, and tier 3 groups"
    else
        record_fail "Duplicate scan missed a tier: ${output}"
    fi

    local before after clean_output clean_status

    before=$(
        find "$workdir" -type f -not -path "$reports/*" | wc -l || true
    )
    clean_output=$(
        KNOWNSTATE_ROOT="$reports" KNOWNSTATE_REPORTS_DIR="$reports/reports" \
            python3 "$engine" \
            --scan-dir "$workdir" --min-size-mib 0 --clean \
            < /dev/null 2>&1
    )
    clean_status=$?
    after=$(
        find "$workdir" -type f -not -path "$reports/*" | wc -l || true
    )

    if (( clean_status != 0 )) && (( before == after )) \
        && [[ "$clean_output" == *"requires an interactive terminal"* ]]; then
        record_pass "Cleanup refuses non-interactive deletion and keeps every copy"
    else
        record_fail "Cleanup deleted files without interactive confirmation"
    fi

    rm -rf -- "$workdir"
}

test_security_world_writable() {
    section "12. World-Writable Sensitive-Path Scan"

    local security_module="$KNOWNSTATE_ROOT/modules/security/security_audit.sh"

    if grep -q 'check_world_writable_paths' "$security_module" \
        && grep -q 'world_writable_entries' "$security_module"; then
        record_pass "Security audit defines a world-writable sensitive-path scan"
    else
        record_fail "Security audit misses the world-writable sensitive-path scan"
    fi

    if grep -q -- '-xdev' "$security_module" \
        && grep -q -- '-maxdepth' "$security_module" \
        && grep -q -- '! -type l' "$security_module" \
        && grep -q -- '-perm -1000' "$security_module"; then
        record_pass "World-writable scan is bounded and skips symlinks/sticky dirs"
    else
        record_fail "World-writable scan bounds or exclusions are missing"
    fi

    if grep -q 'KNOWNSTATE_SECURITY_WORLD_WRITABLE_OK' "$security_module" \
        && grep -q 'KNOWNSTATE_SECURITY_WORLD_WRITABLE"' "$security_module"; then
        record_pass "World-writable findings emit registered catalog IDs"
    else
        record_fail "World-writable findings are not registered with the catalog"
    fi

    local workdir shared output
    workdir=$(mktemp -d "/tmp/knownstate_worldwritable.XXXXXX")
    shared=$(mktemp "/tmp/knownstate_secfindings.XXXXXX")

    printf 'world-writable\n' > "$workdir/world.txt"
    chmod 666 "$workdir/world.txt"
    printf 'owner-only\n' > "$workdir/private.txt"
    chmod 644 "$workdir/private.txt"
    mkdir -p "$workdir/shared" "$workdir/drop"
    chmod 0777 "$workdir/shared"
    chmod 1777 "$workdir/drop"
    ln -sfn "$workdir/world.txt" "$workdir/link.txt"

    output=$(KNOWNSTATE_SECURITY_NO_AUTORUN=1 \
        KNOWNSTATE_SHARED_FINDINGS_FILE="$shared" \
        bash -c 'source "$1"; world_writable_entries "$2"' \
        _ "$security_module" "$workdir" 2>/dev/null || true)

    if [[ "$output" == *"$workdir/world.txt"* ]] \
        && [[ "$output" == *"$workdir/shared"* ]] \
        && [[ "$output" != *"$workdir/private.txt"* ]] \
        && [[ "$output" != *"$workdir/drop"* ]] \
        && [[ "$output" != *"$workdir/link.txt"* ]]; then
        record_pass "World-writable helper flags unsafe entries and ignores safe ones"
    else
        record_fail "World-writable helper misclassified fixtures: $output"
    fi

    chmod -R u+rwX "$workdir" 2>/dev/null || true
    rm -rf -- "$workdir" "$shared"
}

# ------------------------------------------------------------
# 13. Benign-noise filters & stable journal sorting
# ------------------------------------------------------------

test_noise_filters() {
    section "13. Noise Filters & Stable Sorting"

    local settings_config="$KNOWNSTATE_ROOT/config/settings.conf"
    local boot_script="$KNOWNSTATE_ROOT/modules/boot/boot_audit.sh"
    local storage_script="$KNOWNSTATE_ROOT/modules/storage/storage_audit.sh"

    local setting
    for setting in IGNORED_BOOT_UNITS IGNORED_JOURNAL_REGEX LARGE_FILE_EXCLUDE_PATHS; do
        if grep -q "^${setting}=" "$settings_config"; then
            record_pass "${setting} is defined in settings.conf"
        else
            record_fail "${setting} missing from settings.conf"
        fi
    done

    if grep -q 'LC_ALL=C sort -u' "$boot_script"; then
        record_pass "Journal signatures sort under LC_ALL=C for comm"
    else
        record_fail "Journal signatures do not force LC_ALL=C sorting"
    fi

    local investigate_script="$KNOWNSTATE_ROOT/modules/investigate/investigate.sh"

    if grep -q 'IGNORED_JOURNAL_REGEX' "$investigate_script" \
        && grep -q -- '-o cat' "$investigate_script"; then
        record_pass "Investigate filters journal noise and groups message signatures"
    else
        record_fail "Investigate ignores the journal noise filter"
    fi

    local maintenance_script="$KNOWNSTATE_ROOT/modules/maintenance/maintenance_audit.sh"
    local updates_severity

    updates_severity=$(python3 - "$KNOWNSTATE_ROOT/config/diagnostic_catalog.json" <<'PY'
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

    if grep -q 'record_finding "INFO" "KNOWNSTATE_UPDATES_AVAILABLE"' "$maintenance_script" \
        && [[ "$updates_severity" == "INFO" ]]; then
        record_pass "Pending package upgrades are INFO, not a priority finding"
    else
        record_fail "Pending package upgrades are not wired as INFO"
    fi

    if (
        KNOWNSTATE_BOOT_AUDIT_NO_AUTORUN=1
        KNOWNSTATE_STORAGE_AUDIT_NO_AUTORUN=1
        source "$boot_script"
        source "$storage_script"

        sample_log=$'Bluetooth: hci0: SDP record\nGtkStyleContext: theme warning\nstorage: real error line'

        IGNORED_JOURNAL_REGEX=""
        [[ "$(printf '%s\n' "$sample_log" | strip_ignored_journal_noise)" == "$sample_log" ]] || exit 1

        IGNORED_JOURNAL_REGEX='Bluetooth: hci[0-9]+:|GtkStyleContext'
        [[ "$(printf '%s\n' "$sample_log" | strip_ignored_journal_noise)" == "storage: real error line" ]] || exit 2

        IGNORED_BOOT_UNITS=""
        unit_is_ignored "apport-autoreport.service" && exit 3

        IGNORED_BOOT_UNITS="foo.service, apport-autoreport.service"
        unit_is_ignored "apport-autoreport.service" || exit 4
        unit_is_ignored "bar.service" && exit 5

        LARGE_FILE_EXCLUDE_PATHS=""
        mapfile -t exclusion_probe < <(large_file_exclusions)
        [[ ${#exclusion_probe[@]} -eq 1 && "${exclusion_probe[0]}" == "$HOME/.cache/*" ]] || exit 6

        LARGE_FILE_EXCLUDE_PATHS="$HOME/snap/*:$HOME/Desktop/backup.img"
        mapfile -t exclusion_probe < <(large_file_exclusions)
        [[ ${#exclusion_probe[@]} -eq 3 && "${exclusion_probe[2]}" == "$HOME/Desktop/backup.img" ]] || exit 7
    ) >/dev/null 2>&1; then
        record_pass "Noise filters are inert when empty and strip noise when configured"
    else
        record_fail "Noise filters mishandle empty or configured settings"
    fi
}

# ------------------------------------------------------------
# 14. Plain-text mirror & repository tree sync
# ------------------------------------------------------------

test_txt_mirror_sync() {
    section "14. Plain-Text Mirror & Tree Sync"

    local sync_script="$KNOWNSTATE_ROOT/scripts/sync_txt_mirror.sh"

    if [[ -x "$sync_script" ]]; then
        record_pass "Mirror sync helper is executable"
    else
        record_fail "Mirror sync helper is not executable"
    fi

    if bash "$sync_script" --bogus >/dev/null 2>&1; then
        record_fail "Mirror sync helper accepted an unknown option"
    else
        record_pass "Mirror sync helper rejects unknown options"
    fi

    # A GitHub source tarball or zip extract has no .git directory, so there
    # is no tracked set to compare against; drift stays strictly enforced
    # whenever the repository metadata is present.
    if is_work_tree; then
        if bash "$sync_script" --check >/dev/null 2>&1; then
            record_pass "Plain-text mirror and repository tree are in sync"
        else
            record_fail "Plain-text mirror or repository tree is stale (run scripts/sync_txt_mirror.sh)"
        fi
    else
        record_pass "Skipped git mirror drift check (not a Git work tree)"
    fi
}

# ------------------------------------------------------------
# 15. CLI argument validation & exit-code contract
# ------------------------------------------------------------

test_cli_argument_contract() {
    section "15. CLI Argument Validation & Exit Codes"

    local module script
    local actions="$KNOWNSTATE_ROOT/modules/maintenance/maintenance_actions.sh"
    local overview="$KNOWNSTATE_ROOT/modules/overview/overview.sh"
    local investigate="$KNOWNSTATE_ROOT/modules/investigate/investigate.sh"
    local maintenance_audit="$KNOWNSTATE_ROOT/modules/maintenance/maintenance_audit.sh"

    # Return the command's exit status so every expectation stays explicit.
    probe() {
        local status=0
        "$@" >/dev/null 2>&1 || status=$?
        printf '%s' "$status"
    }

    for module in health network packages security storage boot maintenance_audit; do
        case "$module" in
            health) script="$KNOWNSTATE_ROOT/modules/health/health_check.sh" ;;
            network) script="$KNOWNSTATE_ROOT/modules/network/network_audit.sh" ;;
            packages) script="$KNOWNSTATE_ROOT/modules/packages/package_audit.sh" ;;
            security) script="$KNOWNSTATE_ROOT/modules/security/security_audit.sh" ;;
            storage) script="$KNOWNSTATE_ROOT/modules/storage/storage_audit.sh" ;;
            boot) script="$KNOWNSTATE_ROOT/modules/boot/boot_audit.sh" ;;
            maintenance_audit) script="$maintenance_audit" ;;
        esac

        if [[ "$(probe bash "$script" --unexpected)" == "2" ]]; then
            record_pass "$(basename "$script") rejects unexpected arguments with exit 2"
        else
            record_fail "$(basename "$script") did not reject unexpected arguments"
        fi
    done

    if [[ "$(probe bash "$actions" no-such-action)" == "2" ]]; then
        record_pass "maintenance_actions rejects unknown actions with exit 2"
    else
        record_fail "maintenance_actions did not reject unknown actions"
    fi

    if [[ "$(probe bash "$overview" --unexpected)" == "2" ]]; then
        record_pass "overview rejects unknown subcommands with exit 2"
    else
        record_fail "overview did not reject unknown subcommands"
    fi

    if [[ "$(probe bash "$overview" --help)" == "0" ]]; then
        record_pass "overview --help exits 0"
    else
        record_fail "overview --help did not exit 0"
    fi

    if [[ "$(probe bash "$investigate" no-such-topic)" == "2" ]]; then
        record_pass "investigate rejects unknown topics with exit 2"
    else
        record_fail "investigate did not reject unknown topics"
    fi

    if [[ "$(probe bash "$investigate" KNOWNSTATE_NOT_A_REGISTERED_ID)" == "1" ]]; then
        record_pass "investigate keeps exit 1 for unknown Finding IDs"
    else
        record_fail "investigate unknown Finding ID did not exit 1"
    fi

    if [[ "$(probe bash "$KNOWNSTATE_ROOT/knownstate" no-such-command)" == "2" ]]; then
        record_pass "knownstate rejects unknown commands with exit 2"
    else
        record_fail "knownstate did not reject unknown commands"
    fi

    local help_output
    help_output=$(bash "$maintenance_audit" help 2>&1)
    if [[ "$help_output" == *"KNOWNSTATE MAINTENANCE AUDIT"* ]]; then
        record_pass "maintenance audit help prints usage without auditing"
    else
        record_fail "maintenance audit help did not print its usage"
    fi
}

# ------------------------------------------------------------
# 16. Report capture & compact terminal digest
# ------------------------------------------------------------

test_report_terminal_digest() {
    section "16. Report Capture & Compact Terminal Digest"

    local reports_dir="$KNOWNSTATE_REPORTS_DIR"
    local security_script="$KNOWNSTATE_ROOT/modules/security/security_audit.sh"
    local maintenance_script="$KNOWNSTATE_ROOT/modules/maintenance/maintenance_audit.sh"
    local engine="$KNOWNSTATE_FINDINGS_ENGINE"
    local catalog="$KNOWNSTATE_CATALOG_FILE"

    local before after report_file output status line_count

    expect_status() {
        local expected="$1" label="$2"
        shift 2
        local actual=0
        "$@" >/dev/null 2>&1 || actual=$?
        if (( actual == expected )); then
            record_pass "$label"
        else
            record_fail "$label (exit $actual, expected $expected)"
        fi
    }

    expect_lines() {
        local expected="$1" label="$2"
        shift 2
        local actual=0 text=""
        text=$("$@" 2>&1) || actual=$?
        local lines
        lines=$(printf '%s\n' "$text" | wc -l)
        if (( actual == 0 )) && (( lines == expected )); then
            record_pass "$label"
        else
            record_fail "$label (exit $actual, $lines line(s))"
        fi
    }

    before=$(find "$reports_dir" -maxdepth 1 -name 'security_*.txt' | wc -l)
    output=$(bash "$security_script" 2>&1)
    status=$?
    after=$(find "$reports_dir" -maxdepth 1 -name 'security_*.txt' | wc -l)
    report_file=$(ls -1t "$reports_dir"/security_*.txt 2>/dev/null | head -n 1 || true)

    if (( status == 0 )) && (( after == before + 1 )) && [[ -n "$report_file" ]]; then
        record_pass "security default run saves reports/security_<stamp>.txt"
    else
        record_fail "security default run did not save its report (exit $status)"
    fi

    if [[ -n "$report_file" ]] && [[ -s "$report_file" ]] \
        && grep -q 'Superuser (UID 0) Accounts' "$report_file" \
        && grep -q 'Report saved to:' "$report_file"; then
        record_pass "saved security report keeps the complete audit body"
    else
        record_fail "saved security report is incomplete"
    fi

    if [[ "$output" == *"KNOWNSTATE SECURITY AUDIT"* ]] \
        && [[ "$output" == *"CONCERNS ("* ]] \
        && [[ "$output" == *"Full detail: knownstate security --full"* ]] \
        && [[ "$output" != *"Superuser (UID 0) Accounts"* ]]; then
        record_pass "security terminal shows the compact digest only"
    else
        record_fail "security terminal output is not compact"
    fi

    output=$(bash "$security_script" --quiet 2>&1)
    status=$?
    line_count=$(printf '%s\n' "$output" | wc -l)
    if (( status == 0 )) && (( line_count == 2 )) \
        && [[ "$output" == "KNOWNSTATE SECURITY AUDIT: "* ]] \
        && [[ "$output" == *"Report: "* ]]; then
        record_pass "security --quiet prints counts and the report path only"
    else
        record_fail "security --quiet printed $line_count line(s): $output"
    fi

    output=$(bash "$security_script" --full 2>&1)
    status=$?
    if (( status == 0 )) && [[ "$output" == *"Superuser (UID 0) Accounts"* ]] \
        && [[ "$output" == *"Report saved to:"* ]]; then
        record_pass "security --full streams the complete saved report"
    else
        record_fail "security --full did not stream the full report"
    fi

    expect_status 2 "security rejects unknown flags with exit 2" \
        bash "$security_script" --bogus
    expect_status 0 "security --help exits 0" \
        bash "$security_script" --help

    local guard_findings guard_before guard_after guard_output
    guard_before=$(find "$reports_dir" -maxdepth 1 -name 'security_*.txt' | wc -l)
    guard_findings=$(mktemp "/tmp/knownstate_overview_guard.XXXXXX")
    guard_output=$(KNOWNSTATE_OVERVIEW_MODE=1 \
        KNOWNSTATE_SHARED_FINDINGS_FILE="$guard_findings" \
        bash "$security_script" 2>&1)
    guard_after=$(find "$reports_dir" -maxdepth 1 -name 'security_*.txt' | wc -l)

    if (( guard_after == guard_before )) \
        && [[ "$guard_output" == *"Superuser (UID 0) Accounts"* ]] \
        && [[ "$guard_output" == *"World-Writable Files in Sensitive Paths"* ]]; then
        record_pass "overview mode writes no standalone security report"
    else
        record_fail "overview mode changed the security report contract"
    fi
    rm -f -- "$guard_findings"

    before=$(find "$reports_dir" -maxdepth 1 -name 'maintenance_*.txt' | wc -l)
    output=$(bash "$maintenance_script" 2>&1)
    status=$?
    after=$(find "$reports_dir" -maxdepth 1 -name 'maintenance_*.txt' | wc -l)
    report_file=$(ls -1t "$reports_dir"/maintenance_*.txt 2>/dev/null | head -n 1 || true)

    if (( status == 0 )) && (( after == before + 1 )) \
        && [[ -s "$report_file" ]] \
        && grep -q 'APT Package Cache Size' "$report_file"; then
        record_pass "maintenance default run saves its complete report"
    else
        record_fail "maintenance default run did not save its report"
    fi

    output=$(bash "$maintenance_script" --quiet 2>&1)
    status=$?
    line_count=$(printf '%s\n' "$output" | wc -l)
    if (( status == 0 )) && (( line_count == 2 )) \
        && [[ "$output" == "KNOWNSTATE MAINTENANCE AUDIT: "* ]]; then
        record_pass "maintenance --quiet prints two lines"
    else
        record_fail "maintenance --quiet printed $line_count line(s)"
    fi

    expect_status 2 "maintenance rejects unknown flags with exit 2" \
        bash "$maintenance_script" --bogus

    expect_lines 2 "knownstate maintenance --quiet routes to the audit" \
        bash "$KNOWNSTATE_ROOT/knownstate" maintenance --quiet
    expect_lines 2 "knownstate overview run --quiet prints two lines" \
        bash "$KNOWNSTATE_ROOT/knownstate" overview run --quiet

    local synthetic compact_digest quiet_digest
    synthetic=$(mktemp "/tmp/knownstate_digest.XXXXXX")
    cat > "$synthetic" <<'EOF'
2026-01-01 00:00:00	selftest	PASS	KNOWNSTATE_DISK_SPACE_OK	Synthetic pass
2026-01-01 00:00:00	selftest	WARN	KNOWNSTATE_SERVICE_FAILURE	Synthetic unit failure	unit=demo.service	UNIT=demo.service
2026-01-01 00:00:00	selftest	NOTICE	KNOWNSTATE_APT_CACHE_LARGE	Synthetic cache notice
EOF

    compact_digest=$(python3 "$engine" render-digest compact "$synthetic" \
        "$catalog" "/tmp/knownstate_digest_report.txt" "KNOWNSTATE TEST" \
        "knownstate test --full" 2>&1 || true)

    if [[ "$compact_digest" == *"CONCERNS (2)"* ]] \
        && [[ "$compact_digest" == *"[WARN] KNOWNSTATE_SERVICE_FAILURE (selftest)"* ]] \
        && [[ "$compact_digest" == *"→ systemctl restart demo.service"* ]] \
        && [[ "$compact_digest" == *"Full detail: knownstate test --full"* ]]; then
        record_pass "compact digest lists concerns with fix hints"
    else
        record_fail "compact digest output incomplete: $compact_digest"
    fi

    quiet_digest=$(python3 "$engine" render-digest quiet "$synthetic" \
        "$catalog" "/tmp/knownstate_digest_report.txt" "KNOWNSTATE TEST" "" 2>&1 || true)
    line_count=$(printf '%s\n' "$quiet_digest" | wc -l)

    if (( line_count == 2 )) \
        && [[ "$quiet_digest" == "KNOWNSTATE TEST: REVIEW"* ]] \
        && [[ "$quiet_digest" == *"Report: /tmp/knownstate_digest_report.txt"* ]]; then
        record_pass "quiet digest prints counts and the report path only"
    else
        record_fail "quiet digest output unexpected: $quiet_digest"
    fi

    rm -f -- "$synthetic"
}

# ------------------------------------------------------------
# 17. Hardware health & thermal audits
# ------------------------------------------------------------

test_phase9_hardware_thermal() {
    section "17. Hardware Health & Thermal Audits"

    local hardware_script="$KNOWNSTATE_ROOT/modules/hardware/hardware_audit.sh"
    local settings_config="$KNOWNSTATE_ROOT/config/settings.conf"
    local overview_script="$KNOWNSTATE_ROOT/modules/overview/overview.sh"

    if grep -q '^TEMP_WARN_C=80$' "$settings_config" \
        && grep -q '^TEMP_CRIT_C=95$' "$settings_config" \
        && grep -q 'TEMP_WARN_C' "$hardware_script" \
        && grep -q 'TEMP_CRIT_C' "$hardware_script"; then
        record_pass "Thermal thresholds are configurable and used by hardware audit"
    else
        record_fail "Thermal thresholds are not wired through settings"
    fi

    if grep -q '^init_findings "hardware"$' "$hardware_script" \
        && grep -qE '^[[:space:]]*finalize_findings$' "$hardware_script"; then
        record_pass "Hardware audit uses the unified findings lifecycle"
    else
        record_fail "Hardware audit lacks the findings lifecycle"
    fi

    if grep -q 'modules/hardware/hardware_audit.sh' "$overview_script"; then
        record_pass "Overview runs the hardware audit automatically"
    else
        record_fail "Overview does not run the hardware audit"
    fi

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         mapfile -t synthetic_readings < <(thermal_sensor_readings \
             $'coretemp-isa-0000\nPackage id 0:  +63.0°C  (high = +100.0°C, crit = +100.0°C)\nCore 0:        +61.0°C  (high = +100.0°C, crit = +100.0°C)\ntemp1: N/A  (high = +100.0°C, crit = +100.0°C)\ntemp2: N/A(high = +100.0°C, crit = +100.0°C)\ntemp3:        +45.0°C')
         [[ ${#synthetic_readings[@]} -eq 3 ]] || exit 1
         [[ "${synthetic_readings[0]}" == "63" ]] || exit 2
         [[ "${synthetic_readings[1]}" == "61" ]] || exit 3
         peak=$(printf '%s\n' "${synthetic_readings[@]}" | thermal_peak)
         [[ "$peak" == "63" ]] || exit 4
    ) >/dev/null 2>&1; then
        record_pass "sensors parsing keeps live readings, not the high/crit columns"
    else
        record_fail "sensors parsing took a threshold or missed a reading"
    fi

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         [[ "$(thermal_severity 62)" == $'PASS\tKNOWNSTATE_THERMAL_OK\tPeak temperature 62°C is below 80°C' ]] || exit 13
         [[ "$(thermal_severity "$TEMP_WARN_C")" == $'WARN\tKNOWNSTATE_THERMAL_HIGH\tPeak temperature is 80°C (warning threshold 80°C)' ]] || exit 14
         [[ "$(thermal_severity "$TEMP_CRIT_C")" == $'CRITICAL\tKNOWNSTATE_THERMAL_CRITICAL\tPeak temperature is 95°C (critical threshold 95°C)' ]] || exit 15
    ) >/dev/null 2>&1; then
        record_pass "Thermal thresholds map to PASS/WARN/CRITICAL at the boundaries"
    else
        record_fail "Thermal threshold severity mapping is wrong"
    fi

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         command_exists() { [[ "$1" == "sensors" ]]; }
         sensors() { printf 'Adapter: ISA adapter\n'; }
         thermal_zone_readings() { printf '58\n'; }
         mapfile -t fallback_readings < <(thermal_readings)
         [[ ${#fallback_readings[@]} -eq 1 ]] || exit 23
         [[ "${fallback_readings[0]}" == "58" ]] || exit 24
    ) >/dev/null 2>&1; then
        record_pass "thermal_readings falls back to sysfs when sensors is silent"
    else
        record_fail "thermal_readings does not fall back to sysfs"
    fi

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         mapfile -t decimal_readings < <(thermal_sensor_readings \
             $'Package id 0: +62.5°C  (high = +100.0°C, crit = +100.0°C)\ntemp1 (CPU): +70.0°C\ntemp2: +95.5°C')
         [[ ${#decimal_readings[@]} -eq 3 ]] || exit 26
         [[ "${decimal_readings[0]}" == "62" ]] || exit 27
         [[ "${decimal_readings[1]}" == "70" ]] || exit 28
         [[ "${decimal_readings[2]}" == "95" ]] || exit 29
    ) >/dev/null 2>&1; then
        record_pass "Decimal readings normalize to whole degrees and keep labels"
    else
        record_fail "Decimal readings are dropped or misparsed"
    fi

    local severity_findings
    severity_findings=$(mktemp "/tmp/knownstate_hardware_severity.XXXXXX")

    if ( KNOWNSTATE_SHARED_FINDINGS_FILE="$severity_findings"
         KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"
         init_findings hardware
         thermal_readings() { printf '90\n'; }
         check_thermal_sensors
         thermal_readings() { printf '96\n'; }
         check_thermal_sensors
         finalize_findings
    ) >/dev/null 2>&1 \
        && grep -q 'KNOWNSTATE_THERMAL_HIGH' "$severity_findings" \
        && grep -q 'KNOWNSTATE_THERMAL_CRITICAL' "$severity_findings"; then
        record_pass "WARN and CRITICAL peaks record their own findings end-to-end"
    else
        record_fail "WARN/CRITICAL branch does not record its finding"
    fi
    rm -f -- "$severity_findings"

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         zone_root=$(mktemp -d "/tmp/knownstate_thermal.XXXXXX")
         mkdir -p "$zone_root/thermal_zone0" "$zone_root/thermal_zone1"
         printf '64000\n' > "$zone_root/thermal_zone0/temp"
         printf '71000\n' > "$zone_root/thermal_zone1/temp"
         mapfile -t zone_readings < <(thermal_zone_readings "$zone_root")
         rm -rf -- "$zone_root"

         [[ ${#zone_readings[@]} -eq 2 ]] || exit 5
         peak=$(printf '%s\n' "${zone_readings[@]}" | thermal_peak)
         [[ "$peak" == "71" ]] || exit 6
    ) >/dev/null 2>&1; then
        record_pass "sysfs thermal fallback converts millidegrees to degrees"
    else
        record_fail "sysfs thermal fallback is broken"
    fi

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         journal_has_entries $'-- No entries --\n' && exit 16
         journal_has_entries $'-- Journal begins at Mon 2026-12-05\n' && exit 17
         journal_has_entries '' && exit 18
         journal_has_entries 'kernel: real line' || exit 22
    ) >/dev/null 2>&1; then
        record_pass "journal_has_entries rejects hint-only logs and accepts real lines"
    else
        record_fail "journal_has_entries misjudges empty or hint-only logs"
    fi

    local failed_journal_findings
    failed_journal_findings=$(mktemp "/tmp/knownstate_hardware_journal.XXXXXX")

    if ( KNOWNSTATE_SHARED_FINDINGS_FILE="$failed_journal_findings"
         KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"
         init_findings hardware
         command_exists() { [[ "$1" == "journalctl" ]]; }
         journalctl() { return 1; }
         check_thermal_throttling
         finalize_findings
    ) >/dev/null 2>&1 \
        && grep -q 'KNOWNSTATE_THERMAL_UNAVAILABLE' "$failed_journal_findings" \
        && ! grep -q 'KNOWNSTATE_THERMAL_THROTTLE_NONE' "$failed_journal_findings"; then
        record_pass "A failed kernel-log read is INFO, not a false no-throttling PASS"
    else
        record_fail "A failed kernel-log read reports a false PASS or nothing"
    fi
    rm -f -- "$failed_journal_findings"

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         match_count=$(printf '%s\n' \
             'CPU0: Package temperature above threshold, cpu clock throttled' \
             'thermal thermal_zone0: throttling' \
             'usb 1-1: new high-speed USB device' \
             | thermal_throttle_signatures | wc -l)
         [[ "$match_count" == "2" ]] || exit 7
         no_match=$(printf '%s\n' 'usb 1-1: new high-speed USB device' \
             | thermal_throttle_signatures | wc -l)
         [[ "$no_match" == "0" ]] || exit 8
    ) >/dev/null 2>&1; then
        record_pass "Kernel throttling filter matches only real throttling lines"
    else
        record_fail "Kernel throttling filter is too broad or too narrow"
    fi

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         passed='SMART overall-health self-assessment test result: PASSED'
         failed='SMART overall-health self-assessment test result: FAILED!'
         denied='Smartctl open device: /dev/sda failed: Permission denied'
         scsi='SMART Health Status: OK'

         [[ "$(smart_health_state "$passed")" == "ok" ]] || exit 9
         [[ "$(smart_health_state "$failed")" == "fail" ]] || exit 10
         [[ "$(smart_health_state "$denied")" == "unavailable" ]] || exit 11
         [[ "$(smart_health_state "$scsi")" == "ok" ]] || exit 12
    ) >/dev/null 2>&1; then
        record_pass "SMART health parses pass, fail, and permission-denied output"
    else
        record_fail "SMART health parsing misclassifies smartctl output"
    fi

    local smart_findings
    smart_findings=$(mktemp "/tmp/knownstate_hardware_smart.XXXXXX")

    if ( KNOWNSTATE_SHARED_FINDINGS_FILE="$smart_findings"
         KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"
         init_findings hardware
         command_exists() { [[ "$1" == "smartctl" ]]; }
         physical_block_devices() { printf '/dev/sda\n/dev/sdb\n'; }
         smartctl_health_output() {
             case "$1" in
                 /dev/sda) printf 'SMART overall-health self-assessment test result: PASSED\n' ;;
                 *) printf 'Smartctl open device: %s failed: Permission denied\n' "$1" ;;
             esac
         }
         check_drive_smart
         finalize_findings
    ) >/dev/null 2>&1 \
        && grep -q 'KNOWNSTATE_SMART_HEALTH_OK' "$smart_findings" \
        && grep -q 'KNOWNSTATE_SMART_UNAVAILABLE' "$smart_findings" \
        && ! grep -q 'KNOWNSTATE_SMART_HEALTH_FAIL' "$smart_findings"; then
        record_pass "Mixed SMART states emit both PASS and INFO findings"
    else
        record_fail "An unreadable drive is hidden behind a passing or failing one"
    fi
    rm -f -- "$smart_findings"

    if ( KNOWNSTATE_HARDWARE_NO_AUTORUN=1
         source "$hardware_script"

         mapfile -t disk_paths < <(printf '%s\n' 'sda disk' 'sda1 part' \
             'nvme10n1 disk' 'sr0 rom' 'zram0 disk' 'nbd0 disk' \
             'mmcblk0 disk' 'mmcblk0boot0 disk' 'mmcblk0rpmb disk' \
             | disk_device_paths)
         [[ ${#disk_paths[@]} -eq 3 ]] || exit 19
         [[ "${disk_paths[0]}" == "/dev/sda" ]] || exit 20
         [[ "${disk_paths[1]}" == "/dev/nvme10n1" ]] || exit 21
         [[ "${disk_paths[2]}" == "/dev/mmcblk0" ]] || exit 25
    ) >/dev/null 2>&1; then
        record_pass "lsblk device mapping keeps whole disks and skips partitions"
    else
        record_fail "lsblk device mapping includes partitions or misses disks"
    fi

    if grep -q -- 'sudo -n smartctl' "$hardware_script" \
        && ! grep -qE '^[[:space:]]*sudo smartctl' "$hardware_script" \
        && grep -q 'Permission denied' "$hardware_script"; then
        record_pass "SMART check only escalates non-interactively"
    else
        record_fail "SMART check may prompt for a sudo password"
    fi

    local reports_dir="$KNOWNSTATE_REPORTS_DIR"
    local guard_before guard_after guard_findings guard_output

    guard_before=$(find "$reports_dir" -maxdepth 1 -name 'hardware_*.txt' | wc -l)
    guard_findings=$(mktemp "/tmp/knownstate_hardware_guard.XXXXXX")
    guard_output=$(KNOWNSTATE_OVERVIEW_MODE=1 \
        KNOWNSTATE_SHARED_FINDINGS_FILE="$guard_findings" \
        bash "$hardware_script" 2>&1)
    guard_after=$(find "$reports_dir" -maxdepth 1 -name 'hardware_*.txt' | wc -l)

    if (( guard_after == guard_before )) \
        && [[ "$guard_output" == *"Thermal Sensors"* ]] \
        && [[ "$guard_output" == *"Drive SMART Health"* ]]; then
        record_pass "Overview mode writes no standalone hardware report"
    else
        record_fail "Overview mode changed the hardware report contract"
    fi
    rm -f -- "$guard_findings"

    local probe_status
    probe_status() {
        local status=0
        "$@" >/dev/null 2>&1 || status=$?
        printf '%s' "$status"
    }

    if [[ "$(probe_status bash "$hardware_script" --bogus)" == "2" ]] \
        && [[ "$(probe_status bash "$hardware_script" --help)" == "0" ]]; then
        record_pass "hardware rejects unknown flags (2) and help exits 0"
    else
        record_fail "hardware CLI argument contract is broken"
    fi

    local report_dir="$KNOWNSTATE_REPORTS_DIR"
    local quiet_output quiet_lines report_file

    quiet_output=$(bash "$hardware_script" --quiet 2>&1)
    quiet_lines=$(printf '%s\n' "$quiet_output" | wc -l)
    report_file=$(ls -1t "$report_dir"/hardware_*.txt 2>/dev/null | head -n 1 || true)

    if [[ "$quiet_lines" == "2" ]] \
        && [[ -s "$report_file" ]] \
        && [[ "$quiet_output" == "KNOWNSTATE HARDWARE & THERMAL AUDIT: "* ]]; then
        record_pass "hardware --quiet prints two lines and saves the report"
    else
        record_fail "hardware --quiet printed $quiet_lines line(s)"
    fi
}

# ------------------------------------------------------------
# 18. Report capture parity for every standalone audit
# ------------------------------------------------------------

test_report_capture_parity() {
    section "18. Standalone Report Capture Parity"

    local reports_dir="$KNOWNSTATE_REPORTS_DIR"
    local entry name script marker title
    local before after status output report_file line_count
    local sandbox_home=""

    local -a modules=(
        "health|$KNOWNSTATE_ROOT/modules/health/health_check.sh|System Overview|KNOWNSTATE SYSTEM HEALTH AUDIT"
        "boot|$KNOWNSTATE_ROOT/modules/boot/boot_audit.sh|System Boot Timing|KNOWNSTATE BOOT & KERNEL AUDIT"
        "network|$KNOWNSTATE_ROOT/modules/network/network_audit.sh|Network Interfaces & Default Gateway|KNOWNSTATE NETWORK AUDIT"
        "storage|$KNOWNSTATE_ROOT/modules/storage/storage_audit.sh|Mounted Filesystem Overview|KNOWNSTATE STORAGE AUDIT"
        "packages|$KNOWNSTATE_ROOT/modules/packages/package_audit.sh|Package Database Integrity|KNOWNSTATE PACKAGES AUDIT"
    )

    sandbox_home=$(mktemp -d "/tmp/knownstate_capture_home.XXXXXX")

    for entry in "${modules[@]}"; do
        IFS='|' read -r name script marker title <<< "$entry"

        local -a run_env=()
        [[ "$name" == "storage" ]] && run_env=(HOME="$sandbox_home")

        before=$(find "$reports_dir" -maxdepth 1 -name "${name}_*.txt" | wc -l)
        output=$(env "${run_env[@]}" bash "$script" 2>&1)
        status=$?
        after=$(find "$reports_dir" -maxdepth 1 -name "${name}_*.txt" | wc -l)
        report_file=$(ls -1t "$reports_dir"/"${name}"_*.txt 2>/dev/null | head -n 1 || true)

        if (( status == 0 )) && (( after == before + 1 )) \
            && [[ -s "$report_file" ]] \
            && grep -qF "$marker" "$report_file" \
            && grep -q 'Report saved to:' "$report_file"; then
            record_pass "$name default run saves reports/${name}_<stamp>.txt"
        else
            record_fail "$name default run did not save its report (exit $status)"
        fi

        if [[ "$output" == *"$title"* ]] \
            && [[ "$output" == *"CONCERNS ("* ]] \
            && [[ "$output" == *"Full detail: knownstate $name --full"* ]] \
            && [[ "$output" != *"$marker"* ]]; then
            record_pass "$name terminal shows the compact digest only"
        else
            record_fail "$name terminal output is not compact"
        fi

        output=$(env "${run_env[@]}" bash "$script" --quiet 2>&1)
        status=$?
        line_count=$(printf '%s\n' "$output" | wc -l)
        if (( status == 0 )) && (( line_count == 2 )) \
            && [[ "$output" == "$title: "* ]] \
            && [[ "$output" == *"Report: "* ]]; then
            record_pass "$name --quiet prints counts and the report path only"
        else
            record_fail "$name --quiet printed $line_count line(s): $output"
        fi

        output=$(env "${run_env[@]}" bash "$script" --full 2>&1)
        status=$?
        if (( status == 0 )) \
            && [[ "$output" == *"$marker"* ]] \
            && [[ "$output" == *"Report saved to:"* ]]; then
            record_pass "$name --full streams the complete saved report"
        else
            record_fail "$name --full did not stream the full report"
        fi

        local probe_status=0
        env "${run_env[@]}" bash "$script" --bogus >/dev/null 2>&1 || probe_status=$?
        local help_status=0
        env "${run_env[@]}" bash "$script" --help >/dev/null 2>&1 || help_status=$?
        if (( probe_status == 2 )) && (( help_status == 0 )); then
            record_pass "$name rejects unknown flags (2) and help exits 0"
        else
            record_fail "$name CLI argument contract is broken"
        fi

        before=$(find "$reports_dir" -maxdepth 1 -name "${name}_*.txt" | wc -l)
        local guard_findings
        guard_findings=$(mktemp "/tmp/knownstate_${name}_guard.XXXXXX")
        output=$(KNOWNSTATE_OVERVIEW_MODE=1 KNOWNSTATE_SHARED_FINDINGS_FILE="$guard_findings" \
            env "${run_env[@]}" bash "$script" 2>&1)
        status=$?
        after=$(find "$reports_dir" -maxdepth 1 -name "${name}_*.txt" | wc -l)

        if (( status == 0 )) && (( after == before )) \
            && [[ "$output" == *"$marker"* ]]; then
            record_pass "$name overview mode writes no standalone report"
        else
            record_fail "$name overview-mode guard changed the report contract"
        fi
        rm -f -- "$guard_findings"
    done

    rm -rf -- "$sandbox_home"
}

# ------------------------------------------------------------
# 19. Scheduled report timers
# ------------------------------------------------------------

test_report_timers() {
    section "19. Scheduled Report Timers"

    local engine="$KNOWNSTATE_ROOT/lib/timer_engine.py"
    local timers_script="$KNOWNSTATE_ROOT/modules/timers/report_timers.sh"
    local pair keyword expected actual
    local output status sandbox
    local service_unit timer_unit first_systemctl

    for pair in \
        "hourly|*-*-* *:00:00" \
        "daily|*-*-* 06:00:00" \
        "weekly|Mon *-*-* 06:00:00" \
        "monthly|*-*-01 06:00:00"; do
        keyword="${pair%%|*}"
        expected="${pair#*|}"
        actual=$(python3 "$engine" to-oncalendar "$keyword" 2>/dev/null || true)
        if [[ "$actual" != "$expected" ]]; then
            record_fail "interval '$keyword' mapped to '$actual', expected '$expected'"
            return
        fi
    done
    record_pass "timer intervals map hourly/daily/weekly/monthly"

    actual=$(python3 "$engine" to-oncalendar "Mon..Fri *-*-* 07:00:00" 2>/dev/null || true)
    if [[ "$actual" == "Mon..Fri *-*-* 07:00:00" ]]; then
        record_pass "custom OnCalendar expressions are preserved"
    else
        record_fail "custom OnCalendar expression changed to '$actual'"
    fi

    local bad_status=0
    python3 "$engine" to-oncalendar "not-a-schedule" >/dev/null 2>&1 || bad_status=$?
    local empty_status=0
    python3 "$engine" to-oncalendar "" >/dev/null 2>&1 || empty_status=$?
    if (( bad_status == 2 )) && (( empty_status == 2 )); then
        record_pass "invalid report intervals are rejected with exit 2"
    else
        record_fail "invalid report interval validation is broken"
    fi

    for pair in "overview|weekly" "health|daily" "duplicates|monthly"; do
        keyword="${pair%%|*}"
        expected="${pair#*|}"
        actual=$(python3 "$engine" default-interval "$keyword" 2>/dev/null || true)
        if [[ "$actual" != "$expected" ]]; then
            record_fail "default interval for '$keyword' is '$actual', expected '$expected'"
            return
        fi
    done
    record_pass "built-in default intervals match the documented schedule"

    # `%h` is only valid for the documented default install location; any
    # other checkout (relocated clone, tarball extract) must render the
    # resolved absolute root instead. Neither form may carry a personal path.
    local personal_home="/home/j""w"
    local expected_exec
    # render_service compares Path objects, which normalize a trailing slash;
    # normalize HOME the same way so the expectation matches the engine.
    if [[ "$KNOWNSTATE_ROOT" == "${HOME%/}/Knownstate" ]]; then
        expected_exec='ExecStart="%h/Knownstate/knownstate"'
    else
        expected_exec="ExecStart=\"$KNOWNSTATE_ROOT/knownstate\""
    fi

    service_unit=$(python3 "$engine" render-service overview \
        "$KNOWNSTATE_ROOT" "$HOME" 2>/dev/null || true)
    # A relocated checkout may itself live under the personal home; normalize
    # the resolved root before scanning so only an extra hardcoded home path
    # fails this guard.
    local service_public="${service_unit//$KNOWNSTATE_ROOT/<KNOWNSTATE_ROOT>}"
    if [[ "$service_unit" == *"Type=oneshot"* ]] \
        && [[ "$service_unit" == *"overview --quiet"* ]] \
        && [[ "$service_unit" == *"$expected_exec"* ]] \
        && [[ "$service_public" != *"$personal_home"* ]]; then
        record_pass "service units run the audit with --quiet and a portable path"
    else
        record_fail "service unit rendering is missing --quiet, uses the wrong root form, or hardcodes a home path"
    fi

    service_unit=$(python3 "$engine" render-service overview \
        "/opt/Knownstate" "$HOME" 2>/dev/null || true)
    if [[ "$service_unit" == *'ExecStart="/opt/Knownstate/knownstate"'* ]] \
        && [[ "$service_unit" != *'%h/Knownstate/knownstate'* ]]; then
        record_pass "service units point at a relocated KNOWNSTATE_ROOT"
    else
        record_fail "relocated service unit path is missing or still uses %h"
    fi

    timer_unit=$(python3 "$engine" render-timer overview weekly 2>/dev/null || true)
    if [[ "$timer_unit" == *"OnCalendar=Mon *-*-* 06:00:00"* ]] \
        && [[ "$timer_unit" == *"Persistent=true"* ]] \
        && [[ "$timer_unit" == *"Unit=knownstate-report-overview.service"* ]] \
        && [[ "$timer_unit" == *"WantedBy=timers.target"* ]]; then
        record_pass "timer units carry the calendar, unit, and persistence contract"
    else
        record_fail "timer unit rendering is incomplete"
    fi

    local report missing=()
    for report in overview health boot network storage security \
        packages maintenance hardware duplicates; do
        grep -q "^TIMER_INTERVAL_${report^^}=" \
            "$KNOWNSTATE_ROOT/config/settings.conf" || missing+=("$report")
    done
    if (( ${#missing[@]} == 0 )); then
        record_pass "settings.conf documents all ten timer interval keys"
    else
        record_fail "settings.conf is missing timer keys: ${missing[*]}"
    fi

    sandbox=$(mktemp -d "/tmp/knownstate_timers.XXXXXX")
    service_unit="$sandbox/knownstate-report-overview.service"
    timer_unit="$sandbox/knownstate-report-overview.timer"

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" enable overview 2>&1)
    status=$?
    first_systemctl=$(printf '%s\n' "$output" | grep '^systemctl --user ' | head -n 1)

    if (( status == 0 )) && [[ -f "$service_unit" ]] && [[ -f "$timer_unit" ]] \
        && grep -q 'overview --quiet' "$service_unit" \
        && grep -q 'OnCalendar=Mon \*-\*-\* 06:00:00' "$timer_unit" \
        && [[ "$first_systemctl" == "systemctl --user daemon-reload" ]]; then
        record_pass "timer enable renders both units and reloads before enabling"
    else
        record_fail "timer enable did not render or order its units correctly"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" interval overview hourly 2>&1)
    status=$?
    if (( status == 0 )) && grep -q 'OnCalendar=\*-\*-\* \*:00:00' "$timer_unit"; then
        record_pass "timer interval rewrites the calendar expression"
    else
        record_fail "timer interval did not update the calendar"
    fi

    local invalid_status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" interval overview not-a-schedule >/dev/null 2>&1 \
        || invalid_status=$?
    if (( invalid_status == 2 )); then
        record_pass "timer interval rejects invalid values with exit 2"
    else
        record_fail "timer interval accepted an invalid value (exit $invalid_status)"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" interval overview default 2>&1)
    status=$?
    if (( status == 0 )) \
        && grep -q 'OnCalendar=Mon \*-\*-\* 06:00:00' "$timer_unit"; then
        record_pass "timer interval default restores the configured schedule"
    else
        record_fail "timer interval default did not restore the schedule"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" interval overview "Mon..Fri *-*-* 07:00:00" 2>&1)
    status=$?
    if (( status == 0 )) \
        && grep -q 'OnCalendar=Mon..Fri \*-\*-\* 07:00:00' "$timer_unit"; then
        record_pass "timer interval stores a custom calendar expression"
    else
        record_fail "timer interval did not store the custom calendar"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" enable overview 2>&1)
    status=$?
    if (( status == 0 )) \
        && [[ "$output" == *"Timer already enabled"* ]] \
        && grep -q 'OnCalendar=Mon..Fri \*-\*-\* 07:00:00' "$timer_unit"; then
        record_pass "timer enable keeps a custom calendar while already enabled"
    else
        record_fail "timer enable rewrote a custom calendar while already enabled"
    fi

    KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" disable overview >/dev/null 2>&1

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" interval overview monthly 2>&1)
    status=$?
    if (( status == 0 )) && grep -q 'OnCalendar=\*-\*-01 06:00:00' "$timer_unit"; then
        record_pass "timer interval stores a custom calendar while disabled"
    else
        record_fail "timer interval did not store the custom calendar while disabled"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" enable overview 2>&1)
    status=$?
    if (( status == 0 )) \
        && grep -q 'OnCalendar=\*-\*-01 06:00:00' "$timer_unit" \
        && [[ "$output" == *"Enabled scheduled overview report (OnCalendar: *-*-01 06:00:00)"* ]]; then
        record_pass "timer enable preserves a custom calendar over the settings default"
    else
        record_fail "timer enable overwrote a custom calendar with the settings default"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" status 2>&1)
    status=$?
    if (( status == 0 )) \
        && [[ "$output" == *"KNOWNSTATE SCHEDULED REPORT TIMERS"* ]] \
        && [[ "$output" == *"overview"* ]] \
        && [[ "$output" == *"duplicates"* ]]; then
        record_pass "timer status lists every report type"
    else
        record_fail "timer status did not list the report types"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" disable overview 2>&1)
    status=$?
    if (( status == 0 )) && [[ -f "$timer_unit" ]] \
        && [[ "$output" == *"disable --now knownstate-report-overview.timer"* ]]; then
        record_pass "timer disable stops the timer and keeps its units"
    else
        record_fail "timer disable did not keep its units"
    fi

    output=$(KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" reset overview 2>&1)
    status=$?
    if (( status == 0 )) && [[ ! -f "$service_unit" ]] && [[ ! -f "$timer_unit" ]]; then
        record_pass "timer reset removes both unit files"
    else
        record_fail "timer reset left unit files behind"
    fi

    local second_reset_status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" reset overview >/dev/null 2>&1 || second_reset_status=$?
    local unknown_status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" enable no-such-report >/dev/null 2>&1 || unknown_status=$?
    local bogus_status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" --bogus >/dev/null 2>&1 || bogus_status=$?
    local help_status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$sandbox" KNOWNSTATE_TIMER_DRY_RUN=1 \
        bash "$timers_script" help >/dev/null 2>&1 || help_status=$?
    if (( second_reset_status == 0 )) && (( unknown_status == 2 )) \
        && (( bogus_status == 2 )) && (( help_status == 0 )); then
        record_pass "timer CLI is idempotent and rejects invalid input with exit 2"
    else
        record_fail "timer CLI argument contract is broken"
    fi

    rm -rf -- "$sandbox"
}

# ------------------------------------------------------------
# 20. Dual report retention
# ------------------------------------------------------------

test_report_retention() {
    section "20. Dual Report Retention"

    local engine="$KNOWNSTATE_ROOT/lib/report_retention.py"
    local sandbox reports settings output status count
    local before_count after_count auto clean clean_status
    local saved_reports saved_settings

    sandbox=$(mktemp -d "/tmp/knownstate_retention.XXXXXX")
    reports="$sandbox/reports"
    settings="$sandbox/settings.conf"
    mkdir -p "$reports"

    cat > "$settings" <<'EOF'
REPORT_RETENTION_DAYS=30
MAX_REPORTS_OVERVIEW=2
MAX_REPORTS_HEALTH=1
MAX_REPORTS_DUPLICATES=1
EOF

    touch "$reports/overview_20260101_000000_000000000.txt"
    touch "$reports/overview_20260101_000000_000000000.csv"
    touch "$reports/overview_20260102_000000_000000000.txt"
    touch "$reports/overview_20260103_000000_000000000.txt"
    touch "$reports/overview_20260104_000000_000000000.txt"
    touch "$reports/overview_notes.txt"
    touch "$reports/health_20260101_000000.txt"
    touch "$reports/health_20260102_000000.txt"
    touch "$reports/duplicates_20260101_000000_000000.txt"
    touch "$reports/duplicates_20260101_000000_000000.csv"
    touch "$reports/duplicates_20260102_000000_000000.txt"
    touch "$reports/diagnostics_20260101_000000.txt"

    output=$(python3 "$engine" select --reports-dir "$reports" --all \
        --settings "$settings" 2>&1)
    status=$?
    count=$(printf '%s\n' "$output" | grep -c . || true)

    if (( status == 0 )) && (( count == 6 )) \
        && grep -q 'overview_20260101_.*\.csv' <<< "$output" \
        && grep -q 'overview_20260101_.*\.txt' <<< "$output" \
        && grep -q 'overview_20260102_' <<< "$output" \
        && ! grep -q 'overview_20260103_' <<< "$output" \
        && ! grep -q 'overview_notes.txt' <<< "$output" \
        && grep -q 'health_20260101_' <<< "$output" \
        && ! grep -q 'health_20260102_' <<< "$output" \
        && grep -q 'duplicates_20260101_.*\.csv' <<< "$output" \
        && ! grep -q 'duplicates_20260102_' <<< "$output" \
        && ! grep -q 'diagnostics_' <<< "$output"; then
        record_pass "retention caps remove only the oldest paired reports per type"
    else
        record_fail "retention selection is incorrect: $output"
    fi

    output=$(python3 "$engine" select --reports-dir "$reports" \
        --type overview --max overview=0 --days 30 --settings "$settings" 2>&1)
    if [[ -z "$output" ]]; then
        record_pass "MAX_REPORTS_* = 0 disables count pruning"
    else
        record_fail "MAX_REPORTS_* = 0 still selected reports: $output"
    fi

    touch -d '40 days ago' "$reports/overview_20260103_000000_000000000.txt"
    touch "$reports/overview_20260103_000000_000000000.csv"
    touch -d '40 days ago' "$reports/overview_20260103_000000_000000000.csv"
    output=$(python3 "$engine" select --reports-dir "$reports" \
        --type overview --max overview=99 --days 30 --settings "$settings" 2>&1)
    if [[ "$output" == *"overview_20260103_000000_000000000.txt"* \
        && "$output" == *"overview_20260103_000000_000000000.csv"* ]]; then
        record_pass "age retention pairs .txt and .csv together"
    else
        record_fail "age retention did not select the paired files: $output"
    fi

    before_count=$(find "$reports" -type f | wc -l)
    output=$(python3 "$engine" prune --reports-dir "$reports" \
        --type duplicates --settings "$settings" --dry-run 2>&1)
    after_count=$(find "$reports" -type f | wc -l)
    if (( before_count == after_count )) && [[ "$output" == *"would-remove"* ]]; then
        record_pass "retention dry-run previews without deleting"
    else
        record_fail "retention dry-run changed files or printed no preview"
    fi

    python3 "$engine" prune --reports-dir "$reports" \
        --type duplicates --settings "$settings" >/dev/null 2>&1
    output=$(python3 "$engine" prune --reports-dir "$reports" \
        --type duplicates --settings "$settings" 2>&1)
    if [[ ! -e "$reports/duplicates_20260101_000000_000000.txt" ]] \
        && [[ ! -e "$reports/duplicates_20260101_000000_000000.csv" ]] \
        && [[ "$output" != *$'removed '* ]]; then
        record_pass "retention prune is paired and idempotent"
    else
        record_fail "retention prune left paired files or was not idempotent: $output"
    fi

    auto="$sandbox/auto"
    mkdir -p "$auto/reports"
    cp "$settings" "$auto/settings.conf"
    touch "$auto/reports/health_20260101_000000.txt"
    touch "$auto/reports/health_20260102_000000.txt"
    touch "$auto/reports/boot_20260101_000000.txt"

    saved_reports="$KNOWNSTATE_REPORTS_DIR"
    saved_settings="$KNOWNSTATE_SETTINGS_FILE"
    KNOWNSTATE_REPORTS_DIR="$auto/reports"
    KNOWNSTATE_SETTINGS_FILE="$auto/settings.conf"
    knownstate_prune_reports health >/dev/null 2>&1
    KNOWNSTATE_REPORTS_DIR="$saved_reports"
    KNOWNSTATE_SETTINGS_FILE="$saved_settings"

    if [[ ! -e "$auto/reports/health_20260101_000000.txt" ]] \
        && [[ -e "$auto/reports/health_20260102_000000.txt" ]] \
        && [[ -e "$auto/reports/boot_20260101_000000.txt" ]]; then
        record_pass "automatic pruning honors report dir and settings overrides"
    else
        record_fail "automatic pruning used the wrong report dir or settings"
    fi

    zero="$sandbox/zero"
    zero_current="health_$(date '+%Y%m%d_%H%M%S').txt"
    mkdir -p "$zero/reports"
    cat > "$zero/settings.conf" <<'EOF'
REPORT_RETENTION_DAYS=0
MAX_REPORTS_HEALTH=30
EOF

    touch -d '40 days ago' "$zero/reports/health_20250101_000000.txt"
    touch "$zero/reports/$zero_current"

    saved_reports="$KNOWNSTATE_REPORTS_DIR"
    saved_settings="$KNOWNSTATE_SETTINGS_FILE"
    KNOWNSTATE_REPORTS_DIR="$zero/reports"
    KNOWNSTATE_SETTINGS_FILE="$zero/settings.conf"
    knownstate_prune_reports health >/dev/null 2>&1
    KNOWNSTATE_REPORTS_DIR="$saved_reports"
    KNOWNSTATE_SETTINGS_FILE="$saved_settings"

    if [[ ! -e "$zero/reports/health_20250101_000000.txt" ]] \
        && [[ -e "$zero/reports/$zero_current" ]]; then
        record_pass "zero-day retention prunes older days but keeps today's report"
    else
        record_fail "zero-day retention removed the current report or kept an old one"
    fi

    clean="$sandbox/clean"
    mkdir -p "$clean/reports"
    cat > "$clean/settings.conf" <<'EOF'
REPORT_RETENTION_DAYS=30
MAX_REPORTS_OVERVIEW=12
MAX_REPORTS_HEALTH=1
MAX_REPORTS_DUPLICATES=1
EOF

    touch "$clean/reports/overview_20251201_000000.txt"
    touch "$clean/reports/overview_20251201_000000.csv"
    touch -d '40 days ago' "$clean/reports/overview_20251201_000000.txt"
    touch -d '40 days ago' "$clean/reports/overview_20251201_000000.csv"
    touch "$clean/reports/health_20251201_000000.txt"
    touch "$clean/reports/health_20251202_000000.txt"
    touch "$clean/reports/duplicates_20251201_000000_000000.txt"
    touch "$clean/reports/duplicates_20251201_000000_000000.csv"
    touch "$clean/reports/duplicates_20251202_000000_000000.txt"
    touch "$clean/reports/notes.txt"

    clean_status=0
    KNOWNSTATE_REPORTS_DIR="$clean/reports" \
        KNOWNSTATE_SETTINGS_FILE="$clean/settings.conf" \
        bash "$KNOWNSTATE_ROOT/modules/maintenance/maintenance_actions.sh" \
        clean-reports --auto > "$sandbox/clean.out" 2>&1 || clean_status=$?

    if (( clean_status == 0 )) \
        && [[ ! -e "$clean/reports/overview_20251201_000000.txt" ]] \
        && [[ ! -e "$clean/reports/overview_20251201_000000.csv" ]] \
        && [[ ! -e "$clean/reports/health_20251201_000000.txt" ]] \
        && [[ ! -e "$clean/reports/duplicates_20251201_000000_000000.txt" ]] \
        && [[ ! -e "$clean/reports/duplicates_20251201_000000_000000.csv" ]] \
        && [[ -e "$clean/reports/health_20251202_000000.txt" ]] \
        && [[ -e "$clean/reports/duplicates_20251202_000000_000000.txt" ]] \
        && [[ -e "$clean/reports/notes.txt" ]]; then
        record_pass "clean-reports applies age and count caps without touching non-reports"
    else
        record_fail "clean-reports sandbox failed (exit $clean_status): $(tail -n 4 "$sandbox/clean.out")"
    fi

    rm -rf -- "$sandbox"
}

# ------------------------------------------------------------
# 21. Desktop notifications
# ------------------------------------------------------------

test_report_notifications() {
    section "21. Desktop Notifications"

    local engine="$KNOWNSTATE_ROOT/lib/notify_engine.py"
    local timers="$KNOWNSTATE_ROOT/modules/timers/report_timers.sh"
    local sandbox findings out status state_dir units settings
    local before_hash after_hash saved_display saved_wayland saved_dbus
    local saved_log="${KNOWNSTATE_LOG_FILE}"

    sandbox=$(mktemp -d "/tmp/knownstate_notify.XXXXXX")
    state_dir="$sandbox/state"
    findings="$sandbox/findings.tsv"

    add_finding() {
        local file="$1" severity="$2" finding_id="$3" message="$4"
        printf '2026-12-06 12:00:00\thealth\t%s\t%s\t%s\t\tUNIT=test.service\n' \
            "$severity" "$finding_id" "$message" >> "$file"
    }

    : > "$findings"
    add_finding "$findings" WARN KNOWNSTATE_TEST_WARN "Root filesystem is nearly full"

    out=$(python3 "$engine" report --type health --findings "$findings" \
        --report "$sandbox/reports/health_1.txt" \
        --catalog "$KNOWNSTATE_CATALOG_FILE" --state-dir "$state_dir" \
        --deliver yes --dry-run 2>&1)
    if [[ "$out" == *"TITLE=Knownstate Health — REVIEW"* \
        && "$out" == *"URGENCY=normal"* \
        && "$out" == *"First report — baseline established."* \
        && "$out" == *"New concerns (1)"* ]]; then
        record_pass "first notification establishes a baseline with new concerns"
    else
        record_fail "first notification payload is incorrect: $out"
    fi

    out=$(python3 "$engine" report --type health --findings "$findings" \
        --report "$sandbox/reports/health_2.txt" \
        --catalog "$KNOWNSTATE_CATALOG_FILE" --state-dir "$state_dir" \
        --deliver yes --dry-run 2>&1)
    if [[ "$out" == *"No new concerns."* ]]; then
        record_pass "recurring findings do not notify twice"
    else
        record_fail "recurring finding was reported as new: $out"
    fi

    add_finding "$findings" CRITICAL KNOWNSTATE_TEST_CRITICAL "Root filesystem is critically full"
    out=$(python3 "$engine" report --type health --findings "$findings" \
        --report "$sandbox/reports/health_3.txt" \
        --catalog "$KNOWNSTATE_CATALOG_FILE" --state-dir "$state_dir" \
        --deliver yes --dry-run 2>&1)
    if [[ "$out" == *"TITLE=Knownstate Health — CRITICAL"* \
        && "$out" == *"URGENCY=critical"* \
        && "$out" == *"[CRITICAL] (health) Root filesystem is critically full"* ]]; then
        record_pass "new critical finding maps to critical urgency"
    else
        record_fail "new critical notification payload is incorrect: $out"
    fi

    : > "$findings"
    add_finding "$findings" NOTICE KNOWNSTATE_TEST_NOTICE "A recurring notice"
    rm -rf -- "$sandbox/state_no"
    out=$(python3 "$engine" report --type health --findings "$findings" \
        --report "$sandbox/reports/health_4.txt" \
        --catalog "$KNOWNSTATE_CATALOG_FILE" --state-dir "$sandbox/state_no" \
        --deliver no 2>&1)
    if [[ -f "$sandbox/state_no/health.json" ]] && [[ -z "$out" ]]; then
        record_pass "notification state records without delivery"
    else
        record_fail "notification state was not recorded with delivery off"
    fi

    local helper_findings helper_report helper_state helper_log
    helper_findings="$sandbox/helper_findings.tsv"
    helper_report="$sandbox/reports/helper.txt"
    helper_state="$sandbox/helper_state"
    helper_log="$sandbox/helper.log"
    : > "$helper_findings"
    add_finding "$helper_findings" WARN KNOWNSTATE_TEST_HELPER "A helper warning"
    : > "$helper_log"

    KNOWNSTATE_NOTIFY_STATE_DIR="$helper_state"
    KNOWNSTATE_LOG_FILE="$helper_log"
    KNOWNSTATE_NOTIFY_DRY_RUN=1
    KNOWNSTATE_NOTIFY_REQUESTED=0
    KNOWNSTATE_TIMER_NOTIFY=0
    knownstate_notify_report health "$helper_findings" "$helper_report"
    if [[ -f "$helper_state/health.json" ]] && [[ ! -s "$helper_log" ]]; then
        record_pass "manual runs record state without notifying when disabled"
    else
        record_fail "disabled notifications still delivered or recorded nothing"
    fi

    KNOWNSTATE_NOTIFY_REQUESTED=1
    knownstate_notify_report health "$helper_findings" "$helper_report"
    if grep -q 'TITLE=Knownstate Health' "$helper_log"; then
        record_pass "--notify requests a notification even when disabled"
    else
        record_fail "--notify did not produce a notification payload"
    fi

    KNOWNSTATE_NOTIFY_REQUESTED=0
    KNOWNSTATE_TIMER_NOTIFY=1
    knownstate_notify_report health "$helper_findings" "$helper_report"
    if grep -q 'TITLE=Knownstate Health' "$helper_log"; then
        record_pass "scheduled drop-in notifications are delivered when enabled"
    else
        record_fail "scheduled notification gating failed"
    fi

    saved_display="${DISPLAY:-}"
    saved_wayland="${WAYLAND_DISPLAY:-}"
    saved_dbus="${DBUS_SESSION_BUS_ADDRESS:-}"
    unset DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS
    KNOWNSTATE_NOTIFY_DRY_RUN=0
    KNOWNSTATE_NOTIFY_REQUESTED=1
    KNOWNSTATE_TIMER_NOTIFY=0
    KNOWNSTATE_NOTIFY_SEND="$(command -v true)"
    KNOWNSTATE_LOG_FILE="$sandbox/session.log"
    : > "$KNOWNSTATE_LOG_FILE"
    status=0
    knownstate_notify_report health "$helper_findings" "$helper_report" || status=$?
    if (( status == 0 )) && grep -q 'no graphical/D-Bus session' "$KNOWNSTATE_LOG_FILE"; then
        record_pass "headless notification degrades to INFO and exits 0"
    else
        record_fail "headless notification did not degrade cleanly"
    fi
    export DISPLAY="$saved_display"
    export WAYLAND_DISPLAY="$saved_wayland"
    export DBUS_SESSION_BUS_ADDRESS="$saved_dbus"

    KNOWNSTATE_OVERVIEW_MODE=1
    KNOWNSTATE_NOTIFY_DRY_RUN=1
    KNOWNSTATE_NOTIFY_REQUESTED=1
    KNOWNSTATE_TIMER_NOTIFY=0
    KNOWNSTATE_NOTIFY_STATE_DIR="$sandbox/overview_state"
    knownstate_notify_report health "$helper_findings" "$helper_report"
    if [[ ! -e "$sandbox/overview_state/health.json" ]]; then
        record_pass "overview mode suppresses per-module notifications"
    else
        record_fail "overview mode recorded a per-module notification"
    fi
    unset KNOWNSTATE_OVERVIEW_MODE
    KNOWNSTATE_NOTIFY_REQUESTED=0

    units="$sandbox/units"
    settings="$sandbox/settings.conf"
    mkdir -p "$units"
    cp "$KNOWNSTATE_ROOT/config/settings.conf" "$settings"
    settings_before=$(sha256sum "$settings" | cut -d' ' -f1)
    printf '[Service]\nExecStart=/usr/bin/true\n' \
        > "$units/knownstate-report-health.service"
    before_hash=$(sha256sum "$units/knownstate-report-health.service" | cut -d' ' -f1)

    status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$units" KNOWNSTATE_TIMER_DRY_RUN=1 \
        KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$timers" notify on >/dev/null 2>&1 || status=$?
    after_hash=$(sha256sum "$units/knownstate-report-health.service" | cut -d' ' -f1)
    if (( status == 0 )) \
        && grep -q '^TIMER_NOTIFY_ENABLED=true' "$sandbox/local.conf" \
        && [[ "$(sha256sum "$settings" | cut -d' ' -f1)" == "$settings_before" ]] \
        && [[ -f "$units/knownstate-report-health.service.d/notify.conf" ]] \
        && [[ "$before_hash" == "$after_hash" ]]; then
        record_pass "timer notify on persists local.conf and adds a drop-in"
    else
        record_fail "timer notify on did not reconcile the drop-in safely"
    fi

    status=0
    out=$(KNOWNSTATE_TIMER_UNIT_DIR="$units" KNOWNSTATE_TIMER_DRY_RUN=1 \
        KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$timers" notify status 2>&1) || status=$?
    if (( status == 0 )) && [[ "$out" == *"Timer drop-ins: 1"* ]]; then
        record_pass "timer notify status reports setting and drop-in coverage"
    else
        record_fail "timer notify status is incomplete: $out"
    fi

    status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$units" KNOWNSTATE_TIMER_DRY_RUN=1 \
        KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$timers" notify off >/dev/null 2>&1 || status=$?
    if (( status == 0 )) \
        && grep -q '^TIMER_NOTIFY_ENABLED=false' "$sandbox/local.conf" \
        && [[ "$(sha256sum "$settings" | cut -d' ' -f1)" == "$settings_before" ]] \
        && [[ ! -e "$units/knownstate-report-health.service.d/notify.conf" ]]; then
        record_pass "timer notify off removes the drop-in and keeps settings.conf intact"
    else
        record_fail "timer notify off did not remove the drop-in"
    fi

    status=0
    KNOWNSTATE_TIMER_UNIT_DIR="$units" KNOWNSTATE_TIMER_DRY_RUN=1 \
        KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$timers" notify maybe >/dev/null 2>&1 || status=$?
    if (( status == 2 )); then
        record_pass "timer notify rejects invalid values with exit 2"
    else
        record_fail "timer notify invalid value exited $status"
    fi

    KNOWNSTATE_TIMER_UNIT_DIR="$units" KNOWNSTATE_TIMER_DRY_RUN=1 \
        KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$timers" notify on >/dev/null 2>&1
    KNOWNSTATE_TIMER_UNIT_DIR="$units" KNOWNSTATE_TIMER_DRY_RUN=1 \
        KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$timers" enable health >/dev/null 2>&1
    KNOWNSTATE_TIMER_UNIT_DIR="$units" KNOWNSTATE_TIMER_DRY_RUN=1 \
        KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$timers" reset health >/dev/null 2>&1
    if [[ ! -e "$units/knownstate-report-health.service.d/notify.conf" ]]; then
        record_pass "timer enable/reset reconcile the notification drop-in"
    else
        record_fail "timer reset left the notification drop-in behind"
    fi

    rm -rf -- "$sandbox/state_dup"
    out=$(python3 "$engine" duplicates --report "$sandbox/reports/duplicates_1.txt" \
        --groups 2 --files 5 --recoverable 1024 \
        --signature "abc:1024" --signature "def:2048" \
        --state-dir "$sandbox/state_dup" --deliver yes --dry-run 2>&1)
    if [[ "$out" == *"TITLE=Knownstate Duplicate Scan — REVIEW"* \
        && "$out" == *"Groups 2"* \
        && "$out" == *"New duplicate groups: 2"* \
        && "$out" == *"URGENCY=normal"* ]]; then
        record_pass "duplicate notifications summarize new groups"
    else
        record_fail "duplicate notification payload is incorrect: $out"
    fi

    out=$(python3 "$engine" duplicates --report "$sandbox/reports/duplicates_2.txt" \
        --groups 2 --files 5 --recoverable 1024 \
        --signature "abc:1024" --signature "def:2048" \
        --state-dir "$sandbox/state_dup" --deliver yes --dry-run 2>&1)
    if [[ "$out" == *"No new duplicate groups."* ]]; then
        record_pass "recurring duplicate groups do not notify twice"
    else
        record_fail "duplicate notification repeated old groups: $out"
    fi

    rm -rf -- "$sandbox"
    KNOWNSTATE_LOG_FILE="$saved_log"
}

test_public_release_portability() {
    section "22. Public Release Portability & Ergonomics"

    local sandbox home settings base local fake status output version completion
    local completion_dir

    sandbox=$(mktemp -d "/tmp/knownstate_public.XXXXXX")
    home="$sandbox/home"
    mkdir -p "$home" "$sandbox/bin" "$sandbox/config"

    ln -s "$KNOWNSTATE_ROOT/knownstate" "$sandbox/bin/knownstate"
    output=$(cd /tmp && HOME="$home" bash "$sandbox/bin/knownstate" --version 2>&1)
    if [[ "$output" == "Knownstate version 0.7.0" ]]; then
        record_pass "symlinked CLI resolves the real checkout from any directory"
    else
        record_fail "symlinked CLI did not resolve the real checkout: $output"
    fi

    output=$(env -u KNOWNSTATE_ROOT python3 - "$KNOWNSTATE_ROOT" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]) / "lib"))
import notify_engine
import report_retention

print(report_retention.default_root().resolve())
print(notify_engine.default_root().resolve())
PY
)
    expected_root=$(readlink -f -- "$KNOWNSTATE_ROOT")
    if [[ "$output" == "$expected_root"$'\n'"$expected_root" ]]; then
        record_pass "Python fallback roots derive from their own repository location"
    else
        record_fail "Python fallback roots still assume a host path: $output"
    fi

    settings="$sandbox/config/settings.conf"
    printf 'APT_CACHE_WARN_MB=111\nREPORT_RETENTION_DAYS=30\nTIMER_NOTIFY_ENABLED=false\n' \
        > "$settings"
    printf 'APT_CACHE_WARN_MB=222\nREPORT_RETENTION_DAYS=0\nTIMER_NOTIFY_ENABLED=true\n' \
        > "$sandbox/config/local.conf"

    output=$(KNOWNSTATE_ROOT="$KNOWNSTATE_ROOT" KNOWNSTATE_SETTINGS_FILE="$settings" bash -c \
        'source "$KNOWNSTATE_ROOT/lib/common.sh"; knownstate_source_settings; printf "%s" "$APT_CACHE_WARN_MB"' \
        2>/dev/null || true)
    local_python=$(python3 - "$KNOWNSTATE_ROOT" "$settings" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]) / "lib"))
import report_retention

values, _warnings = report_retention.load_settings(sys.argv[2])
print(values.get("REPORT_RETENTION_DAYS"))
PY
)

    status=0
    python3 "$KNOWNSTATE_ROOT/lib/timer_engine.py" set-notify \
        --settings "$settings" off >/dev/null 2>&1 || status=$?

    if [[ "$output" == "222" ]] && [[ "$local_python" == "0" ]] \
        && (( status == 0 )) \
        && grep -qx 'REPORT_RETENTION_DAYS=0' "$sandbox/config/local.conf" \
        && grep -qx 'TIMER_NOTIFY_ENABLED=false' "$sandbox/config/local.conf" \
        && grep -qx 'REPORT_RETENTION_DAYS=30' "$settings" \
        && grep -qx 'TIMER_NOTIFY_ENABLED=false' "$settings"; then
        record_pass "shell, Python, and timer readers all honor local.conf precedence"
    else
        record_fail "local.conf did not override settings.conf for one or more readers"
    fi

    # The notify preference is host-specific: it creates, appends to, or
    # rewrites local.conf only, and never edits the tracked settings.conf.
    notify_dir="$sandbox/notify"
    mkdir -p "$notify_dir"
    printf 'APT_CACHE_WARN_MB=111\nTIMER_NOTIFY_ENABLED=false\n' \
        > "$notify_dir/settings.conf"
    notify_hash=$(sha256sum "$notify_dir/settings.conf" | cut -d' ' -f1)

    status=0
    python3 "$KNOWNSTATE_ROOT/lib/timer_engine.py" set-notify \
        --settings "$notify_dir/settings.conf" on >/dev/null 2>&1 || status=$?
    created=1
    (( status == 0 )) || created=0
    grep -qx 'TIMER_NOTIFY_ENABLED=true' "$notify_dir/local.conf" || created=0
    grep -q '^# Local host overrides' "$notify_dir/local.conf" || created=0
    [[ "$(sha256sum "$notify_dir/settings.conf" | cut -d' ' -f1)" == "$notify_hash" ]] \
        || created=0

    printf 'ALLOWED_EXTERNAL_PORTS="5353"\n' > "$notify_dir/local.conf"
    status=0
    python3 "$KNOWNSTATE_ROOT/lib/timer_engine.py" set-notify \
        --settings "$notify_dir/settings.conf" off >/dev/null 2>&1 || status=$?
    appended=1
    (( status == 0 )) || appended=0
    grep -qx 'TIMER_NOTIFY_ENABLED=false' "$notify_dir/local.conf" || appended=0
    grep -qx 'ALLOWED_EXTERNAL_PORTS="5353"' "$notify_dir/local.conf" || appended=0
    [[ "$(sha256sum "$notify_dir/settings.conf" | cut -d' ' -f1)" == "$notify_hash" ]] \
        || appended=0

    if (( created == 1 )) && (( appended == 1 )); then
        record_pass "timer notify creates or appends local.conf and never rewrites settings.conf"
    else
        record_fail "timer notify touched settings.conf or skipped the local override"
    fi

    fake="$sandbox/fakebin"
    mkdir -p "$fake"
    printf '#!/bin/sh\nexit 1\n' > "$fake/systemctl"
    chmod +x "$fake/systemctl"

    status=0
    PATH="$fake:$PATH" KNOWNSTATE_TIMER_DRY_RUN=0 \
        KNOWNSTATE_TIMER_UNIT_DIR="$sandbox/units" \
        bash "$KNOWNSTATE_ROOT/modules/timers/report_timers.sh" \
        enable overview >/dev/null 2>&1 || status=$?

    if (( status != 0 )) && [[ ! -e "$sandbox/units/knownstate-report-overview.service" ]] \
        && [[ ! -e "$sandbox/units/knownstate-report-overview.timer" ]]; then
        record_pass "broken systemd user manager fails before writing any units"
    else
        record_fail "broken user manager left partial units or exited successfully"
    fi

    completion_dir="$home/.local/share/bash-completion/completions"
    mkdir -p "$home/.local/bin" "$completion_dir"
    ln -s "$KNOWNSTATE_ROOT/sysmaint" "$home/.local/bin/sysmaint"
    ln -s "$KNOWNSTATE_ROOT/scripts/sysmaint-completion.bash" \
        "$completion_dir/sysmaint"
    status=0
    XDG_DATA_HOME="$home/.local/share" HOME="$home" \
        bash "$KNOWNSTATE_ROOT/scripts/install.sh" >/dev/null 2>&1 || status=$?
    completion=0
    version=$(HOME="$home" "$home/.local/bin/knownstate" --version 2>/dev/null || true)
    [[ "$version" == "Knownstate version 0.7.0" ]] || completion=1
    [[ -L "$home/.local/bin/knownstate" ]] || completion=1
    [[ -L "$home/.local/bin/sysmaint" ]] || completion=1
    [[ "$(readlink -- "$home/.local/bin/sysmaint")" == "$KNOWNSTATE_ROOT/knownstate" ]] || completion=1
    [[ -L "$completion_dir/knownstate" ]] || completion=1
    [[ -L "$completion_dir/sysmaint" ]] || completion=1
    [[ "$(readlink -- "$completion_dir/sysmaint")" \
        == "$KNOWNSTATE_ROOT/scripts/knownstate-completion.bash" ]] || completion=1
    XDG_DATA_HOME="$home/.local/share" HOME="$home" \
        bash "$KNOWNSTATE_ROOT/scripts/install.sh" \
        --uninstall >/dev/null 2>&1 || status=$?
    if (( status == 0 )) && (( completion == 0 )) \
        && [[ ! -e "$home/.local/bin/knownstate" ]] \
        && [[ ! -L "$home/.local/bin/sysmaint" ]] \
        && [[ ! -L "$completion_dir/knownstate" ]] \
        && [[ ! -L "$completion_dir/sysmaint" ]]; then
        record_pass "installer repairs old alias links and uninstalls under a temporary HOME"
    else
        record_fail "installer temp-HOME lifecycle failed"
    fi

    status=0
    KNOWNSTATE_SETTINGS_FILE="$settings" \
        bash "$KNOWNSTATE_ROOT/modules/backup/auto_backup.sh" >/dev/null 2>&1 || status=$?
    if (( status == 0 )); then
        record_pass "auto-backup exits cleanly when BACKUP_MOUNT_DIR is unset"
    else
        record_fail "auto-backup failed without a configured mount"
    fi

    source "$KNOWNSTATE_ROOT/scripts/knownstate-completion.bash"
    COMP_WORDS=(knownstate timer "")
    COMP_CWORD=2
    _knownstate
    if [[ " ${COMPREPLY[*]} " == *" enable "* ]]; then
        record_pass "tab completion lists timer actions without side effects"
    else
        record_fail "tab completion did not list timer actions"
    fi

    # A GitHub source tarball or zip download carries no .git directory; the
    # mirror helper must still produce an identical mirror and tree from the
    # extracted files, and must never publish the host override file.
    # Name the extract the way GitHub actually names its release tarballs, to
    # prove the tree header does not depend on the checkout directory name.
    local archive="$sandbox/Knownstate-0.7.0"
    mkdir -p "$archive"
    # Only .git and live runtime state are stripped: the host override must be
    # filtered by the helper itself, otherwise this assertion proves nothing.
    if tar -C "$KNOWNSTATE_ROOT" --exclude=.git \
        --exclude=reports --exclude=snapshots --exclude=logs --exclude=backups \
        --exclude=__pycache__ \
        -cf - . 2>/dev/null | tar -C "$archive" -xf - 2>/dev/null \
        && [[ ! -d "$archive/.git" ]]; then
        printf 'BACKUP_MOUNT_DIR="/run/media/host-only"\n' > "$archive/config/local.conf"
        status=0
        bash "$archive/scripts/sync_txt_mirror.sh" >/dev/null 2>&1 || status=$?
        bash "$archive/scripts/sync_txt_mirror.sh" --check >/dev/null 2>&1 || status=$?
        if (( status == 0 )) \
            && cmp -s "$archive/docs/Knownstate_Tree.txt" \
                "$KNOWNSTATE_ROOT/docs/Knownstate_Tree.txt" \
            && cmp -s "$archive/Knownstate_in_txt/selftest.txt" \
                "$KNOWNSTATE_ROOT/Knownstate_in_txt/selftest.txt" \
            && [[ ! -e "$archive/Knownstate_in_txt/local.txt" ]]; then
            record_pass "non-Git source extract syncs an identical mirror and tree"
        else
            record_fail "non-Git source extract produced a divergent mirror or tree"
        fi
    else
        record_fail "unable to build a non-Git source extract fixture"
    fi

    rm -rf -- "$sandbox"
}

# ------------------------------------------------------------
# 23. Doctor environment & readiness check
# ------------------------------------------------------------

test_doctor_command() {
    section "23. Doctor Environment & Readiness Check"

    local script="$KNOWNSTATE_ROOT/modules/doctor/doctor.sh"
    local cli="$KNOWNSTATE_ROOT/knownstate"
    local output status sandbox fakebin tool target reports_dir

    status=0
    output=$(bash "$script" 2>&1) || status=$?
    if (( status == 0 )) && [[ "$output" == *"DOCTOR SUMMARY"* ]] \
        && [[ "$output" == *"Ready"* ]] && [[ "$output" == *"Action needed"* ]]; then
        record_pass "doctor reports this host and exits 0 when core requirements pass"
    else
        record_fail "doctor failed on a healthy host (exit $status)"
    fi

    status=0
    output=$(bash "$cli" doctor --help 2>&1) || status=$?
    if (( status == 0 )) && [[ "$output" == *"KNOWNSTATE DOCTOR"* ]]; then
        record_pass "doctor --help prints usage and exits 0"
    else
        record_fail "doctor --help did not exit 0 with usage"
    fi

    status=0
    bash "$cli" doctor --bogus >/dev/null 2>&1 || status=$?
    if (( status == 2 )); then
        record_pass "doctor rejects unknown arguments with exit 2"
    else
        record_fail "doctor invalid argument exited $status instead of 2"
    fi

    sandbox=$(mktemp -d "/tmp/knownstate_doctor.XXXXXX")
    fakebin="$sandbox/bin"
    mkdir -p "$fakebin"
    for tool in bash dirname readlink date mkdir python3 id cat; do
        target=$(command -v "$tool" 2>/dev/null || true)
        [[ -n "$target" ]] && ln -s "$target" "$fakebin/$tool"
    done

    status=0
    output=$(PATH="$fakebin" bash "$script" 2>&1) || status=$?
    if (( status == 0 )) \
        && [[ "$output" == *"Optional utility missing: sensors"* ]] \
        && [[ "$output" == *"hardware thermal readings"* ]] \
        && [[ "$output" == *"Optional utility missing: smartctl"* ]] \
        && [[ "$output" == *"Optional utility missing: ufw"* ]] \
        && [[ "$output" == *"Optional utility missing: aa-status"* ]] \
        && [[ "$output" == *"Optional utility missing: notify-send"* ]]; then
        record_pass "doctor degrades cleanly when optional utilities are absent"
    else
        record_fail "doctor missing-optional handling is incomplete (exit $status)"
    fi

    printf '{ broken json\n' > "$sandbox/broken.json"
    status=0
    output=$(KNOWNSTATE_DOCTOR_CATALOG="$sandbox/broken.json" bash "$script" 2>&1) || status=$?
    if (( status == 1 )) && [[ "$output" == *"Diagnostic catalog validation failed"* ]]; then
        record_pass "doctor exits 1 when catalog validation fails"
    else
        record_fail "doctor did not fail on a broken catalog (exit $status)"
    fi

    if (( EUID != 0 )); then
        reports_dir="$sandbox/readonly-reports"
        mkdir -p "$reports_dir"
        chmod 500 "$reports_dir"
        status=0
        output=$(KNOWNSTATE_REPORTS_DIR="$reports_dir" bash "$script" 2>&1) || status=$?
        chmod 700 "$reports_dir"
        if (( status == 1 )) \
            && [[ "$output" == *"Runtime directory not writable: reports"* ]]; then
            record_pass "doctor exits 1 when a runtime directory is not writable"
        else
            record_fail "doctor did not fail on an unwritable runtime directory (exit $status)"
        fi
    fi

    rm -rf -- "$sandbox"
}

# ------------------------------------------------------------
# 24. Machine-readable --json output
# ------------------------------------------------------------

test_json_output() {
    section "24. Machine-Readable --json Output"

    local engine="$KNOWNSTATE_FINDINGS_ENGINE"
    local catalog="$KNOWNSTATE_CATALOG_FILE"
    local cli="$KNOWNSTATE_ROOT/knownstate"
    local sandbox synthetic report output status parsed overview_ok

    sandbox=$(mktemp -d "/tmp/knownstate_json.XXXXXX")
    synthetic="$sandbox/findings.tsv"
    report="$sandbox/report.txt"
    printf 'Complete human report\n' > "$report"

    cat > "$synthetic" <<'EOF'
2026-01-01 00:00:01	selftest	PASS	KNOWNSTATE_DISK_SPACE_OK	Disk looks fine
2026-01-01 00:00:02	selftest	NOTICE	KNOWNSTATE_APT_CACHE_LARGE	Cache is large	size=900MB
2026-01-01 00:00:03	selftest	WARN	KNOWNSTATE_SERVICE_FAILURE	Unit failed	unit=demo.service	UNIT=demo.service
EOF

    status=0
    output=$(python3 "$engine" render-json "$synthetic" "$catalog" \
        "$report" "knownstate health" --multi-module 2>&1) || status=$?
    printf '%s' "$output" > "$sandbox/synthetic.json"

    parsed=$(python3 - "$sandbox/synthetic.json" "$report" <<'PY'
import json, sys

data = json.load(open(sys.argv[1]))
rank = {"CRITICAL": 4, "WARN": 3, "NOTICE": 2, "INFO": 1, "PASS": 0}
order = [rank[f["severity"]] for f in data["findings"]]
warn = next(f for f in data["findings"] if f["severity"] == "WARN")

checks = [
    data["schema_version"] == "1.0",
    data["tool"] == "knownstate",
    data["version"] == "0.7.0",
    data["command"] == "knownstate health",
    data["overall_status"] == "REVIEW (Warnings Detected)",
    data["counts"] == {
        "passed": 1,
        "info": 0,
        "notice": 1,
        "warn": 1,
        "critical": 0,
        "actionable": 2,
    },
    data["report_path"] == sys.argv[2],
    len(data["modules"]) == 1,
    data["modules"][0]["module"] == "selftest",
    data["modules"][0]["actionable"] == 2,
    order == sorted(order, reverse=True),
    warn["actionable"] is True,
    warn["remediation_level"] == 3,
    warn["remediation_command"] == "systemctl restart demo.service",
    warn["investigate_command"] == "knownstate investigate KNOWNSTATE_SERVICE_FAILURE",
    warn["context"].get("UNIT") == "demo.service",
    bool(warn["title"]) and bool(warn["category"]),
]
print("ok" if all(checks) else "bad")
PY
)

    if (( status == 0 )) && [[ "$parsed" == "ok" ]]; then
        record_pass "render-json emits the documented schema, counts, and severity order"
    else
        record_fail "render-json output does not match the documented schema"
    fi

    check_json() {
        local label="$1"
        shift
        local out probe_status valid

        probe_status=0
        out=$(bash "$cli" "$@" 2>/dev/null) || probe_status=$?
        printf '%s' "$out" > "$sandbox/live.json"

        valid=0
        if (( probe_status == 0 )); then
            valid=$(python3 - "$sandbox/live.json" <<'PY'
import json, sys

data = json.load(open(sys.argv[1]))
print(
    "1"
    if data["tool"] == "knownstate"
    and data["schema_version"] == "1.0"
    and data["command"].startswith("knownstate ")
    and isinstance(data["counts"]["passed"], int)
    else "0"
)
PY
)
        fi

        if [[ "$valid" == "1" ]]; then
            record_pass "$label --json prints one valid JSON document"
        else
            record_fail "$label --json output is not valid JSON (exit $probe_status)"
        fi
    }

    check_json "health" health --json
    check_json "security" security --json
    check_json "maintenance" maintenance --json
    check_json "maintenance audit" maintenance audit --json

    status=0
    bash "$cli" overview --json > "$sandbox/overview.json" 2>/dev/null || status=$?
    overview_ok=0
    if (( status == 0 )); then
        overview_ok=$(python3 - "$sandbox/overview.json" <<'PY'
import json, os, sys

data = json.load(open(sys.argv[1]))
keys = {"module", "passed", "info", "notice", "warn", "critical", "actionable"}
ok = (
    data["command"] == "knownstate overview"
    and len(data["modules"]) >= 2
    and all(set(module) == keys for module in data["modules"])
    and os.path.isfile(data["report_path"])
)
print("1" if ok else "0")
PY
)
    fi

    if [[ "$overview_ok" == "1" ]] \
        && ! grep -q '^\[INFO\]' "$sandbox/overview.json"; then
        record_pass "overview --json prints only JSON with a roll-up and saved report"
    else
        record_fail "overview --json is incomplete, noisy, or saved no report"
    fi

    status=0
    output=$(KNOWNSTATE_NOTIFY_DRY_RUN=1 bash "$cli" security --json --notify \
        2>/dev/null) || status=$?
    printf '%s' "$output" > "$sandbox/notify.json"
    parsed=$(python3 - "$sandbox/notify.json" <<'PY'
import json, sys

data = json.load(open(sys.argv[1]))
print("ok" if data["command"] == "knownstate security" else "bad")
PY
)
    if (( status == 0 )) && [[ "$parsed" == "ok" ]]; then
        record_pass "--json works together with --notify"
    else
        record_fail "--json --notify did not produce one JSON document"
    fi

    probe() {
        local probe_status=0
        "$@" >/dev/null 2>&1 || probe_status=$?
        printf '%s' "$probe_status"
    }

    if [[ "$(probe bash "$cli" health --json --quiet)" == "2" ]] \
        && [[ "$(probe bash "$cli" health --full --json)" == "2" ]] \
        && [[ "$(probe bash "$cli" overview --json --full)" == "2" ]]; then
        record_pass "--json conflicts with --full/--quiet and exits 2"
    else
        record_fail "conflicting --json detail flags did not exit 2"
    fi

    rm -rf -- "$sandbox"
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

banner
test_core_files
test_code_syntax
test_catalog_integrity
test_findings_engine_pipeline
test_record_finding_contract
test_remediation_tiers
test_maintenance_remediation_loop
test_module_wiring
test_phase7_posture
test_phase8_backup_test_restore
test_phase8_duplicate_tiers
test_security_world_writable
test_noise_filters
test_txt_mirror_sync
test_cli_argument_contract
test_report_terminal_digest
test_phase9_hardware_thermal
test_report_capture_parity
test_report_timers
test_report_retention
test_report_notifications
test_public_release_portability
test_doctor_command
test_json_output

section "Self-Test Summary"
info "Checks Passed : $PASS_COUNT"
info "Checks Failed : $FAIL_COUNT"

if (( FAIL_COUNT > 0 )); then
    error "Self-test completed with ${FAIL_COUNT} failure(s)."
    exit 1
fi

success "All ${PASS_COUNT} self-test checks passed."
