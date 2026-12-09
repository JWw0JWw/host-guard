#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Boot, Kernel & System Failure Audit Module
# File: modules/boot/boot_audit.sh
# Version: 0.7.0
# Read-only analysis of boot timing, categorized kernel faults,
# categorized boot-journal errors, and crashes.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

BOOT_WARN_SECONDS="${BOOT_WARN_SECONDS:-60}"
JOURNAL_WARN_DISTINCT_SIGNATURES="${JOURNAL_WARN_DISTINCT_SIGNATURES:-8}"
if ! [[ "$JOURNAL_WARN_DISTINCT_SIGNATURES" =~ ^[0-9]+$ ]]; then
    JOURNAL_WARN_DISTINCT_SIGNATURES=8
fi

# Optional benign-noise filters. Empty values keep the historical behaviour.
IGNORED_BOOT_UNITS="${IGNORED_BOOT_UNITS:-}"
IGNORED_JOURNAL_REGEX="${IGNORED_JOURNAL_REGEX:-}"

# Kernel fault signatures (broad match) and their categories.
KERNEL_FAULT_RE='oom-kill|out of memory|oom_reaper|killed process|segfault|bug:|call trace|hardware error|mce:|machine check|i/o error|ext4-fs error|xfs.*(error|corrupt)|blk_update_request|buffer i/o error|failed to load firmware|acpi.*error|kernel panic|general protection|gpu hang|drm.*error'
KERNEL_MEMORY_RE='oom-kill|out of memory|oom_reaper|killed process'
KERNEL_STORAGE_RE='i/o error|ext4-fs error|xfs.*(error|corrupt)|blk_update_request|buffer i/o error|medium error|nvme.*(error|timeout)|ata[0-9]+.*(error|failed)'
KERNEL_HARDWARE_RE='hardware error|mce:|machine check|acpi.*error|failed to load firmware|thermal.*(critical|throttl)|gpu hang|drm.*error|i915.*(error|failed|timeout)|amdgpu.*(error|failed|timeout)|nvrm.*(error|failed)'

# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------

select_lines() {
    local lines="$1"
    local regex="$2"

    if [[ -z "$lines" ]]; then
        return 0
    fi

    printf '%s\n' "$lines" | grep -iE "$regex" || true
}

count_lines() {
    local lines="$1"

    if [[ -z "$lines" ]]; then
        printf '0'
        return
    fi

    printf '%s\n' "$lines" | wc -l
}

print_samples() {
    local lines="$1"
    local limit="${2:-5}"

    if [[ -z "$lines" ]]; then
        return 0
    fi

    printf '%s\n' "$lines" | head -n "$limit" | sed 's/^/  /' || true
}

# Split a space-, tab- or comma-separated list into one entry per line.
split_list() {
    printf '%s\n' "$1" | tr ', \t' '\n\n\n' | sed '/^$/d'
}

unit_is_ignored() {
    local unit="$1"

    if [[ -z "$IGNORED_BOOT_UNITS" ]]; then
        return 1
    fi

    split_list "$IGNORED_BOOT_UNITS" | grep -qxF -- "$unit"
}

