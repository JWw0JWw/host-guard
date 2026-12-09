#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Maintenance Audit Module
# File: modules/maintenance/maintenance_audit.sh
# Version: 0.8.0
# Read-only audit of reclaimable space and pending maintenance
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="${KNOWNSTATE_SETTINGS_FILE:-$KNOWNSTATE_ROOT/config/settings.conf}"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

APT_CACHE_WARN_MB="${APT_CACHE_WARN_MB:-500}"
JOURNAL_WARN_MB="${JOURNAL_WARN_MB:-500}"
TMP_FILE_AGE_DAYS="${TMP_FILE_AGE_DAYS:-7}"
REPORT_RETENTION_DAYS="${REPORT_RETENTION_DAYS:-30}"

# Reject unexpected arguments before any findings file or report is created.
# `help` stays valid because `knownstate maintenance help` forwards it here.
while (( $# > 0 )); do
    case "$1" in
        --full|--quiet|--json)
            knownstate_resolve_terminal_detail "${1#--}" || exit 2
            ;;
        --notify)
            KNOWNSTATE_NOTIFY_REQUESTED=1
            ;;
        help|-h|--help)
            cat <<'HELP'
KNOWNSTATE MAINTENANCE AUDIT

Usage:
    knownstate maintenance
    knownstate maintenance audit
    knownstate maintenance audit --json
    knownstate maintenance audit --full
    knownstate maintenance audit --quiet
    knownstate maintenance audit --notify

Read-only audit of reclaimable space and pending updates.
HELP
            exit 0
            ;;
        *)
            error "Unexpected maintenance audit arguments: $*"
            info "Usage: knownstate maintenance [audit] [--json|--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

init_findings "maintenance"

# ------------------------------------------------------------
# APT cache size
# ------------------------------------------------------------

check_apt_cache() {
    section "APT Package Cache Size"

    local cache_dir="/var/cache/apt/archives"
    if [[ ! -d "$cache_dir" ]]; then
        info "APT cache directory not present."
        return
    fi

    local cache_mb
    cache_mb=$(du -sm "$cache_dir" 2>/dev/null | awk '{print $1}')
    cache_mb="${cache_mb:-0}"

    info "APT cache size: ${cache_mb} MB (Threshold: ${APT_CACHE_WARN_MB} MB)"

    if (( cache_mb > APT_CACHE_WARN_MB )); then
        notice "APT cache exceeds ${APT_CACHE_WARN_MB} MB (${cache_mb} MB)."
        record_finding "NOTICE" "KNOWNSTATE_APT_CACHE_LARGE" \
            "APT package cache is ${cache_mb} MB (threshold ${APT_CACHE_WARN_MB} MB)" \
            "du -sm $cache_dir" ""
    else
        success "APT package cache size is within threshold (${cache_mb} MB)."
        record_finding "PASS" "KNOWNSTATE_APT_CACHE_OK" \
            "APT package cache size is within threshold (${cache_mb} MB)" "" ""
    fi
}

# ------------------------------------------------------------
# Orphaned packages (autoremove candidates)
# ------------------------------------------------------------

check_autoremove_candidates() {
    section "Unused / Orphaned Packages"

    if ! command_exists apt-get; then
        return
    fi

    local remv_count
    remv_count=$(apt-get -s autoremove 2>/dev/null | grep -c '^Remv ' || true)

    if (( remv_count > 0 )); then
        notice "${remv_count} unused dependency package(s) eligible for autoremove."
        record_finding "NOTICE" "KNOWNSTATE_AUTOREMOVE_CANDIDATES" \
            "${remv_count} unused dependency package(s) eligible for autoremove" \
            "apt-get -s autoremove reported ${remv_count} packages" ""
    else
        success "No orphaned packages eligible for autoremove."
        record_finding "PASS" "KNOWNSTATE_AUTOREMOVE_NONE" \
            "No orphaned packages eligible for autoremove" "" ""
    fi
}

# ------------------------------------------------------------
# Pending package upgrades
# ------------------------------------------------------------

check_pending_updates() {
    section "Pending Package Upgrades"

    if ! command_exists apt; then
        return
    fi

    local upgradable_count
    upgradable_count=$(apt list --upgradable 2>/dev/null | grep -c '/' || true)

    if (( upgradable_count > 0 )); then
        info "${upgradable_count} package upgrade(s) available."
        record_finding "INFO" "KNOWNSTATE_UPDATES_AVAILABLE" \
            "${upgradable_count} pending package upgrade(s) available" \
            "apt list --upgradable" ""
    else
        success "All installed packages are up to date."
        record_finding "PASS" "KNOWNSTATE_UPDATES_NONE" \
            "System packages are up to date" "" ""
    fi
}

