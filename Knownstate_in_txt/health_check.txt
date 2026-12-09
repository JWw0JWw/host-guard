#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - System Health Audit Module
# File: modules/health/health_check.sh
# Version: 0.7.0
# Read-only system health and baseline diagnostics
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

DISK_WARN_PERCENT="${DISK_WARN_PERCENT:-80}"
DISK_CRIT_PERCENT="${DISK_CRIT_PERCENT:-90}"
INODE_WARN_PERCENT="${INODE_WARN_PERCENT:-80}"
INODE_CRIT_PERCENT="${INODE_CRIT_PERCENT:-90}"
MEM_WARN_PERCENT="${MEM_WARN_PERCENT:-85}"
MEM_CRIT_PERCENT="${MEM_CRIT_PERCENT:-95}"
SWAP_WARN_PERCENT="${SWAP_WARN_PERCENT:-50}"

# Tests source this module to exercise helpers without a full audit run.
if [[ -n "${KNOWNSTATE_HEALTH_NO_AUTORUN:-}" ]]; then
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
            info "Usage: knownstate health [--full|--quiet] [--notify]"
            exit 0
            ;;
        *)
            error "Unexpected health arguments: $*"
            info "Usage: knownstate health [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

# Start findings only after flags validate so invalid usage leaks nothing.
init_findings "health"

# ------------------------------------------------------------
# System identity & uptime
# ------------------------------------------------------------

check_system_info() {
    section "System Overview"

    info "Hostname : $(hostname)"
    info "Kernel   : $(uname -r)"
    info "Uptime   : $(uptime -p 2>/dev/null || uptime)"
    info "Load Avg : $(cut -d ' ' -f 1-3 /proc/loadavg 2>/dev/null || echo 'unavailable')"
}

# ------------------------------------------------------------
# Root disk space
# ------------------------------------------------------------

check_disk_space() {
    section "Root Filesystem Capacity"

    local usage_raw
    usage_raw=$(df -P / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}')

    if [[ -z "$usage_raw" || ! "$usage_raw" =~ ^[0-9]+$ ]]; then
        error "Unable to determine root filesystem usage."
        record_finding "CRITICAL" "KNOWNSTATE_DISK_SPACE_UNKNOWN" \
            "Unable to determine root filesystem usage" "" ""
        return
    fi

    info "Root (/) disk usage: ${usage_raw}% (Warn: ${DISK_WARN_PERCENT}%, Crit: ${DISK_CRIT_PERCENT}%)"

    if (( usage_raw >= DISK_CRIT_PERCENT )); then
        error "Root filesystem usage is critical (${usage_raw}%)."
        record_finding "CRITICAL" "KNOWNSTATE_DISK_SPACE_CRITICAL" \
            "Root filesystem usage is ${usage_raw}% (threshold ${DISK_CRIT_PERCENT}%)" \
            "df -P / reported ${usage_raw}%" ""
    elif (( usage_raw >= DISK_WARN_PERCENT )); then
        warning "Root filesystem usage is elevated (${usage_raw}%)."
        record_finding "WARN" "KNOWNSTATE_DISK_SPACE_HIGH" \
            "Root filesystem usage is ${usage_raw}% (threshold ${DISK_WARN_PERCENT}%)" \
            "df -P / reported ${usage_raw}%" ""
    else
        success "Root filesystem capacity is healthy (${usage_raw}% used)."
        record_finding "PASS" "KNOWNSTATE_DISK_SPACE_OK" \
            "Root filesystem usage is ${usage_raw}%" "" ""
    fi
}

# ------------------------------------------------------------
# Root inode usage
# ------------------------------------------------------------

