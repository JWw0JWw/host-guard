#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Maintenance Actions
# File: modules/maintenance/maintenance_actions.sh
# Version: 0.8.0
#
# Catalog-driven remediation with a Detect -> Resolve -> Verify loop.
# Remediation tiers, previews, confirmations and verification commands
# are read from config/diagnostic_catalog.json through findings_engine.py.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="${KNOWNSTATE_SETTINGS_FILE:-$KNOWNSTATE_ROOT/config/settings.conf}"

knownstate_source_settings "$KNOWNSTATE_CONFIG"

REPORTS_DIR="${KNOWNSTATE_REPORTS_DIR:-$KNOWNSTATE_ROOT/reports}"
export KNOWNSTATE_REPORTS_DIR="$REPORTS_DIR"
export KNOWNSTATE_SETTINGS_FILE="$KNOWNSTATE_CONFIG"

JOURNAL_RETENTION_DAYS="${JOURNAL_RETENTION_DAYS:-30}"
JOURNAL_MAX_SIZE="${JOURNAL_MAX_SIZE:-500M}"
REPORT_RETENTION_DAYS="${REPORT_RETENTION_DAYS:-30}"
AUTO_CLEAN_EXPIRED_REPORTS="${AUTO_CLEAN_EXPIRED_REPORTS:-false}"

# Catalog verify commands run in a child shell; export the retention value so
# KNOWNSTATE_EXPIRED_REPORTS verification matches the configured window.
export REPORT_RETENTION_DAYS

# Remediation metadata for the action currently being handled.
declare -A REMEDIATION=()

# ------------------------------------------------------------
# Confirmation
# ------------------------------------------------------------

confirm_action() {
    local prompt="$1"
    local answer

    printf '\n'
    warning "$prompt"
    read -r -p "Continue? [y/N]: " answer

    [[ "$answer" =~ ^[Yy]$ ]]
}

# ------------------------------------------------------------
# Administrative access
# ------------------------------------------------------------

require_sudo() {
    if ! command_exists sudo; then
        error "sudo is unavailable."
        return 1
    fi

    info "Administrative authentication may be required."

    sudo -v
}

# ------------------------------------------------------------
# Catalog bridge (no JSON parsing in Bash)
# ------------------------------------------------------------

load_remediation() {
    local finding_id="$1"
    local output key value

    REMEDIATION=()

    if [[ ! -f "$KNOWNSTATE_FINDINGS_ENGINE" ]] || ! command_exists python3; then
        error "Findings engine unavailable; cannot read remediation metadata."
        return 1
    fi

    if ! output=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" get-remediation \
        "$finding_id" --catalog "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null); then
        error "No catalog remediation metadata for $finding_id."
        return 1
    fi

    while IFS=$'\t' read -r key value; do
        if [[ -n "$key" ]]; then
            REMEDIATION["$key"]="$value"
        fi
    done <<< "$output"

    return 0
}

capture_metric() {
    local command="$1"
    local value

    value=$(bash -c "$command" 2>/dev/null | head -n 1 | awk '{print $1}' || true)

    if [[ "$value" =~ ^[0-9]+$ ]]; then
        printf '%s' "$value"
    fi
}

# ------------------------------------------------------------
# Tier safety gate
# ------------------------------------------------------------
#
# Returns:
#   0  allowed to proceed
#   2  --auto refused for a non-Level-1 remediation
#   3  Level 4 (manual only) refusal
#   4  user cancelled
#   1  catalog metadata unavailable

