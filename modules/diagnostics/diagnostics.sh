#!/usr/bin/env bash

# ============================================================
# SYSMAINT - System Diagnostics
# File: modules/diagnostics/diagnostics.sh
# ============================================================

set -o nounset

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$SYSMAINT_ROOT/lib/common.sh"
source "$SYSMAINT_ROOT/config/settings.conf"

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

sysmaint_init

if [[ "${SYSMAINT_OVERVIEW_MODE:-0}" != "1" ]]; then
    REPORT_FILE="$SYSMAINT_ROOT/reports/diagnostics_$(date +%Y%m%d_%H%M%S).txt"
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

# ------------------------------------------------------------
# Firmware information
# ------------------------------------------------------------

section "System Firmware"

if [[ -d /sys/firmware/efi ]]; then
    info "UEFI firmware interface detected."
else
    info "UEFI runtime directory not present; system may have booted using legacy BIOS."
fi

# ------------------------------------------------------------
# Completion
# ------------------------------------------------------------

section "Diagnostics Complete"

if [[ "${SYSMAINT_OVERVIEW_MODE:-0}" == "1" ]]; then
    info "Output included in the overview report."
else
    info "Report saved to: $REPORT_FILE"
fi

info "Diagnostics are read-only. No system settings or files were modified."
