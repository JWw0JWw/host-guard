#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Maintenance Actions
# File: modules/maintenance/maintenance_actions.sh
# Version: 0.5.0
#
# Explicitly requested system maintenance operations.
# Destructive operations require confirmation.
# ============================================================

set -o nounset

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$SYSMAINT_ROOT/lib/common.sh"

SYSMAINT_CONFIG="$SYSMAINT_ROOT/config/settings.conf"

if [[ -f "$SYSMAINT_CONFIG" ]]; then
    source "$SYSMAINT_CONFIG"
fi

JOURNAL_RETENTION_DAYS="${JOURNAL_RETENTION_DAYS:-30}"
JOURNAL_MAX_SIZE="${JOURNAL_MAX_SIZE:-500M}"
REPORT_RETENTION_DAYS="${REPORT_RETENTION_DAYS:-30}"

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
# APT cache cleanup
# ------------------------------------------------------------

clean_package_cache() {
    section "APT Package Cache Cleanup"

    local cache="/var/cache/apt/archives"

    info "Current package cache size:"
    du -sh "$cache" 2>/dev/null || true

    if ! confirm_action \
        "This will remove downloaded APT package archives."
    then
        info "Operation cancelled."
        return 0
    fi

    require_sudo || return 1

    if sudo apt-get clean; then
        success "APT package cache cleanup completed."

        info "Package cache size after cleanup:"
        du -sh "$cache" 2>/dev/null || true
    else
        error "APT package cache cleanup failed."
        return 1
    fi
}

# ------------------------------------------------------------
# Orphaned package cleanup
# ------------------------------------------------------------

remove_orphaned_packages() {
    section "Unused Package Removal"

    local simulation
    local removal_count

    info "Generating APT removal simulation..."

    if ! simulation=$(apt-get -s autoremove 2>&1); then
        error "APT could not simulate automatic removal."
        printf '%s\n' "$simulation"
        return 1
    fi
    removal_count=$(printf '%s\n' "$simulation" |
        grep -c '^Remv ' || true)

    info "Packages proposed for removal: $removal_count"

    if (( removal_count == 0 )); then
        success "No packages require automatic removal."
        return 0
    fi

    printf '\n'
    printf '%s\n' "$simulation" |
        grep '^Remv ' || true

    if ! confirm_action \
        "APT will now attempt to remove the packages listed above."
    then
        info "Operation cancelled."
        return 0
    fi

    require_sudo || return 1

    # APT performs its own final confirmation before removal.
    sudo apt-get autoremove
}

# ------------------------------------------------------------
# Journal cleanup
# ------------------------------------------------------------

clean_journal() {
    section "System Journal Cleanup"

    if ! command_exists journalctl; then
        error "journalctl is unavailable."
        return 1
    fi

    info "Current journal usage:"
    journalctl --disk-usage

    info "Configured retention: ${JOURNAL_RETENTION_DAYS} days"
    info "Configured maximum size: ${JOURNAL_MAX_SIZE}"

    if ! confirm_action \
        "This will vacuum archived journal files using both configured limits."
    then
        info "Operation cancelled."
        return 0
    fi

    require_sudo || return 1

    if sudo journalctl \
        --vacuum-time="${JOURNAL_RETENTION_DAYS}d" \
        --vacuum-size="$JOURNAL_MAX_SIZE"
    then
        success "Journal cleanup completed."
        info "Journal usage after cleanup:"
        journalctl --disk-usage
    else
        error "Journal cleanup failed."
        return 1
    fi
}

# ------------------------------------------------------------
# Temporary-file cleanup
# ------------------------------------------------------------

clean_temporary_files() {
    section "Temporary File Cleanup"

    if ! command_exists systemd-tmpfiles; then
        error "systemd-tmpfiles is unavailable."
        return 1
    fi

    # Do not perform cleanup unless this system supports a dry run.
    if ! systemd-tmpfiles --help 2>&1 |
        grep -q -- '--dry-run'
    then
        warning "This system does not advertise systemd-tmpfiles dry-run support."
        warning "Cleanup has been disabled rather than run without a preview."
        return 1
    fi

    info "Previewing systemd temporary-file cleanup rules..."

    require_sudo || return 1

    if ! sudo systemd-tmpfiles --clean --dry-run; then
        error "Temporary-file cleanup preview failed."
        return 1
    fi

    if ! confirm_action \
        "Apply the systemd temporary-file cleanup rules shown above."
    then
        info "Operation cancelled."
        return 0
    fi

    if sudo systemd-tmpfiles --clean; then
        success "Temporary-file cleanup completed."
    else
        error "Temporary-file cleanup failed."
        return 1
    fi
}

# ------------------------------------------------------------
# Old report cleanup
# ------------------------------------------------------------

clean_old_reports() {
    section "Old Report Cleanup"

    local report_dir="$SYSMAINT_ROOT/reports"
    local -a old_reports=()

    if [[ ! -d "$report_dir" ]]; then
        info "Reports directory does not exist yet."
        return 0
    fi

    info "Configured report retention: ${REPORT_RETENTION_DAYS} days"

    mapfile -t old_reports < <(
        find "$report_dir" \
            -maxdepth 1 \
            -type f \
            \( -name '*.txt' -o -name '*.csv' \) \
            -mtime "+${REPORT_RETENTION_DAYS}" \
            2>/dev/null | sort
    )

    if (( ${#old_reports[@]} == 0 )); then
        success "No reports older than ${REPORT_RETENTION_DAYS} days were found."
        return 0
    fi

    info "Reports eligible for removal: ${#old_reports[@]}"
    printf '\n'
    printf '  %s\n' "${old_reports[@]}"

    if ! confirm_action \
        "Remove the ${#old_reports[@]} old report file(s) listed above?"
    then
        info "Operation cancelled."
        return 0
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
        success "Removed ${deleted} report file(s) older than ${REPORT_RETENTION_DAYS} days."
    else
        warning "Removed ${deleted} file(s), but ${failed} failed."
        return 1
    fi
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
    section "Package Upgrades"

    info "Checking currently available updates..."

    apt list --upgradable 2>/dev/null || true

    if ! confirm_action \
        "This will install available package upgrades."
    then
        info "Operation cancelled."
        return 0
    fi

    require_sudo || return 1

    # APT provides its own final package-change confirmation.
    sudo apt-get upgrade
}

# ------------------------------------------------------------
# Command help
# ------------------------------------------------------------

show_action_help() {
    printf '%s\n' \
        "SYSMAINT MAINTENANCE ACTIONS" \
        "" \
        "Usage: sysmaint maintenance <action>" \
        "" \
        "Actions:" \
        "  audit          Run read-only maintenance audit" \
        "  clean-cache    Clear downloaded APT archives" \
        "  autoremove     Review and remove unused packages" \
        "  journal-clean  Apply configured journal limits" \
        "  temp-clean     Preview and apply systemd temp cleanup" \
        "  clean-reports  Remove reports older than configured retention" \
        "  update-index   Refresh APT package lists" \
        "  upgrade        Install available package upgrades" \
        "  help           Display this help"
}

# ------------------------------------------------------------
# Main action dispatcher
# ------------------------------------------------------------

# Reject extra arguments before dispatching an action.
# This prevents commands such as "clean-cache --help" from
# accidentally starting an operation.
if (( $# > 1 )); then
    error "Unexpected extra arguments: ${*:2}"
    show_action_help
    exit 2
fi

case "${1:-help}" in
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
        clean_old_reports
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
        error "Unknown maintenance action: $1"
        show_action_help
        exit 1
        ;;
esac