remediation_gate() {
    local finding_id="$1"
    local auto="${2:-false}"
    local dry_run_as_root="${3:-0}"

    if ! load_remediation "$finding_id"; then
        return 1
    fi

    local level="${REMEDIATION[level]:-2}"
    local description="${REMEDIATION[description]:-}"
    local guidance="${REMEDIATION[guidance]:-}"
    local requires_confirm="${REMEDIATION[requires_confirm]:-true}"
    local dry_run="${REMEDIATION[dry_run]:-}"
    local verify="${REMEDIATION[verify]:-}"

    info "Finding         : $finding_id"
    info "Remediation tier: Level $level"
    if [[ -n "$description" ]]; then
        info "Action          : $description"
    fi

    if (( level >= 4 )); then
        warning "Level 4 remediation is manual-only. No command will be executed."
        if [[ -n "$guidance" ]]; then
            printf '  Guidance : %s\n' "$guidance"
        fi
        if [[ -n "$verify" ]]; then
            printf '  Verify   : %s\n' "$verify"
        fi
        return 3
    fi

    if [[ "$auto" == "true" && "$level" -gt 1 ]]; then
        error "Refusing --auto for Level $level remediation; interactive confirmation is required."
        return 2
    fi

    if [[ -n "$dry_run" ]]; then
        info "Dry-run preview : $dry_run"

        local preview_output preview_status
        if (( dry_run_as_root == 1 )); then
            preview_output=$(sudo bash -c "$dry_run" 2>&1)
            preview_status=$?
        else
            preview_output=$(bash -c "$dry_run" 2>&1)
            preview_status=$?
        fi

        if [[ -n "$preview_output" ]]; then
            printf '%s\n' "$preview_output" | sed 's/^/  /'
        fi

        if (( preview_status != 0 )); then
            warning "Dry-run preview exited with status $preview_status; the preview may be incomplete."
        fi
    fi

    if [[ "$requires_confirm" == "true" ]]; then
        if ! confirm_action "${description:-Apply this remediation?}"; then
            return 4
        fi
    fi

    return 0
}

# ------------------------------------------------------------
# Detect -> Resolve -> Verify
# ------------------------------------------------------------

run_verification() {
    local finding_id="$1"
    local before_metric="${2:-}"

    if ! load_remediation "$finding_id"; then
        return 1
    fi

    local verify="${REMEDIATION[verify]:-}"

    section "Verify: After State ($finding_id)"

    if [[ -z "$verify" ]]; then
        info "No catalog verification check is defined."
        return 0
    fi

    info "Check: $verify"

    local output status after_metric
    output=$(bash -c "$verify" 2>&1)
    status=$?
    printf '%s\n' "$output" | sed 's/^/  /'

    if (( status != 0 )); then
        warning "Verification check exited with status $status."
        return 1
    fi

    after_metric=$(printf '%s\n' "$output" | head -n 1 | awk '{print $1}')

    if [[ -n "$before_metric" && "$after_metric" =~ ^[0-9]+$ ]]; then
        if (( after_metric < before_metric )); then
            success "Resolved: metric decreased from ${before_metric} to ${after_metric}."
        elif (( after_metric == before_metric )); then
            notice "Metric unchanged at ${after_metric}; the finding may persist."
        else
            warning "Metric increased from ${before_metric} to ${after_metric}."
        fi
    else
        info "Review the verification output above to confirm resolution."
    fi
}

run_action_cycle() {
    local finding_id="$1"
    local title="$2"
    local auto="$3"
    local dry_run_as_root="$4"
    local action_command="$5"

    section "$title"

    if ! load_remediation "$finding_id"; then
        return 1
    fi

    local verify="${REMEDIATION[verify]:-}"
    local before_metric=""

    section "Detect: Before State ($finding_id)"
    info "Catalog action: ${REMEDIATION[description]:-unavailable}"
    if [[ -n "$verify" ]]; then
        info "Check: $verify"
        before_metric=$(capture_metric "$verify")
        bash -c "$verify" 2>&1 | sed 's/^/  /' || true
    else
        info "No catalog verification check is defined."
    fi

    remediation_gate "$finding_id" "$auto" "$dry_run_as_root"
    local gate_status=$?

    if (( gate_status == 4 )); then
        info "Operation cancelled."
        return 0
    fi

    if (( gate_status != 0 )); then
        return 1
    fi

    if ! bash -c "$action_command"; then
        error "Remediation failed: $action_command"
        return 1
    fi

    run_verification "$finding_id" "$before_metric"
}