# ------------------------------------------------------------
# Systemd journal disk usage
# ------------------------------------------------------------

check_journal_usage() {
    section "Systemd Journal Disk Usage"

    local journal_dir="/var/log/journal"
    if [[ ! -d "$journal_dir" ]]; then
        info "Persistent journal directory not present."
        return
    fi

    local journal_mb
    journal_mb=$(du -sm "$journal_dir" 2>/dev/null | awk '{print $1}')
    journal_mb="${journal_mb:-0}"

    info "Journal disk usage: ${journal_mb} MB (Threshold: ${JOURNAL_WARN_MB} MB)"

    if (( journal_mb > JOURNAL_WARN_MB )); then
        notice "Systemd journal usage exceeds ${JOURNAL_WARN_MB} MB (${journal_mb} MB)."
        record_finding "NOTICE" "KNOWNSTATE_JOURNAL_SIZE_LARGE" \
            "Systemd journal disk usage is ${journal_mb} MB (threshold ${JOURNAL_WARN_MB} MB)" \
            "du -sm $journal_dir" ""
    else
        success "Systemd journal disk usage is within limits (${journal_mb} MB)."
        record_finding "PASS" "KNOWNSTATE_JOURNAL_SIZE_OK" \
            "Systemd journal disk usage is within limits (${journal_mb} MB)" "" ""
    fi
}

# ------------------------------------------------------------
# Stale temporary files
# ------------------------------------------------------------

check_stale_temp_files() {
    section "Stale Temporary Files (> ${TMP_FILE_AGE_DAYS} days)"

    local old_tmp_count
    old_tmp_count=$(find /tmp /var/tmp -xdev -type f -mtime "+${TMP_FILE_AGE_DAYS}" 2>/dev/null | wc -l)

    if (( old_tmp_count > 0 )); then
        notice "Found ${old_tmp_count} temporary file(s) older than ${TMP_FILE_AGE_DAYS} days."
        record_finding "NOTICE" "KNOWNSTATE_OLD_TMP_FILES" \
            "Found ${old_tmp_count} stale temporary file(s) older than ${TMP_FILE_AGE_DAYS} days" \
            "Scanned /tmp and /var/tmp" ""
    else
        success "No stale temporary files older than ${TMP_FILE_AGE_DAYS} days."
        record_finding "PASS" "KNOWNSTATE_OLD_TMP_NONE" \
            "No stale temporary files exceed age threshold" "" ""
    fi
}

# ------------------------------------------------------------
# Expired Knownstate report files
# ------------------------------------------------------------

check_expired_reports() {
    section "Knownstate Report Retention (age ${REPORT_RETENTION_DAYS}d + per-type caps)"

    local report_dir="${KNOWNSTATE_REPORTS_DIR:-$KNOWNSTATE_ROOT/reports}"
    if [[ ! -d "$report_dir" ]]; then
        info "Reports directory not created yet."
        return
    fi

    local expired_count="0"
    if [[ -f "$KNOWNSTATE_RETENTION_ENGINE" ]] && command_exists python3; then
        expired_count=$(python3 "$KNOWNSTATE_RETENTION_ENGINE" count \
            --reports-dir "$report_dir" \
            --all \
            --days "$REPORT_RETENTION_DAYS" \
            --settings "$KNOWNSTATE_CONFIG" 2>/dev/null || printf '0')
    fi

    if [[ ! "$expired_count" =~ ^[0-9]+$ ]]; then
        expired_count="0"
    fi

    if (( expired_count > 0 )); then
        notice "Found ${expired_count} report file(s) beyond age or per-type count retention."
        record_finding "NOTICE" "KNOWNSTATE_EXPIRED_REPORTS" \
            "Found ${expired_count} historical report(s) beyond age or per-type count retention" \
            "Directory: $report_dir; Age: ${REPORT_RETENTION_DAYS} days" ""
    else
        success "All Knownstate reports are within age and per-type count retention."
        record_finding "PASS" "KNOWNSTATE_EXPIRED_REPORTS_NONE" \
            "All Knownstate reports are within age and per-type count retention" "" ""
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

run_maintenance_audit() {
    banner
    check_apt_cache
    check_autoremove_candidates
    check_pending_updates
    check_journal_usage
    check_stale_temp_files
    check_expired_reports
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_maintenance_audit
    finalize_findings
else
    knownstate_report_module "maintenance" "KNOWNSTATE MAINTENANCE AUDIT" \
        run_maintenance_audit "knownstate maintenance audit --full"
fi
