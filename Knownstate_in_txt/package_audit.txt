#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Package Inventory & Database Audit Module
# File: modules/packages/package_audit.sh
# Version: 0.7.0
# Read-only package manager health and inventory audit
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

# Tests source this module to exercise helpers without a full audit run.
if [[ -n "${KNOWNSTATE_PACKAGES_NO_AUTORUN:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi

while (( $# > 0 )); do
    case "$1" in
        --full)
            KNOWNSTATE_TERMINAL_DETAIL="full"
            ;;
        --quiet)
            KNOWNSTATE_TERMINAL_DETAIL="quiet"
            ;;
        --notify)
            KNOWNSTATE_NOTIFY_REQUESTED=1
            ;;
        help|-h|--help)
            info "Usage: knownstate packages [--full|--quiet] [--notify]"
            exit 0
            ;;
        *)
            error "Unexpected package arguments: $*"
            info "Usage: knownstate packages [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

# Start findings only after flags validate so invalid usage leaks nothing.
init_findings "packages"

# ------------------------------------------------------------
# Package database integrity (read-only, no root lock needed)
# ------------------------------------------------------------

check_package_database() {
    section "Package Database Integrity"

    if ! command_exists dpkg || ! command_exists dpkg-query; then
        info "APT/dpkg not available on this system."
        return
    fi

    local dpkg_audit=""
    local broken_pkgs=""
    local db_ok=1

    dpkg_audit=$(dpkg --audit 2>&1 || true)
    if [[ -n "$dpkg_audit" ]]; then
        warning "dpkg --audit reported incomplete or broken packages:"
        printf '%s\n' "$dpkg_audit"
        db_ok=0
    fi

        broken_pkgs=$(dpkg-query -f '${Status}\t${Package}\n' -W 2>/dev/null \
        | awk -F'\t' '$1 != "install ok installed" && $1 != "deinstall ok config-files" {print $0}')

    if [[ -n "$broken_pkgs" ]]; then
        warning "Packages in non-standard dpkg states detected:"
        printf '%s\n' "$broken_pkgs"
        db_ok=0
    fi

    if (( db_ok == 1 )); then
        success "Debian/APT package database is consistent."
        record_finding "PASS" "KNOWNSTATE_PACKAGE_DB_OK" \
            "Debian/APT package database is consistent" "" ""
    else
        record_finding "WARN" "KNOWNSTATE_PACKAGE_DB_ISSUE" \
            "Package database inconsistency or broken packages detected" \
            "dpkg --audit or dpkg-query reported non-installed states" ""
    fi
}

# ------------------------------------------------------------
# Held packages
# ------------------------------------------------------------

check_held_packages() {
    section "Held Packages"

    if ! command_exists apt-mark; then
        return
    fi

    local -a held=()
    mapfile -t held < <(apt-mark showhold 2>/dev/null)

    if (( ${#held[@]} == 0 )); then
        success "No packages are currently held back."
    else
        info "Held packages (${#held[@]}): ${held[*]}"
        record_finding "INFO" "KNOWNSTATE_PACKAGE_HELD" \
            "${#held[@]} package(s) are held back from upgrades: ${held[*]}" \
            "apt-mark showhold" ""
    fi
}

# ------------------------------------------------------------
# Installed package inventory
# ------------------------------------------------------------

check_package_inventory() {
    section "Installed Package Inventory"

    if command_exists dpkg-query; then
        local deb_count
        deb_count=$(dpkg-query -f '${Status}\n' -W 2>/dev/null | grep -c '^install ok installed$' || true)
        info "Installed DEB packages : $deb_count"
    fi

    if command_exists snap; then
        local snap_count
        snap_count=$(snap list 2>/dev/null | tail -n +2 | wc -l)
        info "Installed Snap packages: $snap_count"
    fi

    if command_exists flatpak; then
        local flatpak_count
        flatpak_count=$(flatpak list --app 2>/dev/null | wc -l)
        info "Installed Flatpak apps : $flatpak_count"
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

run_package_audit() {
    banner
    check_package_database
    check_held_packages
    check_package_inventory
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_package_audit
    finalize_findings
else
    knownstate_report_module "packages" "KNOWNSTATE PACKAGES AUDIT" \
        run_package_audit "knownstate packages --full"
fi