# ------------------------------------------------------------
# APT cache cleanup
# ------------------------------------------------------------

clean_package_cache() {
    run_action_cycle \
        "KNOWNSTATE_APT_CACHE_LARGE" \
        "APT Package Cache Cleanup" \
        "false" \
        "0" \
        "sudo apt-get clean"
}

# ------------------------------------------------------------
# Orphaned package cleanup
# ------------------------------------------------------------

remove_orphaned_packages() {
    run_action_cycle \
        "KNOWNSTATE_AUTOREMOVE_CANDIDATES" \
        "Unused Package Removal" \
        "false" \
        "0" \
        "sudo apt-get autoremove"
}

# ------------------------------------------------------------
# Journal cleanup
# ------------------------------------------------------------

clean_journal() {
    if ! command_exists journalctl; then
        error "journalctl is unavailable."
        return 1
    fi

    run_action_cycle \
        "KNOWNSTATE_JOURNAL_SIZE_LARGE" \
        "System Journal Cleanup" \
        "false" \
        "0" \
        "sudo journalctl --vacuum-time=${JOURNAL_RETENTION_DAYS}d --vacuum-size=${JOURNAL_MAX_SIZE}"
}

# ------------------------------------------------------------
# Temporary-file cleanup
# ------------------------------------------------------------

clean_temporary_files() {
    if ! command_exists systemd-tmpfiles; then
        error "systemd-tmpfiles is unavailable."
        return 1
    fi

    # Do not perform cleanup unless this system supports a dry run.
    if ! systemd-tmpfiles --help 2>&1 | grep -q -- '--dry-run'; then
        warning "This system does not advertise systemd-tmpfiles dry-run support."
        warning "Cleanup has been disabled rather than run without a preview."
        return 1
    fi

    run_action_cycle \
        "KNOWNSTATE_OLD_TMP_FILES" \
        "Temporary File Cleanup" \
        "false" \
        "1" \
        "sudo systemd-tmpfiles --clean"
}

# ------------------------------------------------------------
# Old report cleanup (Level 1, optional --auto)
# ------------------------------------------------------------

