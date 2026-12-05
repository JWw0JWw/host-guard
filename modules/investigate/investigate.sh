#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Targeted Problem Investigation Engine
# File: modules/investigate/investigate.sh
# Version: 0.5.0
# Deep, read-only multi-stage diagnostics by topic or Finding ID
# ============================================================

set -o nounset

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$SYSMAINT_ROOT/lib/common.sh"

SYSMAINT_CONFIG="$SYSMAINT_ROOT/config/settings.conf"
if [[ -f "$SYSMAINT_CONFIG" ]]; then
    source "$SYSMAINT_CONFIG"
fi

show_help() {
    cat <<'HELP'
SYSMAINT TARGETED INVESTIGATION ENGINE

Usage:
    sysmaint investigate <topic | SYSMAINT_FINDING_ID> [extra_arg]

Topics:
    storage     Filesystem capacity, inode hotspots, mounts, and large directories
    services    Failed system/user units, recent unit logs, and boot journal errors
    boot        Boot critical chain, slowest startup units, kernel faults, and crash files
    network     Interface addresses, routes, DNS status, and listening sockets
    resources   Top CPU/memory processes, swap breakdown, and zombie process trees
    security    UID 0 accounts, UFW status, AppArmor profiles, and temp permissions

Examples:
    sysmaint investigate storage
    sysmaint investigate services
    sysmaint investigate SYSMAINT_ZOMBIE_PROCESSES_FOUND
    sysmaint investigate SYSMAINT_SERVICE_FAILURE apport-autoreport.service
HELP
}

# ------------------------------------------------------------
# Lookup Finding ID metadata from diagnostic_catalog.json
# ------------------------------------------------------------

investigate_finding_id() {
    local fid="$1"
    local extra="${2:-}"

    section "Catalog Lookup: $fid"

    python3 - "$SYSMAINT_CATALOG_FILE" "$fid" "$extra" <<'PY'
import json, sys
from pathlib import Path

cat_path = Path(sys.argv[1])
fid = sys.argv[2]
extra = sys.argv[3]

if not cat_path.is_file():
    print("[FAIL] Diagnostic catalog not found.")
    sys.exit(1)

data = json.loads(cat_path.read_text(encoding="utf-8")).get("findings", {})
entry = data.get(fid)
if not entry:
    print(f"[FAIL] Unknown Finding ID: {fid}")
    sys.exit(1)

print(f"Category     : {entry.get('category', 'unknown')}")
print(f"Severity     : {entry.get('default_severity', 'INFO')}")
print(f"Title        : {entry.get('title', '')}")
print(f"Significance : {entry.get('significance', '')}")

diags = entry.get("diagnostics", [])
if diags:
    print("\nRecommended Diagnostic Commands:")
    for idx, cmd in enumerate(diags, 1):
        if extra:
            cmd = cmd.replace("{UNIT}", extra)
        print(f"  {idx}. {cmd}")

rem = entry.get("remediation")
if rem:
    print(f"\nGuided Remediation (Level {rem.get('level', 2)}):")
    print(f"  Action  : {rem.get('description', '')}")
    print(f"  Command : {rem.get('command', '')}")
PY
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
        journalctl -p 3 -b --no-pager -o short-monotonic 2>/dev/null \
            | awk '{print $2}' | sort | uniq -c | sort -nr | head -n 15
        printf '\n--- Recent Error Lines ---\n'
        journalctl -p 3 -b --no-pager -n 20 2>/dev/null || true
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
    systemd-analyze blame 2>/dev/null | head -n 10 || true

    section "Stage 3: Kernel Faults & /var/crash Contents"
    journalctl -k -b -p err --no-pager -n 20 2>/dev/null || true
    ls -lh /var/crash 2>/dev/null || info "/var/crash not present."
}

investigate_network() {
    section "Stage 1: Interfaces & Routing Table"
    ip -brief addr 2>/dev/null || true
    printf '\n'
    ip route show 2>/dev/null || true

    section "Stage 2: DNS Resolver Status"
    if command_exists resolvectl; then
        resolvectl status 2>/dev/null | head -n 25 || true
    else
        cat /etc/resolv.conf 2>/dev/null || true
    fi

    section "Stage 3: Listening Sockets"
    ss -tulnp 2>/dev/null | head -n 25 || ss -tuln 2>/dev/null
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
    ss -tuln 2>/dev/null | grep -Ev '127\.0\.0\.|\[::1\]' || true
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
    SYSMAINT_*)
        banner
        investigate_finding_id "$target" "$extra_arg"
        case "$target" in
            SYSMAINT_DISK_*|SYSMAINT_INODE_*|SYSMAINT_LARGE_*|SYSMAINT_OLD_DOWNLOADS*|SYSMAINT_MOUNTS_*|SYSMAINT_RO_MOUNT*|SYSMAINT_FSTAB_*|SYSMAINT_TREND_DISK*)
                investigate_storage
                ;;
            SYSMAINT_SERVICE_*|SYSMAINT_JOURNAL_*|SYSMAINT_TREND_NEW_FAILURES|SYSMAINT_TREND_JOURNAL*)
                investigate_services
                ;;
            SYSMAINT_BOOT_*|SYSMAINT_KERNEL_*|SYSMAINT_CRASH_*)
                investigate_boot
                ;;
            SYSMAINT_NET_*)
                investigate_network
                ;;
            SYSMAINT_MEMORY_*|SYSMAINT_SWAP_*|SYSMAINT_CPU_*|SYSMAINT_ZOMBIE_*)
                investigate_resources
                ;;
            SYSMAINT_SECURITY_*|SYSMAINT_FIREWALL_*|SYSMAINT_APPARMOR_*|SYSMAINT_TMP_*)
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
        exit 1
        ;;
esac