check_inodes() {
    section "Filesystem Inode Usage"

    local inode_raw
    inode_raw=$(df -Pi / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}')

    if [[ -z "$inode_raw" || ! "$inode_raw" =~ ^[0-9]+$ ]]; then
        info "Inode percentage unavailable for root filesystem."
        return
    fi

    info "Root (/) inode usage: ${inode_raw}%"

    if (( inode_raw >= INODE_CRIT_PERCENT )); then
        error "Root inode usage is critical (${inode_raw}%)."
        record_finding "CRITICAL" "KNOWNSTATE_INODE_CRITICAL" \
            "Root inode usage is ${inode_raw}% (threshold ${INODE_CRIT_PERCENT}%)" \
            "df -Pi / reported ${inode_raw}%" ""
    elif (( inode_raw >= INODE_WARN_PERCENT )); then
        warning "Root inode usage is elevated (${inode_raw}%)."
        record_finding "WARN" "KNOWNSTATE_INODE_HIGH" \
            "Root inode usage is ${inode_raw}% (threshold ${INODE_WARN_PERCENT}%)" \
            "df -Pi / reported ${inode_raw}%" ""
    else
        success "Filesystem inode usage is healthy (${inode_raw}% used)."
        record_finding "PASS" "KNOWNSTATE_INODE_OK" \
            "Root inode usage is ${inode_raw}%" "" ""
    fi
}

# ------------------------------------------------------------
# Memory and swap pressure
# ------------------------------------------------------------

check_memory() {
    section "Memory & Swap Pressure"

    local mem_total mem_avail mem_used_pct
    mem_total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    mem_avail=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)

    if [[ -n "$mem_total" && -n "$mem_avail" && "$mem_total" -gt 0 ]]; then
        mem_used_pct=$(( (mem_total - mem_avail) * 100 / mem_total ))
        info "Physical RAM used: ${mem_used_pct}% (Warn: ${MEM_WARN_PERCENT}%, Crit: ${MEM_CRIT_PERCENT}%)"

        if (( mem_used_pct >= MEM_CRIT_PERCENT )); then
            error "Physical memory usage is critical (${mem_used_pct}%)."
            record_finding "CRITICAL" "KNOWNSTATE_MEMORY_CRITICAL" \
                "Physical memory usage is ${mem_used_pct}%" \
                "MemAvailable=${mem_avail}kB / MemTotal=${mem_total}kB" ""
        elif (( mem_used_pct >= MEM_WARN_PERCENT )); then
            warning "Physical memory usage is high (${mem_used_pct}%)."
            record_finding "WARN" "KNOWNSTATE_MEMORY_HIGH" \
                "Physical memory usage is ${mem_used_pct}%" \
                "MemAvailable=${mem_avail}kB / MemTotal=${mem_total}kB" ""
        else
            success "Physical memory usage is normal (${mem_used_pct}%)."
            record_finding "PASS" "KNOWNSTATE_MEMORY_OK" \
                "Physical memory usage is ${mem_used_pct}%" "" ""
        fi
    fi

    local swap_total swap_free swap_used_pct
    swap_total=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    swap_free=$(awk '/^SwapFree:/ {print $2}' /proc/meminfo 2>/dev/null)

    if [[ -n "$swap_total" && "$swap_total" -gt 0 && -n "$swap_free" ]]; then
        swap_used_pct=$(( (swap_total - swap_free) * 100 / swap_total ))
        info "Swap space used: ${swap_used_pct}% (Warn: ${SWAP_WARN_PERCENT}%)"

        if (( swap_used_pct >= SWAP_WARN_PERCENT )); then
            warning "Swap utilization is elevated (${swap_used_pct}%)."
            record_finding "WARN" "KNOWNSTATE_SWAP_HIGH" \
                "Swap space utilization is ${swap_used_pct}%" \
                "SwapFree=${swap_free}kB / SwapTotal=${swap_total}kB" ""
        else
            success "Swap utilization is normal (${swap_used_pct}%)."
            record_finding "PASS" "KNOWNSTATE_SWAP_OK" \
                "Swap space utilization is ${swap_used_pct}%" "" ""
        fi
    else
        info "No active swap space configured."
    fi
}

# ------------------------------------------------------------
# Failed systemd services (system & user)
# ------------------------------------------------------------