clean_old_reports() {
    local auto="${1:-false}"
    local finding_id="KNOWNSTATE_EXPIRED_REPORTS"
    local report_dir="$REPORTS_DIR"
    local -a old_reports=()

    section "Old Report Cleanup"
    info "Configured report retention: ${REPORT_RETENTION_DAYS} days plus per-type count caps"

    if ! load_remediation "$finding_id"; then
        return 1
    fi

    local verify="${REMEDIATION[verify]:-}"
    local before_metric=""

    if [[ ! -d "$report_dir" ]]; then
        info "Reports directory does not exist yet."
        return 0
    fi

    if [[ -n "$verify" ]]; then
        section "Detect: Before State ($finding_id)"
        info "Check: $verify"
        before_metric=$(capture_metric "$verify")
        bash -c "$verify" 2>&1 | sed 's/^/  /' || true
    fi

    if [[ ! -f "$KNOWNSTATE_RETENTION_ENGINE" ]] || ! command_exists python3; then
        error "Report retention engine unavailable; no reports were removed."
        return 1
    fi

    mapfile -t old_reports < <(
        python3 "$KNOWNSTATE_RETENTION_ENGINE" select \
            --reports-dir "$report_dir" \
            --all \
            --days "$REPORT_RETENTION_DAYS" \
            --settings "$KNOWNSTATE_CONFIG" 2>/dev/null
    )

    if (( ${#old_reports[@]} == 0 )); then
        success "No reports exceed age or per-type count retention."
        return 0
    fi

    info "Reports eligible for removal: ${#old_reports[@]}"
    printf '\n'
    printf '  %s\n' "${old_reports[@]}"

    remediation_gate "$finding_id" "$auto" "0"
    local gate_status=$?

    if (( gate_status == 4 )); then
        info "Operation cancelled."
        return 0
    fi

    if (( gate_status != 0 )); then
        return 1
    fi

    local deleted=0
    local failed=0
    local file

    for file in "${old_reports[@]}"; do
        if rm -f -- "$file"; then
            ((deleted += 1))
        else
            error "Failed to remove: $file"
            ((failed += 1))
        fi
    done

    if (( failed == 0 )); then
        success "Removed ${deleted} report file(s) beyond age or per-type count retention."
    else
        warning "Removed ${deleted} file(s), but ${failed} failed."
        return 1
    fi

    run_verification "$finding_id" "$before_metric"
}

# ------------------------------------------------------------
# Package index refresh
# ------------------------------------------------------------

update_package_index() {
    section "APT Package Index Refresh"

    if ! confirm_action \
        "This will download current package repository indexes."
    then
        info "Operation cancelled."
        return 0
    fi

    require_sudo || return 1

    if sudo apt-get update; then
        success "Package indexes refreshed."
    else
        error "Package index refresh failed."
        return 1
    fi
}

# ------------------------------------------------------------
# Package upgrades
# ------------------------------------------------------------

upgrade_packages() {
    run_action_cycle \
        "KNOWNSTATE_UPDATES_AVAILABLE" \
        "Package Upgrades" \
        "false" \
        "0" \
        "sudo apt-get upgrade"
}

# ------------------------------------------------------------
# Command help
# ------------------------------------------------------------

show_action_help() {
    printf '%s\n' \
        "KNOWNSTATE MAINTENANCE ACTIONS" \
        "" \
        "Usage: knownstate maintenance <action> [--auto]" \
        "" \
        "Actions:" \
        "  audit          Run read-only maintenance audit" \
        "  clean-cache    Clear downloaded APT archives" \
        "  autoremove     Review and remove unused packages" \
        "  journal-clean  Apply configured journal limits" \
        "  temp-clean     Preview and apply systemd temp cleanup" \
        "  clean-reports  Apply age and per-type count report retention" \
        "                 (--auto permits non-interactive Level 1 cleanup)" \
        "  update-index   Refresh APT package lists" \
        "  upgrade        Install available package upgrades" \
        "  help           Display this help" \
        "" \
        "Actions run Detect -> Resolve -> Verify using the remediation" \
        "tier, dry-run preview and verify check from diagnostic_catalog.json."
}

# ------------------------------------------------------------
# Main action dispatcher
# ------------------------------------------------------------

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    action="${1:-help}"
    auto_flag="false"

    if (( $# > 2 )); then
        error "Unexpected extra arguments: ${*:3}"
        show_action_help
        exit 2
    fi

    if (( $# == 2 )); then
        case "$action" in
            clean-reports)
                if [[ "$2" == "--auto" ]]; then
                    auto_flag="true"
                else
                    error "Unknown clean-reports option: $2"
                    show_action_help
                    exit 2
                fi
                ;;
            *)
                # Reject extra arguments before dispatching an action so
                # "clean-cache --help" can never start an operation.
                error "Unexpected extra arguments: $2"
                show_action_help
                exit 2
                ;;
        esac
    fi

    case "$action" in
        clean-cache)
            clean_package_cache
            ;;
        autoremove)
            remove_orphaned_packages
            ;;
        journal-clean)
            clean_journal
            ;;
        temp-clean)
            clean_temporary_files
            ;;
        clean-reports)
            clean_old_reports "$auto_flag"
            ;;
        update-index)
            update_package_index
            ;;
        upgrade)
            upgrade_packages
            ;;
        help|-h|--help)
            show_action_help
            ;;
        *)
            error "Unknown maintenance action: $action"
            show_action_help
            exit 2
            ;;
    esac
fi
