#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Targeted Problem Investigation Engine
# File: modules/investigate/investigate.sh
# Version: 0.8.0
# Deep, read-only multi-stage diagnostics by topic or Finding ID
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

# Reject unexpected arguments before running any diagnostics.
if (( $# > 2 )); then
    error "Unexpected investigate arguments: ${*:3}"
    info "Usage: knownstate investigate <topic | KNOWNSTATE_FINDING_ID> [KEY=VALUE | unit]"
    exit 2
fi

show_help() {
    cat <<'HELP'
KNOWNSTATE TARGETED INVESTIGATION ENGINE

Usage:
    knownstate investigate <topic | KNOWNSTATE_FINDING_ID> [KEY=VALUE | unit]

Context substitution:
    Diagnostic and remediation commands use {KEY} placeholders. Pass
    KEY=VALUE pairs to substitute them, or a bare value to set UNIT.

Topics:
    storage     Filesystem capacity, inode hotspots, mounts, and large directories
    services    Failed system/user units, recent unit logs, and boot journal errors
    boot        Boot critical chain, slowest startup units, kernel faults, and crash files
    network     Interface addresses, routes, DNS status, and listening sockets
    resources   Top CPU/memory processes, swap breakdown, and zombie process trees
    security    UID 0 accounts, UFW status, AppArmor profiles, and temp permissions

Examples:
    knownstate investigate storage
    knownstate investigate services
    knownstate investigate KNOWNSTATE_ZOMBIE_PROCESSES_FOUND
    knownstate investigate KNOWNSTATE_SERVICE_FAILURE UNIT=apport-autoreport.service
    knownstate investigate KNOWNSTATE_SERVICE_FAILURE apport-autoreport.service
HELP
}

# ------------------------------------------------------------
# Lookup Finding ID metadata from diagnostic_catalog.json
# ------------------------------------------------------------

investigate_finding_id() {
    local fid="$1"
    local target="${2:-}"

    section "Catalog Lookup: $fid"

    # Delegate catalog lookup, {KEY} substitution, and formatting to the
    # unified findings engine. A bare value preserves the historical
    # behavior of being treated as the UNIT placeholder.
    if [[ -z "$target" ]]; then
        python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate \
            "$fid" --catalog "$KNOWNSTATE_CATALOG_FILE"
    elif [[ "$target" == *=* ]]; then
        python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate \
            "$fid" "$target" --catalog "$KNOWNSTATE_CATALOG_FILE"
    else
        python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-investigate \
            "$fid" "UNIT=$target" --catalog "$KNOWNSTATE_CATALOG_FILE"
    fi
}

# ------------------------------------------------------------
# Domain-specific multi-stage read-only investigations
# ------------------------------------------------------------

investigate_storage() {
    section "Stage 1: Filesystem Capacity & Inodes"
    df -hT -x tmpfs -x devtmpfs -x squashfs 2>/dev/null || df -h
    printf '\n'
    df -ih -x tmpfs -x devtmpfs -x squashfs 2>/dev/null || df -i

    section "Stage 2: Active Block Mounts & Options"
    findmnt --real --output TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null || mount

    section "Stage 3: Largest Directories in $HOME"
    du -xhd 2 "$HOME" 2>/dev/null | sort -hr | head -n 15
}

investigate_services() {
    section "Stage 1: Failed System & User Units"
    systemctl --failed --no-pager 2>/dev/null || true
    printf '\n'
    systemctl --user --failed --no-pager 2>/dev/null || true

    section "Stage 2: Current Boot Error-Priority Journal (Grouped)"
    if command_exists journalctl; then
        local journal_errors
        journal_errors=$(journalctl -p 3 -b --no-pager -o cat 2>/dev/null |
            grep -v '^-- ' || true)

        # Match boot_audit.sh: configured benign desktop/Bluetooth noise never
        # reaches the investigation output. An empty setting keeps every line.
        if [[ -n "${IGNORED_JOURNAL_REGEX:-}" && -n "$journal_errors" ]]; then
            journal_errors=$(printf '%s\n' "$journal_errors" |
                grep -viE "$IGNORED_JOURNAL_REGEX" || true)
        fi

        # Ignored transient boot units (e.g. apport-autoreport.service) are
        # stripped literally, so no regex metacharacters in unit names matter.
        if [[ -n "${IGNORED_BOOT_UNITS:-}" && -n "$journal_errors" ]]; then
            local ignored_unit
            while IFS= read -r ignored_unit; do
                if [[ -z "$ignored_unit" ]]; then
                    continue
                fi
                journal_errors=$(printf '%s\n' "$journal_errors" |
                    grep -vF -- "$ignored_unit" || true)
            done < <(printf '%s\n' "$IGNORED_BOOT_UNITS" |
                tr ', \t' '\n\n\n' | sed '/^$/d')
        fi

        # -o cat emits the message only, so grouping reflects the actual
        # message signature instead of the hostname field.
        if [[ -n "$journal_errors" ]]; then
            printf '%s\n' "$journal_errors" |
                sed -E 's/[0-9]+/N/g' | sort | uniq -c | sort -nr | head -n 15
        else
            info "No error-priority journal entries remain after noise filtering."
        fi

        printf '\n--- Recent Error Lines ---\n'
        if [[ -n "$journal_errors" ]]; then
            printf '%s\n' "$journal_errors" | head -n 20
        fi
    fi
}

investigate_boot() {
    section "Stage 1: Boot Duration & Critical Chain"
    if command_exists systemd-analyze; then
        systemd-analyze 2>/dev/null || true
        printf '\n'
        systemd-analyze critical-chain 2>/dev/null | head -n 20 || true
    fi

    section "Stage 2: Top 10 Slowest Startup Units"
    if command_exists systemd-analyze; then
        systemd-analyze blame 2>/dev/null | head -n 10 || true
    else
        info "systemd-analyze is unavailable."
    fi

    section "Stage 3: Kernel Faults & /var/crash Contents"
    journalctl -k -b -p err --no-pager -n 20 2>/dev/null || true
    ls -lh /var/crash 2>/dev/null || info "/var/crash not present."
}

investigate_network() {
    section "Stage 1: Interfaces & Routing Table"
    if command_exists ip; then
        ip -brief addr 2>/dev/null || true
        printf '\n'
        ip route show 2>/dev/null || true
    else
        info "ip (iproute2) is unavailable."
    fi

    section "Stage 2: DNS Resolver Status"
    if command_exists resolvectl; then
        resolvectl status 2>/dev/null | head -n 25 || true
    else
        cat /etc/resolv.conf 2>/dev/null || true
    fi

    section "Stage 3: Listening Sockets"
    if command_exists ss; then
        ss -tulnp 2>/dev/null | head -n 25 || ss -tuln 2>/dev/null
    else
        info "ss (iproute2) is unavailable."
    fi
}

investigate_resources() {
    section "Stage 1: Memory, Swap & Load Snapshot"
    free -h 2>/dev/null || true
    printf '\n'
    uptime 2>/dev/null || true

    section "Stage 2: Top 10 Memory-Consuming Processes"
    ps -eo pid,ppid,user,%mem,%cpu,rss,comm --sort=-%mem 2>/dev/null | head -n 11

    section "Stage 3: Top 10 CPU-Consuming Processes"
    ps -eo pid,ppid,user,%cpu,%mem,state,comm --sort=-%cpu 2>/dev/null | head -n 11

    section "Stage 4: Defunct (Zombie) Processes & Parents"
    local zombies
    zombies=$(ps -eo pid,ppid,user,state,comm 2>/dev/null | awk '$4 ~ /^Z/ {print $0}')
    if [[ -n "$zombies" ]]; then
        printf '%s\n' "$zombies"
    else
        success "No zombie processes currently active."
    fi
}

investigate_security() {
    section "Stage 1: Privileged Accounts & Sudo Group"
    awk -F: '$3 == 0 {print $0}' /etc/passwd 2>/dev/null
    getent group sudo 2>/dev/null || true

    section "Stage 2: Firewall & Mandatory Access Control"
    grep -E '^(ENABLED|DEFAULT_)' /etc/ufw/ufw.conf /etc/default/ufw 2>/dev/null || true
    cat /sys/kernel/security/lsm 2>/dev/null || true
    printf '\n'

    section "Stage 3: External-Facing Listening Sockets"
    if command_exists ss; then
        ss -tuln 2>/dev/null | grep -Ev '127\.0\.0\.|\[::1\]' || true
    else
        info "ss (iproute2) is unavailable."
    fi
}

# ------------------------------------------------------------
# Entrypoint
# ------------------------------------------------------------

target="${1:-help}"
extra_arg="${2:-}"

case "$target" in
    help|-h|--help)
        show_help
        ;;
    KNOWNSTATE_*)
        banner
        # Propagate catalog lookup failures (missing catalog or unknown ID)
        # instead of silently continuing with a zero exit status.
        if ! investigate_finding_id "$target" "$extra_arg"; then
            exit 1
        fi
        case "$target" in
            KNOWNSTATE_DISK_*|KNOWNSTATE_INODE_*|KNOWNSTATE_LARGE_*|KNOWNSTATE_OLD_DOWNLOADS*|KNOWNSTATE_MOUNTS_*|KNOWNSTATE_RO_MOUNT*|KNOWNSTATE_FSTAB_*|KNOWNSTATE_TREND_DISK*)
                investigate_storage
                ;;
            KNOWNSTATE_SERVICE_*|KNOWNSTATE_JOURNAL_*|KNOWNSTATE_TREND_NEW_FAILURES|KNOWNSTATE_TREND_JOURNAL*)
                investigate_services
                ;;
            KNOWNSTATE_BOOT_*|KNOWNSTATE_KERNEL_*|KNOWNSTATE_CRASH_*)
                investigate_boot
                ;;
            KNOWNSTATE_NET_*)
                investigate_network
                ;;
            KNOWNSTATE_MEMORY_*|KNOWNSTATE_SWAP_*|KNOWNSTATE_CPU_*|KNOWNSTATE_ZOMBIE_*)
                investigate_resources
                ;;
            KNOWNSTATE_SECURITY_*|KNOWNSTATE_FIREWALL_*|KNOWNSTATE_APPARMOR_*|KNOWNSTATE_TMP_*)
                investigate_security
                ;;
        esac
        ;;
    storage)   banner; investigate_storage ;;
    services)  banner; investigate_services ;;
    boot)      banner; investigate_boot ;;
    network)   banner; investigate_network ;;
    resources) banner; investigate_resources ;;
    security)  banner; investigate_security ;;
    *)
        error "Unknown investigation target: $target"
        show_help
        exit 2
        ;;
esac