check_services() {
    section "Systemd Service Status"

    if ! command_exists systemctl; then
        info "systemctl not available; skipping service check."
        return
    fi

    local -a sys_failed=()
    local -a usr_failed=()

    mapfile -t sys_failed < <(
        systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}'
    )
    mapfile -t usr_failed < <(
        systemctl --user --failed --no-legend --plain 2>/dev/null | awk '{print $1}'
    )

    local total_failed=$(( ${#sys_failed[@]} + ${#usr_failed[@]} ))

    if (( total_failed == 0 )); then
        success "All system and user systemd units are healthy (0 failed)."
        record_finding "PASS" "KNOWNSTATE_SERVICE_OK" \
            "All system and user systemd units are healthy" "" ""
        return
    fi

    warning "Failed systemd units detected: ${total_failed}"
    local unit
    for unit in "${sys_failed[@]}"; do
        [[ -z "$unit" ]] && continue
        warning "  Failed system unit: $unit"
        record_finding "WARN" "KNOWNSTATE_SERVICE_FAILURE" \
            "Systemd unit failed: $unit" \
            "systemctl --failed listed $unit" \
            "UNIT=$unit"
    done

    for unit in "${usr_failed[@]}"; do
        [[ -z "$unit" ]] && continue
        warning "  Failed user unit: $unit"
        record_finding "WARN" "KNOWNSTATE_SERVICE_FAILURE" \
            "User systemd unit failed: $unit" \
            "systemctl --user --failed listed $unit" \
            "UNIT=--user $unit"
    done
}

# ------------------------------------------------------------
# Pending reboot
# ------------------------------------------------------------
# Boot-journal error categorization lives in boot_audit.sh so the
# same journal lines are not reported twice during an overview.

check_reboot_status() {
    section "Reboot Status"

    if [[ -f /var/run/reboot-required ]]; then
        notice "System reboot is required to apply pending updates."
        record_finding "NOTICE" "KNOWNSTATE_REBOOT_REQUIRED" \
            "System reboot required to apply updates" \
            "/var/run/reboot-required exists" ""
    else
        success "No pending system reboot required."
        record_finding "PASS" "KNOWNSTATE_REBOOT_NOT_REQUIRED" \
            "No pending system reboot required" "" ""
    fi
}

# ------------------------------------------------------------
# CPU load & zombie process analysis
# ------------------------------------------------------------

check_resource_pressure() {
    section "Resource Pressure & Process Health"

    local cores load_5m
    cores=$(nproc 2>/dev/null || echo 1)
    load_5m=$(awk '{print $2}' /proc/loadavg 2>/dev/null || echo "0")

    info "Logical CPU cores: ${cores} | 5-min load average: ${load_5m}"

    if awk -v l="$load_5m" -v c="$cores" 'BEGIN { exit !(l > c) }'; then
        warning "5-minute load average (${load_5m}) exceeds logical CPU cores (${cores})."
        ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu 2>/dev/null | head -n 6
        record_finding "WARN" "KNOWNSTATE_CPU_LOAD_HIGH" \
            "5-minute load average (${load_5m}) exceeds logical CPU count (${cores})" \
            "load_5m=${load_5m}, cores=${cores}" ""
    else
        success "CPU load average is within normal core capacity (${load_5m} / ${cores} cores)."
        record_finding "PASS" "KNOWNSTATE_CPU_LOAD_OK" \
            "CPU load average (${load_5m}) is within ${cores}-core capacity" "" ""
    fi

    local zombie_count
    zombie_count=$(ps -eo state= 2>/dev/null | grep -c '^Z' || true)

    if (( zombie_count > 0 )); then
        warning "Detected ${zombie_count} defunct (zombie) process(es)."
        ps -eo pid,ppid,user,state,comm 2>/dev/null | awk '$4 ~ /^Z/ {print "  " $0}'
        record_finding "WARN" "KNOWNSTATE_ZOMBIE_PROCESSES_FOUND" \
            "Detected ${zombie_count} defunct zombie process(es)" \
            "ps reported ${zombie_count} processes in Z state" ""
    else
        success "No defunct zombie processes detected."
        record_finding "PASS" "KNOWNSTATE_ZOMBIE_PROCESSES_NONE" \
            "No defunct zombie processes detected" "" ""
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

run_health_audit() {
    banner
    check_system_info
    check_disk_space
    check_inodes
    check_memory
    check_resource_pressure
    check_services
    check_reboot_status
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_health_audit
    finalize_findings
else
    knownstate_report_module "health" "KNOWNSTATE SYSTEM HEALTH AUDIT" \
        run_health_audit "knownstate health --full"
fi
