#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Hardware Health & Thermal Audit Module
# File: modules/hardware/hardware_audit.sh
# Version: 0.7.0
# Read-only thermal, throttling, and drive-health checks
# The only privilege use is a non-interactive `sudo -n` SMART retry,
# which can never prompt for a password.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

TEMP_WARN_C="${TEMP_WARN_C:-80}"
TEMP_CRIT_C="${TEMP_CRIT_C:-95}"

# ------------------------------------------------------------
# Thermal readings (sensors with a sysfs fallback)
# ------------------------------------------------------------

# Take only the value column on each `sensors` line. Dropping the
# parenthesised threshold suffix first keeps an N/A line (spaced or
# not) from being mistaken for a live reading, and the remaining
# match is the only temperature on the line.
thermal_sensor_readings() {
    local sensor_output="$1"

    printf '%s\n' "$sensor_output" | awk '
        {
            # N/A is never a live reading, whatever the threshold suffix.
            if ($0 ~ /[Nn]\/[Aa]/) {
                next
            }

            # Drop a "(high = …, crit = …)" threshold suffix but keep a
            # plain label such as "temp1 (CPU): +63.0°C".
            sub(/\([^)]*=.*/, "")

            if (match($0, /[+-][0-9]+(\.[0-9]+)?°C/)) {
                value = substr($0, RSTART, RLENGTH)
                sub(/°C$/, "", value)
                # Whole degrees keep the integer-threshold comparison exact.
                printf "%d\n", value + 0
            }
        }'
}

# Intel/ACPI thermal zones expose millidegrees Celsius.
thermal_zone_readings() {
    local thermal_root="${1:-/sys/class/thermal}"
    local zone temp_millidegrees

    for zone in "$thermal_root"/thermal_zone*/temp; do
        [[ -r "$zone" ]] || continue
        temp_millidegrees=$(cat "$zone" 2>/dev/null) || continue
        [[ "$temp_millidegrees" =~ ^-?[0-9]+$ ]] || continue
        printf '%s\n' "$(( temp_millidegrees / 1000 ))"
    done
}

