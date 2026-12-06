#!/usr/bin/env bash

# ============================================================
# SYSMAINT - System Diagnostics
# File: modules/diagnostics/diagnostics.sh
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$SYSMAINT_ROOT/lib/common.sh"
SYSMAINT_CONFIG="${SYSMAINT_SETTINGS_FILE:-$SYSMAINT_ROOT/config/settings.conf}"
sysmaint_source_settings "$SYSMAINT_CONFIG"

# ------------------------------------------------------------
# Help
# ------------------------------------------------------------

show_help() {
    cat <<'HELP'
SYSMAINT DIAGNOSTICS

Usage:
    sysmaint diagnostics
    sysmaint diagnostics help

Purpose:
    Generate a read-only inventory of system hardware and
    operating-system information.

Collected information:
    - Operating system and kernel
    - CPU information
    - Memory and swap
    - Storage devices and filesystems
    - PCI hardware and drivers
    - USB hardware
    - Network interface link state
    - Firmware boot mode

A timestamped report is saved in the reports directory.

No system settings or files are modified.
HELP
}

# Validate arguments before initializing or creating a report.
if (( $# > 1 )); then
    error "Unexpected diagnostics arguments: ${*:2}"
    show_help
    exit 2
fi

if (( $# == 1 )); then
    case "$1" in
        help|-h|--help)
            show_help
            exit 0
            ;;
        *)
            error "Unknown diagnostics option: $1"
            show_help
            exit 2
            ;;
    esac
fi

# ------------------------------------------------------------
# Report setup
# ------------------------------------------------------------

init_findings "diagnostics"

sysmaint_init

if [[ "${SYSMAINT_OVERVIEW_MODE:-0}" != "1" ]]; then
    REPORT_FILE="$SYSMAINT_REPORTS_DIR/diagnostics_$(date +%Y%m%d_%H%M%S).txt"
    # Show diagnostic output in the terminal and save a report.
    exec > >(tee "$REPORT_FILE") 2>&1
else
    REPORT_FILE="(included in overview report)"
fi

# ------------------------------------------------------------
# Optional command runner
# ------------------------------------------------------------

run_optional() {
    local title="$1"
    shift

    local executable="$1"

    section "$title"

    if command_exists "$executable"; then
        "$@"
    else
        info "Skipped: optional command '$executable' is unavailable."
    fi
}

# ------------------------------------------------------------
# Operating system and kernel
# ------------------------------------------------------------

show_system_information() {
    section "Operating System and Kernel"

    if [[ -r /etc/os-release ]]; then
        # This file provides the distribution's identification fields.
        source /etc/os-release
        printf 'Distribution: %s\n' "${PRETTY_NAME:-Unknown}"
    else
        warning "Operating-system identification file is unavailable."
    fi

    printf 'Hostname: %s\n' "$(hostname)"
    printf 'Kernel: %s\n' "$(uname -r)"
    printf 'Architecture: %s\n' "$(uname -m)"

    if command_exists uptime; then
        printf 'Uptime: %s\n' "$(uptime -p 2>/dev/null || uptime)"
    fi
}

# ------------------------------------------------------------
# Firmware boot mode
# ------------------------------------------------------------

check_firmware_mode() {
    section "System Firmware"

    if [[ -d /sys/firmware/efi ]]; then
        info "UEFI firmware interface detected."
        record_finding "INFO" "SYSMAINT_FIRMWARE_UEFI" \
            "System booted using UEFI firmware" \
            "/sys/firmware/efi is present" ""
    else
        info "UEFI runtime directory not present; system may have booted using legacy BIOS."
        record_finding "INFO" "SYSMAINT_FIRMWARE_BIOS" \
            "System appears to boot using legacy BIOS firmware" \
            "/sys/firmware/efi is absent" ""
    fi
}

# ------------------------------------------------------------
# Virtualization / container host detection
# ------------------------------------------------------------

check_virtualization() {
    section "Virtualization / Container Environment"

    local virt=""

    if command_exists systemd-detect-virt; then
        virt=$(systemd-detect-virt 2>/dev/null || true)
    fi

    if [[ -z "$virt" || "$virt" == "none" ]]; then
        if [[ -f /.dockerenv ]] ||
            grep -qE 'docker|lxc|kubepods' /proc/1/cgroup 2>/dev/null
        then
            virt="container"
        fi
    fi

    if [[ -n "$virt" && "$virt" != "none" ]]; then
        notice "Virtualization detected: $virt"
        record_finding "INFO" "SYSMAINT_DIAG_VIRTUALIZED" \
            "System is running virtualized ($virt)" \
            "systemd-detect-virt reported $virt" ""
    else
        info "No virtualization detected (bare metal)."
    fi
}

# ------------------------------------------------------------
# Main diagnostic run
# ------------------------------------------------------------

banner

info "Starting read-only system diagnostics"
info "Date: $(date '+%Y-%m-%d %H:%M:%S')"
info "Hostname: $(hostname)"

show_system_information

run_optional "CPU Information" lscpu

run_optional "Memory Information" free -h

run_optional "Swap Information" swapon --show

run_optional "Storage Devices" \
    lsblk -e 7 -o NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT,MODEL

run_optional "PCI Hardware and Drivers" lspci -nnk

run_optional "USB Hardware" lsusb

run_optional "Network Interface Link State" ip -brief link

check_firmware_mode
check_virtualization

# ------------------------------------------------------------
# Completion
# ------------------------------------------------------------

section "Diagnostics Complete"

success "Hardware and OS inventory collected."
record_finding "PASS" "SYSMAINT_DIAG_INVENTORY_OK" \
    "Hardware and OS inventory collected" "" ""

if [[ "${SYSMAINT_OVERVIEW_MODE:-0}" == "1" ]]; then
    info "Output included in the overview report."
else
    info "Report saved to: $REPORT_FILE"
fi

info "Diagnostics are read-only. No system settings or files were modified."

finalize_findings

if [[ "${SYSMAINT_OVERVIEW_MODE:-0}" != "1" ]]; then
    sysmaint_prune_reports "diagnostics"
fi