# Strip configured harmless desktop/Bluetooth noise. An empty filter keeps
# every line, so the historical behaviour is unchanged when unset.
strip_ignored_journal_noise() {
    local lines

    if (( $# > 0 )); then
        lines="$1"
    else
        lines=$(cat)
    fi

    if [[ -z "$lines" ]]; then
        return 0
    fi

    if [[ -z "$IGNORED_JOURNAL_REGEX" ]]; then
        printf '%s\n' "$lines"
        return 0
    fi

    printf '%s\n' "$lines" | grep -viE "$IGNORED_JOURNAL_REGEX" || true
}

journal_signatures() {
    local boot_offset="$1"
    local raw

    raw=$(journalctl -b "$boot_offset" -p 3 -q --no-pager -o cat 2>/dev/null |
        grep -v '^-- ' || true)
    raw=$(strip_ignored_journal_noise "$raw")

    if [[ -z "$raw" ]]; then
        return 0
    fi

    # Force a single collation order: comm -12 warns (and misbehaves) when
    # its inputs are not byte-order sorted.
    printf '%s\n' "$raw" | sed -E 's/[0-9]+/N/g' | LC_ALL=C sort -u || true
}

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
            systemd-analyze blame 2>/dev/null | head -n 5 | sed 's/^/  /' || true
            record_finding "NOTICE" "KNOWNSTATE_BOOT_TIME_SLOW" \
                "Total system boot duration (${total_sec}s) exceeded ${BOOT_WARN_SECONDS}s" \
                "$analyze_line" ""
        else
            success "Total boot duration (${total_sec}s) is within ${BOOT_WARN_SECONDS}s threshold."
            record_finding "PASS" "KNOWNSTATE_BOOT_TIME_OK" \
                "System boot duration (${total_sec}s) is within expected threshold" "" ""
        fi
    fi
}

# ------------------------------------------------------------
# Kernel fault, OOM, storage & hardware error categorization
# ------------------------------------------------------------

check_kernel_health() {
    section "Kernel Ring Buffer & Fault Categorization"

    if ! command_exists journalctl; then
        info "journalctl unavailable; skipping kernel log check."
        return
    fi

    local kernel_all
    kernel_all=$(journalctl -k -b --no-pager -q 2>/dev/null |
        grep -iE "$KERNEL_FAULT_RE" || true)

    local mem_lines storage_lines hardware_lines other_lines
    mem_lines=$(select_lines "$kernel_all" "$KERNEL_MEMORY_RE")
    storage_lines=$(select_lines "$kernel_all" "$KERNEL_STORAGE_RE")
    hardware_lines=$(select_lines "$kernel_all" "$KERNEL_HARDWARE_RE")
    other_lines=$(printf '%s\n' "$kernel_all" |
        grep -viE "$KERNEL_MEMORY_RE|$KERNEL_STORAGE_RE|$KERNEL_HARDWARE_RE" || true)

    local category_count=0

    if [[ -n "$mem_lines" ]]; then
        local mem_count
        mem_count=$(count_lines "$mem_lines")
        warning "Kernel memory-pressure / OOM events: ${mem_count}"
        print_samples "$mem_lines"
        record_finding "WARN" "KNOWNSTATE_KERNEL_MEMORY_PRESSURE" \
            "Kernel logged ${mem_count} OOM or memory-pressure line(s) during this boot" \
            "journalctl -k -b matched ${mem_count} memory-pressure line(s)" ""
        ((category_count += 1))
    fi

    if [[ -n "$storage_lines" ]]; then
        local storage_count storage_severity="WARN"
        storage_count=$(count_lines "$storage_lines")
        if printf '%s\n' "$storage_lines" |
            grep -qiE 'ext4-fs error|xfs.*corrupt|filesystem.*corrupt'
        then
            storage_severity="CRITICAL"
        fi
        warning "Kernel storage / filesystem errors: ${storage_count}"
        print_samples "$storage_lines"
        record_finding "$storage_severity" "KNOWNSTATE_KERNEL_STORAGE_ERRORS" \
            "Kernel logged ${storage_count} storage or filesystem error line(s)" \
            "journalctl -k -b matched ${storage_count} storage line(s)" ""
        ((category_count += 1))
    fi

    if [[ -n "$hardware_lines" ]]; then
        local hardware_count
        hardware_count=$(count_lines "$hardware_lines")
        warning "Kernel hardware / firmware / driver errors: ${hardware_count}"
        print_samples "$hardware_lines"
        record_finding "WARN" "KNOWNSTATE_KERNEL_HARDWARE_ERRORS" \
            "Kernel logged ${hardware_count} hardware, firmware, or driver error line(s)" \
            "journalctl -k -b matched ${hardware_count} hardware/driver line(s)" ""
        ((category_count += 1))
    fi

    if [[ -n "$other_lines" ]]; then
        local other_count
        other_count=$(count_lines "$other_lines")
        warning "Other kernel fault signatures (oops/panic/segfault): ${other_count}"
        print_samples "$other_lines"
        record_finding "WARN" "KNOWNSTATE_KERNEL_ERRORS" \
            "Kernel logged ${other_count} uncategorized fault line(s)" \
            "journalctl -k -b matched ${other_count} other fault line(s)" ""
        ((category_count += 1))
    fi

    if (( category_count == 0 )); then
        success "No kernel oops, OOM, storage, or hardware error signatures in current boot."
        record_finding "PASS" "KNOWNSTATE_KERNEL_HEALTH_OK" \
            "No kernel oops, panic, or OOM events detected in current boot" "" ""
    fi
}

# ------------------------------------------------------------
# Categorized boot-journal error analysis
# ------------------------------------------------------------

check_boot_journal() {
    section "Boot Journal Error Categories"

    if ! command_exists journalctl; then
        info "journalctl unavailable; skipping boot journal check."
        return
    fi

    local journal_all nonkernel
    # journalctl emits "-- No entries --" (and similar hints) on empty
    # selections; never count those as errors.
    journal_all=$(journalctl -p 3 -b --no-pager -q 2>/dev/null |
        grep -v '^-- ' || true)

    # Kernel messages are classified by check_kernel_health().
    nonkernel=$(printf '%s\n' "$journal_all" | grep -v ' kernel: ' || true)

    local mount_lines unit_lines generic_lines
    mount_lines=$(select_lines "$nonkernel" \
        'failed to mount|mounting .* failed|dependency failed for .*\.mount|fstab|emergency mode|dracut.*(error|failed)|fsck.*(error|failed)')
    unit_lines=$(printf '%s\n' "$nonkernel" |
        grep -iE 'failed to start|start request repeated too quickly|entered failed state|dependency failed for' |
        grep -viE '\.mount' || true)
    generic_lines=$(printf '%s\n' "$nonkernel" |
        grep -viE 'failed to mount|mounting .* failed|dependency failed for|fstab|emergency mode|dracut.*(error|failed)|fsck.*(error|failed)|failed to start|start request repeated too quickly|entered failed state' || true)
    generic_lines=$(strip_ignored_journal_noise "$generic_lines")

    local category_count=0

    if [[ -n "$mount_lines" ]]; then
        local mount_count
        mount_count=$(count_lines "$mount_lines")
        warning "Boot-time mount / filesystem-check errors: ${mount_count}"
        print_samples "$mount_lines"
        record_finding "WARN" "KNOWNSTATE_BOOT_MOUNT_ERRORS" \
            "Boot journal logged ${mount_count} mount or filesystem-check error line(s)" \
            "journalctl -p 3 -b matched ${mount_count} mount line(s)" ""
        ((category_count += 1))
    fi

    if [[ -n "$unit_lines" ]]; then
        local -a failed_units=()
        local -a mentioned_units=()
        local -a transient_units=()
        local -a ignored_units=()

        mapfile -t failed_units < <(
            systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}'
        )
        mapfile -t mentioned_units < <(
            printf '%s\n' "$unit_lines" |
                grep -oE '[A-Za-z0-9_.@-]+\.(service|socket|timer|target|path|mount)' |
                sort -u || true
        )

        local unit
        for unit in "${mentioned_units[@]}"; do
            if printf '%s\n' "${failed_units[@]}" | grep -qxF "$unit"; then
                continue
            fi

            if unit_is_ignored "$unit"; then
                ignored_units+=("$unit")
            else
                transient_units+=("$unit")
            fi
        done

        if (( ${#ignored_units[@]} > 0 )); then
            info "Ignoring configured transient boot unit(s): ${ignored_units[*]}"
        fi

        if (( ${#transient_units[@]} > 0 )); then
            warning "Boot-time unit start failures not currently failed: ${#transient_units[@]}"
            printf '  %s\n' "${transient_units[@]}"
            record_finding "WARN" "KNOWNSTATE_BOOT_UNIT_FAILURES" \
                "Systemd units failed to start during boot: ${transient_units[*]}" \
                "journalctl -p 3 -b recorded start failures for ${transient_units[*]}" ""
            ((category_count += 1))
        elif (( ${#mentioned_units[@]} > 0 )); then
            info "Boot-time unit failures (${mentioned_units[*]}) are already reported by the failed-unit check or ignored via IGNORED_BOOT_UNITS; not duplicating."
        else
            local unit_count
            unit_count=$(count_lines "$unit_lines")
            warning "Boot journal contains ${unit_count} unit start/dependency failure line(s)."
            print_samples "$unit_lines"
            record_finding "WARN" "KNOWNSTATE_BOOT_UNIT_FAILURES" \
                "Boot journal logged ${unit_count} unit start or dependency failure line(s)" \
                "journalctl -p 3 -b matched ${unit_count} unit-failure line(s)" ""
            ((category_count += 1))
        fi
    fi

    if [[ -n "$generic_lines" ]]; then
        local generic_count generic_distinct generic_severity="NOTICE"
        generic_count=$(count_lines "$generic_lines")
        generic_distinct=$(printf '%s\n' "$generic_lines" |
            sed -E 's/[0-9]+/N/g' | sort -u | wc -l)

        # A few repeated benign messages are informational; WARN is reserved
        # for a broad set of distinct error signatures.
        if (( generic_distinct >= JOURNAL_WARN_DISTINCT_SIGNATURES )); then
            generic_severity="WARN"
        fi

        if [[ "$generic_severity" == "WARN" ]]; then
            warning "Other error-priority journal entries: ${generic_count} line(s), ${generic_distinct} distinct signature(s) (threshold ${JOURNAL_WARN_DISTINCT_SIGNATURES})"
        else
            notice "Other error-priority journal entries: ${generic_count} line(s), ${generic_distinct} distinct signature(s) (below WARN threshold ${JOURNAL_WARN_DISTINCT_SIGNATURES})"
        fi
        printf '%s\n' "$generic_lines" |
            sed -E 's/^[A-Z][a-z]{2} [ 0-9]{2} [0-9:]+ [^ ]+ [^:]*: //' |
            sed -E 's/[0-9]+/N/g' |
            sort | uniq -c | sort -rn | head -n 3 |
            sed 's/^/  /' || true
        record_finding "$generic_severity" "KNOWNSTATE_JOURNAL_ERRORS" \
            "Boot journal has ${generic_count} uncategorized error-priority line(s) across ${generic_distinct} signature(s)" \
            "journalctl -p 3 -b after category filtering" ""
        ((category_count += 1))
    fi

    # Recurrence across boots: normalized messages present in both the
    # current and the previous boot. Informational (NOTICE), not duplicated
    # into the categories above.
    if journalctl -b -1 -q --no-pager -o cat >/dev/null 2>&1; then
        local current_sigs previous_sigs recurring recurring_count
        current_sigs=$(journal_signatures 0)
        previous_sigs=$(journal_signatures -1)

        if [[ -n "$current_sigs" && -n "$previous_sigs" ]]; then
            recurring=$(comm -12 \
                <(printf '%s\n' "$current_sigs") \
                <(printf '%s\n' "$previous_sigs") |
                grep -v '^$' || true)
            recurring_count=$(count_lines "$recurring")

            if (( recurring_count > 0 )); then
                notice "${recurring_count} error signature(s) recurred from the previous boot:"
                printf '%s\n' "$recurring" | head -n 3 | cut -c1-120 | sed 's/^/  /' || true
                record_finding "NOTICE" "KNOWNSTATE_JOURNAL_RECURRING_ERRORS" \
                    "${recurring_count} error signature(s) recurred from the previous boot" \
                    "journalctl -b -1 -p 3 comparison matched ${recurring_count} signature(s)" ""
            fi
        fi
    fi

    if (( category_count == 0 )); then
        success "No categorized error-priority journal entries in current boot."
        record_finding "PASS" "KNOWNSTATE_JOURNAL_ERRORS_NONE" \
            "No categorized error-priority journal entries in current boot" "" ""
    fi
}

# ------------------------------------------------------------
# Crash dump artifacts in /var/crash
# ------------------------------------------------------------

check_crash_dumps() {
    section "System & Application Crash Artifacts (/var/crash)"

    if [[ ! -d /var/crash ]]; then
        success "/var/crash directory does not exist (0 crash reports)."
        record_finding "PASS" "KNOWNSTATE_CRASH_DUMPS_NONE" \
            "No crash reports found in /var/crash" "" ""
        return
    fi

    local -a crashes=()
    mapfile -t crashes < <(find /var/crash -maxdepth 1 -type f 2>/dev/null | sort)

    if (( ${#crashes[@]} == 0 )); then
        success "No crash report files found in /var/crash."
        record_finding "PASS" "KNOWNSTATE_CRASH_DUMPS_NONE" \
            "No crash reports found in /var/crash" "" ""
    else
        notice "Found ${#crashes[@]} crash artifact(s) in /var/crash:"
        local c
        for c in "${crashes[@]}"; do
            printf '  %s\n' "$(basename "$c")"
        done
        record_finding "NOTICE" "KNOWNSTATE_CRASH_DUMPS_FOUND" \
            "Found ${#crashes[@]} crash report file(s) in /var/crash" \
            "Files: $(basename -a "${crashes[@]}" | tr '\n' ' ')" ""
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

# Tests source this module to exercise helpers without a full audit run.
if [[ -n "${KNOWNSTATE_BOOT_AUDIT_NO_AUTORUN:-}" ]]; then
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
            info "Usage: knownstate boot [--full|--quiet] [--notify]"
            exit 0
            ;;
        *)
            error "Unexpected boot arguments: $*"
            info "Usage: knownstate boot [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

# Start findings only after flags validate so invalid usage leaks nothing.
init_findings "boot"

run_boot_audit() {
    banner
    check_boot_timing
    check_kernel_health
    check_boot_journal
    check_crash_dumps
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_boot_audit
    finalize_findings
else
    knownstate_report_module "boot" "KNOWNSTATE BOOT & KERNEL AUDIT" \
        run_boot_audit "knownstate boot --full"
fi
