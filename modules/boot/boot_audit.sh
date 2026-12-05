#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Boot, Kernel & System Failure Audit Module
# File: modules/boot/boot_audit.sh
# Version: 0.5.0
# Read-only analysis of boot timing, kernel faults, and crashes
# ============================================================

set -o nounset

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$SYSMAINT_ROOT/lib/common.sh"

SYSMAINT_CONFIG="$SYSMAINT_ROOT/config/settings.conf"
if [[ -f "$SYSMAINT_CONFIG" ]]; then
    source "$SYSMAINT_CONFIG"
fi

BOOT_WARN_SECONDS="${BOOT_WARN_SECONDS:-60}"

init_findings "boot"

# ------------------------------------------------------------
# Boot duration & slow startup units
# ------------------------------------------------------------

check_boot_timing() {
    section "System Boot Timing"

    if ! command_exists systemd-analyze; then
        info "systemd-analyze unavailable; skipping boot timing check."
        return
    fi

    local analyze_line
    analyze_line=$(systemd-analyze 2>/dev/null | head -n 1 || true)

    if [[ -z "$analyze_line" ]]; then
        info "Boot timing not yet finished (userspace still initializing)."
        return
    fi

    info "$analyze_line"

    local total_sec
    total_sec=$(python3 - "$analyze_line" <<'PY'
import re, sys
text = sys.argv[1]
m = re.search(r'=\s*(?:(\d+)min\s*)?([\d.]+)s', text)
if m:
    mins = float(m.group(1) or 0)
    secs = float(m.group(2))
    print(f"{mins * 60 + secs:.1f}")
PY
)

    if [[ -n "$total_sec" ]]; then
        if awk -v t="$total_sec" -v w="$BOOT_WARN_SECONDS" 'BEGIN { exit !(t > w) }'; then
            notice "Total boot duration (${total_sec}s) exceeded ${BOOT_WARN_SECONDS}s threshold."
            systemd-analyze blame 2>/dev/null | head -n 5 | sed 's/^/  /'
            record_finding "NOTICE" "SYSMAINT_BOOT_TIME_SLOW" \
                "Total system boot duration (${total_sec}s) exceeded ${BOOT_WARN_SECONDS}s" \
                "$analyze_line" ""
        else
            success "Total boot duration (${total_sec}s) is within ${BOOT_WARN_SECONDS}s threshold."
            record_finding "PASS" "SYSMAINT_BOOT_TIME_OK" \
                "System boot duration (${total_sec}s) is within expected threshold" "" ""
        fi
    fi
}

# ------------------------------------------------------------
# Kernel fault, OOM & hardware error analysis
# ------------------------------------------------------------

check_kernel_health() {
    section "Kernel Ring Buffer & Fault Signatures"

    if ! command_exists journalctl; then
        info "journalctl unavailable; skipping kernel log check."
        return
    fi

    local kern_errs
    kern_errs=$(journalctl -k -b --no-pager -q 2>/dev/null | grep -i -E 'oom-kill|out of memory|segfault|bug:|call trace|hardware error|mce:|i/o error|ext4-fs error' || true)

    local err_lines=0
    if [[ -n "$kern_errs" ]]; then
        err_lines=$(printf '%s\n' "$kern_errs" | wc -l)
    fi

    if (( err_lines > 0 )); then
        warning "Detected ${err_lines} kernel fault/error signature(s) in current boot:"
        printf '%s\n' "$kern_errs" | head -n 10 | sed 's/^/  /'
        record_finding "WARN" "SYSMAINT_KERNEL_ERRORS" \
            "Detected ${err_lines} kernel fault, OOM, or I/O error signature(s)" \
            "journalctl -k -b matched ${err_lines} fault lines" ""
    else
        success "No kernel oops, OOM, or critical hardware/I/O signatures in current boot."
        record_finding "PASS" "SYSMAINT_KERNEL_HEALTH_OK" \
            "No kernel oops, panic, or OOM events detected in current boot" "" ""
    fi
}

# ------------------------------------------------------------
# Crash dump artifacts in /var/crash
# ------------------------------------------------------------

check_crash_dumps() {
    section "System & Application Crash Artifacts (/var/crash)"

    if [[ ! -d /var/crash ]]; then
        success "/var/crash directory does not exist (0 crash reports)."
        record_finding "PASS" "SYSMAINT_CRASH_DUMPS_NONE" \
            "No crash reports found in /var/crash" "" ""
        return
    fi

    local -a crashes=()
    mapfile -t crashes < <(find /var/crash -maxdepth 1 -type f 2>/dev/null | sort)

    if (( ${#crashes[@]} == 0 )); then
        success "No crash report files found in /var/crash."
        record_finding "PASS" "SYSMAINT_CRASH_DUMPS_NONE" \
            "No crash reports found in /var/crash" "" ""
    else
        notice "Found ${#crashes[@]} crash artifact(s) in /var/crash:"
        local c
        for c in "${crashes[@]}"; do
            printf '  %s\n' "$(basename "$c")"
        done
        record_finding "NOTICE" "SYSMAINT_CRASH_DUMPS_FOUND" \
            "Found ${#crashes[@]} crash report file(s) in /var/crash" \
            "Files: $(basename -a "${crashes[@]}" | tr '\n' ' ')" ""
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

banner
check_boot_timing
check_kernel_health
check_crash_dumps

finalize_findings