# Print live readings from sensors, falling back to the thermal zones.
thermal_readings() {
    local sensor_output=""
    local -a readings=()

    if command_exists sensors; then
        sensor_output=$(sensors 2>/dev/null || true)
    fi

    if [[ -n "$sensor_output" ]]; then
        mapfile -t readings < <(thermal_sensor_readings "$sensor_output")
    fi

    if (( ${#readings[@]} == 0 )); then
        mapfile -t readings < <(thermal_zone_readings)
    fi

    if (( ${#readings[@]} > 0 )); then
        printf '%s\n' "${readings[@]}"
    fi
}

# Print the highest reading from stdin; fail when there is nothing to read.
thermal_peak() {
    local reading peak=""

    while IFS= read -r reading; do
        [[ "$reading" =~ ^-?[0-9]+$ ]] || continue
        if [[ -z "$peak" ]] || (( reading > peak )); then
            peak="$reading"
        fi
    done

    [[ -n "$peak" ]] || return 1
    printf '%s\n' "$peak"
}

# Print severity, finding ID, and report message as tab-separated fields.
thermal_severity() {
    local peak="$1"

    if (( peak >= TEMP_CRIT_C )); then
        printf 'CRITICAL\tKNOWNSTATE_THERMAL_CRITICAL\tPeak temperature is %s°C (critical threshold %s°C)\n' \
            "$peak" "$TEMP_CRIT_C"
    elif (( peak >= TEMP_WARN_C )); then
        printf 'WARN\tKNOWNSTATE_THERMAL_HIGH\tPeak temperature is %s°C (warning threshold %s°C)\n' \
            "$peak" "$TEMP_WARN_C"
    else
        printf 'PASS\tKNOWNSTATE_THERMAL_OK\tPeak temperature %s°C is below %s°C\n' \
            "$peak" "$TEMP_WARN_C"
    fi
}

check_thermal_sensors() {
    section "Thermal Sensors"

    local -a readings=()
    local peak="" severity="" finding_id="" message=""

    mapfile -t readings < <(thermal_readings)

    if (( ${#readings[@]} == 0 )); then
        info "No readable temperature sensors (install lm-sensors for readings)."
        record_finding "INFO" "KNOWNSTATE_THERMAL_UNAVAILABLE" \
            "No readable CPU/package temperature source is available" \
            "Checked sensors output and /sys/class/thermal/thermal_zone*/temp" ""
        return
    fi

    peak=$(printf '%s\n' "${readings[@]}" | thermal_peak) || peak=""

    if [[ -z "$peak" ]]; then
        info "Temperature readings were unparseable."
        record_finding "INFO" "KNOWNSTATE_THERMAL_UNAVAILABLE" \
            "Temperature sensors returned no parseable reading" \
            "Readings: ${readings[*]}" ""
        return
    fi

    info "Peak temperature: ${peak}°C across ${#readings[@]} sensor(s) (warn ${TEMP_WARN_C}°C, crit ${TEMP_CRIT_C}°C)"

    IFS=$'\t' read -r severity finding_id message <<< "$(thermal_severity "$peak")"

    case "$severity" in
        CRITICAL)
            critical "Peak temperature ${peak}°C reaches the ${TEMP_CRIT_C}°C critical threshold."
            ;;
        WARN)
            warning "Peak temperature ${peak}°C reaches the ${TEMP_WARN_C}°C warning threshold."
            ;;
        *)
            success "Peak temperature ${peak}°C is below the ${TEMP_WARN_C}°C warning threshold."
            ;;
    esac

    record_finding "$severity" "$finding_id" "$message" \
        "Readings: ${readings[*]}" ""
}

# ------------------------------------------------------------
# Kernel thermal throttling (current boot)
# ------------------------------------------------------------

thermal_throttle_signatures() {
    grep -Ei 'thermal.*throttl|package temperature above threshold|cpu clock throttled' || true
}

# Ignore an empty log and journalctl's "-- …" hint lines (including
# "-- No entries --"): neither proves the CPU did not throttle.
journal_has_entries() {
    grep -qvE '^(-- |[[:space:]]*$)' <<< "$1"
}

check_thermal_throttling() {
    section "Kernel Thermal Throttling"

    local kernel_log="" journal_status=0
    local -a matches=()

    if command_exists journalctl; then
        kernel_log=$(journalctl -k -b -q --no-pager 2>/dev/null) \
            || journal_status=$?
    else
        journal_status=127
    fi

    if (( journal_status != 0 )) || ! journal_has_entries "$kernel_log"; then
        info "Current-boot kernel log is unavailable; throttling cannot be ruled out."
        record_finding "INFO" "KNOWNSTATE_THERMAL_UNAVAILABLE" \
            "Current-boot kernel log is unavailable for a throttling scan" \
            "journalctl -k -b exit ${journal_status}" ""
        return
    fi

    mapfile -t matches < <(printf '%s\n' "$kernel_log" | thermal_throttle_signatures)

    if (( ${#matches[@]} > 0 )); then
        warning "${#matches[@]} thermal-throttling message(s) in the current boot."
        printf '  %s\n' "${matches[0]}"
        record_finding "WARN" "KNOWNSTATE_THERMAL_THROTTLE" \
            "${#matches[@]} CPU/package thermal-throttling event(s) in the current boot" \
            "${matches[0]}" ""
    else
        success "No CPU/package thermal throttling in the current boot log."
        record_finding "PASS" "KNOWNSTATE_THERMAL_THROTTLE_NONE" \
            "No thermal throttling signatures in the current boot kernel log" "" ""
    fi
}

# ------------------------------------------------------------
# Drive SMART health (non-interactive only)
# ------------------------------------------------------------

# Map `lsblk -dn -o NAME,TYPE` rows to whole physical disks. Pseudo
# disks (zram, nbd, rbd), partitions and the mmcblk boot/RPMB
# partitions are not drives to probe.
disk_device_paths() {
    local name type

    while read -r name type; do
        [[ "$type" == "disk" ]] || continue

        case "$name" in
            sd*|nvme*n*|vd*|hd*|mmcblk[0-9]|mmcblk[0-9][0-9]) ;;
            *) continue ;;
        esac

        printf '/dev/%s\n' "$name"
    done
}

physical_block_devices() {
    local device

    if command_exists lsblk; then
        lsblk -dn -o NAME,TYPE 2>/dev/null | disk_device_paths | sort -u
        return
    fi

    for device in /dev/sd* /dev/nvme*n* /dev/vd* /dev/hd* /dev/mmcblk*; do
        [[ -b "$device" ]] || continue
        # /sys/block only exists for whole disks, never partitions.
        [[ -d "/sys/block/${device##*/}" ]] || continue
        printf '%s\n' "$device"
    done | sort -u
}

# smartctl can exit 0 while printing "Permission denied", so the output is
# authoritative. Only the non-interactive `sudo -n` retry may escalate.
smartctl_health_output() {
    local device="$1"
    local output

    output=$(smartctl -H "$device" 2>&1 || true)

    if [[ "$output" == *"Permission denied"* ]] \
        || [[ "$output" == *"Operation not permitted"* ]]; then
        if command_exists sudo; then
            output=$(sudo -n smartctl -H "$device" 2>&1 || true)
        fi
    fi

    printf '%s\n' "$output"
}

smart_health_state() {
    local output="$1"

    if grep -qiE 'permission denied|operation not permitted|requires root|must be root' \
        <<< "$output"; then
        printf 'unavailable\n'
    elif grep -qiE 'SMART overall-health self-assessment test result: *FAILED|SMART Health Status: *FAIL' \
        <<< "$output"; then
        printf 'fail\n'
    elif grep -qiE 'SMART overall-health self-assessment test result: *PASSED|SMART Health Status: *(OK|GOOD)' \
        <<< "$output"; then
        printf 'ok\n'
    else
        printf 'unavailable\n'
    fi
}

check_drive_smart() {
    section "Drive SMART Health"

    local -a devices=()
    mapfile -t devices < <(physical_block_devices)

    if (( ${#devices[@]} == 0 )); then
        info "No physical block devices detected."
        record_finding "INFO" "KNOWNSTATE_SMART_UNAVAILABLE" \
            "No physical block device is available for a SMART health check" "" ""
        return
    fi

    if ! command_exists smartctl; then
        info "smartmontools is not installed; drive health cannot be checked."
        record_finding "INFO" "KNOWNSTATE_SMART_UNAVAILABLE" \
            "smartmontools is not installed for ${#devices[@]} device(s)" \
            "Devices: ${devices[*]}" ""
        return
    fi

    local device output state

    # One finding per device so an unreadable drive is never hidden
    # behind a passing or failing one.
    for device in "${devices[@]}"; do
        output=$(smartctl_health_output "$device")
        state=$(smart_health_state "$output")

        case "$state" in
            ok)
                info "$device: SMART health PASSED."
                record_finding "PASS" "KNOWNSTATE_SMART_HEALTH_OK" \
                    "$device reports passing SMART health" "" ""
                ;;
            fail)
                critical "$device: SMART health FAILED."
                record_finding "CRITICAL" "KNOWNSTATE_SMART_HEALTH_FAIL" \
                    "$device reports failing SMART health" \
                    "smartctl -H $device" ""
                ;;
            *)
                info "$device: SMART health unavailable without root privileges."
                record_finding "INFO" "KNOWNSTATE_SMART_UNAVAILABLE" \
                    "$device SMART health is unreadable without root or support" "" ""
                ;;
        esac
    done
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

# Tests source this module to exercise helpers without a full audit run.
if [[ -n "${KNOWNSTATE_HARDWARE_NO_AUTORUN:-}" ]]; then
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
            info "Usage: knownstate hardware [--full|--quiet] [--notify]"
            exit 0
            ;;
        *)
            error "Unexpected hardware arguments: $*"
            info "Usage: knownstate hardware [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

# Start findings only after flags validate so invalid usage leaks nothing.
init_findings "hardware"

run_hardware_audit() {
    banner
    check_thermal_sensors
    check_thermal_throttling
    check_drive_smart
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_hardware_audit
    finalize_findings
else
    knownstate_report_module "hardware" "KNOWNSTATE HARDWARE & THERMAL AUDIT" \
        run_hardware_audit "knownstate hardware --full"
fi
