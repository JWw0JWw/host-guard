#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Master System Overview Report
# File: modules/overview/overview.sh
# Version: 0.7.0
# Runs all read-only audits and builds a unified findings report
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$SYSMAINT_ROOT/lib/common.sh"

SYSMAINT_CONFIG="$SYSMAINT_ROOT/config/settings.conf"
if [[ -f "$SYSMAINT_CONFIG" ]]; then
    source "$SYSMAINT_CONFIG"
fi

REPORT_DIR="$SYSMAINT_REPORTS_DIR"
mkdir -p "$REPORT_DIR"

# ------------------------------------------------------------
# Compare latest two overview reports
# ------------------------------------------------------------

compare_reports() {
    banner
    section "Overview Report Comparison"

    local -a reports=()
    mapfile -t reports < <(ls -1t "$REPORT_DIR"/overview_*.txt 2>/dev/null)

    if (( ${#reports[@]} < 2 )); then
        warning "At least two overview reports are required for comparison."
        info "Found ${#reports[@]} report(s) in $REPORT_DIR."
        return 1
    fi

    local latest="${reports[0]}"
    local previous="${reports[1]}"

    info "Previous : $(basename "$previous")"
    info "Latest   : $(basename "$latest")"
    printf '\n'

    diff -u "$previous" "$latest" || true
}

# ------------------------------------------------------------
# Run a single module and capture its body cleanly
# ------------------------------------------------------------

run_module_section() {
    local title="$1"
    local script_path="$2"

    printf '\n============================================================\n'
    printf '  MODULE: %s\n' "$title"
    printf '============================================================\n'

    if [[ -f "$script_path" ]]; then
        bash "$script_path" | sed '/^============================================================$/,/^============================================================$/d'
    else
        warning "Module not found: $script_path"
    fi
}

# ------------------------------------------------------------
# Compose the master overview report
# ------------------------------------------------------------

compose_overview_report() {
    local report_file="$1"
    local body_file="$2"
    local overall_status="$3"
    local summary_counts="$4"
    local priority_block="$5"
    local diagnostics_block="$6"

    banner
    printf 'Generated      : %s\n' "$(timestamp)"
    printf 'Hostname       : %s\n' "$(hostname)"
    printf 'Kernel         : %s\n' "$(uname -r)"
    printf 'Overall Status : %s\n' "$overall_status"
    printf 'Summary Counts : %s\n' "$summary_counts"

    if [[ -n "$priority_block" ]]; then
        printf '\n%s\n' "$priority_block"
    fi

    cat "$body_file"

    printf '\n%s\n' "$diagnostics_block"
    printf '\nReport saved to: %s\n' "$report_file"
}

# ------------------------------------------------------------
# Generate master overview report
# ------------------------------------------------------------

generate_overview() {
    local stamp
    stamp=$(date '+%Y%m%d_%H%M%S_%N')
    local report_file="$REPORT_DIR/overview_${stamp}.txt"

    local shared_findings
    shared_findings=$(mktemp "/tmp/sysmaint_overview_findings.XXXXXX")
    export SYSMAINT_SHARED_FINDINGS_FILE="$shared_findings"

    # Modules must not create their own timestamped reports when they
    # are executed as part of the master overview report.
    export SYSMAINT_OVERVIEW_MODE=1

    local body_file
    body_file=$(mktemp "/tmp/sysmaint_overview_body.XXXXXX")

    {
        run_module_section "SYSTEM HEALTH" "$SYSMAINT_ROOT/modules/health/health_check.sh"
        run_module_section "BOOT & KERNEL ANALYSIS" "$SYSMAINT_ROOT/modules/boot/boot_audit.sh"
        run_module_section "NETWORK HEALTH" "$SYSMAINT_ROOT/modules/network/network_audit.sh"
        run_module_section "STORAGE AUDIT" "$SYSMAINT_ROOT/modules/storage/storage_audit.sh"
        run_module_section "SECURITY BASELINE" "$SYSMAINT_ROOT/modules/security/security_audit.sh"
        run_module_section "PACKAGE AUDIT" "$SYSMAINT_ROOT/modules/packages/package_audit.sh"
        run_module_section "MAINTENANCE AUDIT" "$SYSMAINT_ROOT/modules/maintenance/maintenance_audit.sh"
        run_module_section "HARDWARE & THERMAL" "$SYSMAINT_ROOT/modules/hardware/hardware_audit.sh"
        printf '\n============================================================\n'
        printf '  MODULE: BASELINE & TREND ANALYSIS\n'
        printf '============================================================\n'
        python3 "$SYSMAINT_ROOT/lib/baseline_engine.py" record "$shared_findings"

        printf '\n============================================================\n'
        printf '  MODULE: SOFTWARE & PERSISTENCE DRIFT\n'
        printf '============================================================\n'
        python3 "$SYSMAINT_ROOT/lib/drift_engine.py" record "$shared_findings"

        if [[ -f "$SYSMAINT_ROOT/modules/diagnostics/diagnostics.sh" ]]; then
            run_module_section "ENVIRONMENT & DIAGNOSTICS" "$SYSMAINT_ROOT/modules/diagnostics/diagnostics.sh"
        fi
    } > "$body_file"

    local counts_line overall_status c_pass c_info c_notice c_warn c_crit c_act
    counts_line=$(python3 "$SYSMAINT_FINDINGS_ENGINE" render-overview counts "$shared_findings" "$SYSMAINT_CATALOG_FILE")
    IFS=$'\t' read -r overall_status c_pass c_info c_notice c_warn c_crit c_act <<< "$counts_line"

    local summary_counts
    summary_counts="$c_pass Passed | $c_info Info | $c_notice Notice | $c_warn Warnings | $c_crit Critical | $c_act Actionable"

    local priority_block diagnostics_block
    priority_block=$(python3 "$SYSMAINT_FINDINGS_ENGINE" render-overview priority "$shared_findings" "$SYSMAINT_CATALOG_FILE")
    diagnostics_block=$(python3 "$SYSMAINT_FINDINGS_ENGINE" render-overview diagnostics "$shared_findings" "$SYSMAINT_CATALOG_FILE")

    if [[ "$SYSMAINT_TERMINAL_DETAIL" == "full" ]]; then
        compose_overview_report "$report_file" "$body_file" "$overall_status" \
            "$summary_counts" "$priority_block" "$diagnostics_block" \
            | tee "$report_file"
    else
        compose_overview_report "$report_file" "$body_file" "$overall_status" \
            "$summary_counts" "$priority_block" "$diagnostics_block" \
            > "$report_file"

        sysmaint_render_digest "$SYSMAINT_TERMINAL_DETAIL" \
            "$shared_findings" "$report_file" "SYSMAINT OVERVIEW" \
            "sysmaint overview --full"
    fi

    sysmaint_notify_report "overview" "$shared_findings" "$report_file"

    rm -f -- "$shared_findings" "$body_file"
    unset SYSMAINT_SHARED_FINDINGS_FILE
    log_write "INFO" "Generated overview report: $report_file"

    sysmaint_prune_reports "overview"

    # Opt-in Level 1 automation: never modify disk unless explicitly enabled.
    if [[ "${AUTO_CLEAN_EXPIRED_REPORTS:-false}" == "true" ]]; then
        section "Automatic Level 1 Report Retention Cleanup"
        if ! bash "$SYSMAINT_ROOT/modules/maintenance/maintenance_actions.sh" \
            clean-reports --auto; then
            warning "Automatic report retention cleanup failed."
        fi
    fi
}

# ------------------------------------------------------------
# Entrypoint
# ------------------------------------------------------------

overview_detail="compact"
overview_subcommand=""

for argument in "$@"; do
    case "$argument" in
        --full)
            overview_detail="full"
            ;;
        --quiet)
            overview_detail="quiet"
            ;;
        --notify)
            SYSMAINT_NOTIFY_REQUESTED=1
            ;;
        run|diff)
            overview_subcommand="$argument"
            ;;
        help|-h|--help)
            overview_subcommand="help"
            ;;
        *)
            error "Unknown overview subcommand: $argument"
            info "Usage: sysmaint overview [run|diff] [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
done

SYSMAINT_TERMINAL_DETAIL="$overview_detail"

case "${overview_subcommand:-run}" in
    run)
        generate_overview
        ;;
    diff)
        compare_reports
        ;;
    help)
        info "Usage: sysmaint overview [run|diff] [--full|--quiet] [--notify]"
        ;;
esac
