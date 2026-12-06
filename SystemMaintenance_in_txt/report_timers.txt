#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Scheduled Report Timers
# File: modules/timers/report_timers.sh
# Version: 0.7.0
# Manage unprivileged systemd user timers that run audit
# commands with --quiet, so scheduled reports are saved under
# reports/ in the same format as manual runs.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SYSMAINT_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$SYSMAINT_ROOT/lib/common.sh"

SYSMAINT_CONFIG="$SYSMAINT_ROOT/config/settings.conf"
if [[ -f "$SYSMAINT_CONFIG" ]]; then
    source "$SYSMAINT_CONFIG"
fi

TIMER_ENGINE="$SYSMAINT_ROOT/lib/timer_engine.py"
TIMER_UNIT_DIR="${SYSMAINT_TIMER_UNIT_DIR:-$HOME/.config/systemd/user}"
TIMER_REPORTS=(
    overview health boot network storage security
    packages maintenance hardware duplicates
)

# ------------------------------------------------------------
# Help
# ------------------------------------------------------------

show_help() {
    cat <<'HELP'
SYSMAINT SCHEDULED REPORT TIMERS

Usage:
    sysmaint timer status
    sysmaint timer enable <report>
    sysmaint timer disable <report>
    sysmaint timer interval <report> <interval|default>
    sysmaint timer reset <report>
    sysmaint timer help

Reports:
    overview health boot network storage security
    packages maintenance hardware duplicates

Timers are unprivileged systemd user units in
~/.config/systemd/user/sysmaint-report-<report>.{service,timer}.
Scheduled runs execute with --quiet and save their full report
under reports/ exactly like a manual run.

Intervals:
    hourly, daily, weekly, monthly, or a systemd OnCalendar
    expression (for example "Mon..Fri *-*-* 07:00:00").
    Defaults come from TIMER_INTERVAL_* in config/settings.conf;
    `default` re-renders a timer with its configured default.

Notes:
    A user timer runs while your systemd user manager is active.
    `loginctl enable-linger` can keep schedules running while
    logged out (manual step; Sysmaint never asks for root).
    Persistent timers may run a catch-up report on first enable.
HELP
}

# ------------------------------------------------------------
# Validation & unit rendering
# ------------------------------------------------------------

usage_error() {
    error "$1"
    info "Usage: sysmaint timer (status|enable|disable|interval|reset|help) [report]"
    exit 2
}

report_is_valid() {
    local report="$1" known

    for known in "${TIMER_REPORTS[@]}"; do
        [[ "$report" == "$known" ]] && return 0
    done

    return 1
}

require_report() {
    local report="$1"

    if ! report_is_valid "$report"; then
        error "Unknown report type: $report"
        info "Valid reports: ${TIMER_REPORTS[*]}"
        exit 2
    fi
}

service_unit_path() {
    printf '%s/sysmaint-report-%s.service\n' "$TIMER_UNIT_DIR" "$1"
}

timer_unit_path() {
    printf '%s/sysmaint-report-%s.timer\n' "$TIMER_UNIT_DIR" "$1"
}

configured_interval() {
    local report="$1"
    local key="TIMER_INTERVAL_${report^^}"
    local value=""

    if [[ -v "$key" ]]; then
        value="${!key}"
    fi

    if [[ -z "$value" ]]; then
        if ! value=$(python3 "$TIMER_ENGINE" default-interval "$report"); then
            return 1
        fi
    fi

    printf '%s\n' "$value"
}

oncalendar_value() {
    local value="$1" calendar

    if ! calendar=$(python3 "$TIMER_ENGINE" to-oncalendar "$value" 2>/dev/null); then
        error "Invalid report interval: $value"
        info "Use hourly, daily, weekly, monthly, or a systemd OnCalendar expression."
        return 2
    fi

    printf '%s\n' "$calendar"
}

run_systemctl() {
    if [[ "${SYSMAINT_TIMER_DRY_RUN:-0}" == "1" ]]; then
        printf 'systemctl --user %s\n' "$*"
        return 0
    fi

    if ! command_exists systemctl; then
        error "systemctl is unavailable; scheduled report timers cannot be managed."
        exit 1
    fi

    if ! systemctl --user "$@"; then
        error "systemctl --user $* failed."
        exit 1
    fi
}

timer_state_path() {
    printf '%s/.sysmaint-report-%s.enabled\n' "$TIMER_UNIT_DIR" "$1"
}

# Sandboxed tests track the enabled state explicitly so disable/enable
# sequences behave like the live user manager without touching it.
mark_timer_enabled() {
    [[ "${SYSMAINT_TIMER_DRY_RUN:-0}" == "1" ]] || return 0
    mkdir -p "$TIMER_UNIT_DIR" 2>/dev/null || true
    : > "$(timer_state_path "$1")"
}

mark_timer_disabled() {
    [[ "${SYSMAINT_TIMER_DRY_RUN:-0}" == "1" ]] || return 0
    rm -f -- "$(timer_state_path "$1")"
}

timer_is_enabled() {
    local report="$1"

    if [[ ! -f "$(timer_unit_path "$report")" ]]; then
        return 1
    fi

    # Sandboxed tests never consult the live user manager.
    if [[ "${SYSMAINT_TIMER_DRY_RUN:-0}" == "1" ]]; then
        [[ -f "$(timer_state_path "$report")" ]]
        return
    fi

    systemctl --user is-enabled "sysmaint-report-${report}.timer" >/dev/null 2>&1
}

# Print the timer unit's existing calendar, when it defines one.
existing_oncalendar() {
    local report="$1" target calendar=""

    target=$(timer_unit_path "$report")
    [[ -f "$target" ]] || return 1

    calendar=$(grep -m 1 '^OnCalendar=' "$target" 2>/dev/null | cut -d= -f2-)
    [[ -n "$calendar" ]] || return 1

    printf '%s\n' "$calendar"
}

write_service_unit() {
    local report="$1" target

    target=$(service_unit_path "$report")
    mkdir -p "$TIMER_UNIT_DIR" || {
        error "Unable to create timer unit directory: $TIMER_UNIT_DIR"
        exit 1
    }

    if ! python3 "$TIMER_ENGINE" render-service "$report" "$SYSMAINT_ROOT" "$HOME" > "$target"; then
        error "Unable to render $target"
        exit 1
    fi
}

write_timer_unit() {
    local report="$1" interval="$2" calendar target

    if ! calendar=$(oncalendar_value "$interval"); then
        exit 2
    fi

    target=$(timer_unit_path "$report")
    mkdir -p "$TIMER_UNIT_DIR" || {
        error "Unable to create timer unit directory: $TIMER_UNIT_DIR"
        exit 1
    }

    if ! python3 "$TIMER_ENGINE" render-timer "$report" "$calendar" > "$target"; then
        error "Unable to render $target"
        exit 1
    fi
}

# ------------------------------------------------------------
# Actions
# ------------------------------------------------------------

enable_report_timer() {
    local report="$1" interval calendar

    if timer_is_enabled "$report"; then
        notice "Timer already enabled: sysmaint-report-${report}.timer"
        return 0
    fi

    # Preserve an OnCalendar= already written by `timer interval`; only a
    # new timer unit falls back to the configured settings default.
    if ! calendar=$(existing_oncalendar "$report"); then
        if ! interval=$(configured_interval "$report"); then
            error "Unable to resolve the configured interval for $report"
            exit 1
        fi
        if ! calendar=$(oncalendar_value "$interval"); then
            exit 2
        fi
    fi

    write_service_unit "$report"
    write_timer_unit "$report" "$calendar"

    run_systemctl daemon-reload
    run_systemctl enable --now "sysmaint-report-${report}.timer"
    mark_timer_enabled "$report"

    success "Enabled scheduled ${report} report (OnCalendar: $calendar)"
}

disable_report_timer() {
    local report="$1"

    if ! timer_is_enabled "$report"; then
        notice "Timer already disabled: sysmaint-report-${report}.timer"
        return 0
    fi

    run_systemctl disable --now "sysmaint-report-${report}.timer"
    mark_timer_disabled "$report"
    success "Disabled scheduled ${report} report timer"
}

set_report_interval() {
    local report="$1" value="$2" interval calendar

    if [[ "$value" == "default" ]]; then
        if ! interval=$(configured_interval "$report"); then
            error "Unable to resolve the default interval for $report"
            exit 1
        fi
    else
        interval="$value"
    fi

    if ! calendar=$(oncalendar_value "$interval"); then
        exit 2
    fi

    write_service_unit "$report"
    write_timer_unit "$report" "$calendar"
    run_systemctl daemon-reload

    if timer_is_enabled "$report"; then
        run_systemctl restart "sysmaint-report-${report}.timer"
    fi

    success "Updated ${report} timer (OnCalendar: $calendar)"
}

reset_report_timer() {
    local report="$1" target removed=0

    if timer_is_enabled "$report"; then
        run_systemctl disable --now "sysmaint-report-${report}.timer"
    fi
    mark_timer_disabled "$report"

    for target in "$(service_unit_path "$report")" "$(timer_unit_path "$report")"; do
        if [[ -f "$target" ]]; then
            rm -f -- "$target"
            removed=1
        fi
    done

    if (( removed == 1 )); then
        run_systemctl daemon-reload
        success "Removed timer units for ${report} reports"
    else
        notice "No timer units to reset for ${report} reports"
    fi
}

report_status() {
    local timers="" report state calendar next unit_path

    if command_exists systemctl; then
        timers=$(systemctl --user list-timers --all --no-legend --no-pager 2>/dev/null || true)
    fi

    section "SYSMAINT SCHEDULED REPORT TIMERS"
    printf '  %-12s %-9s %-26s %s\n' "Report" "State" "OnCalendar" "Next run"

    for report in "${TIMER_REPORTS[@]}"; do
        unit_path=$(timer_unit_path "$report")

        state="disabled"
        if timer_is_enabled "$report"; then
            state="enabled"
        fi

        calendar=""
        if [[ -f "$unit_path" ]]; then
            calendar=$(grep -m 1 '^OnCalendar=' "$unit_path" 2>/dev/null | cut -d= -f2-)
        fi

        if [[ -z "$calendar" ]]; then
            if ! calendar=$(configured_interval "$report"); then
                error "Unable to resolve the configured interval for $report"
                exit 1
            fi
            if ! calendar=$(oncalendar_value "$calendar"); then
                exit 2
            fi
        fi

        next=$(printf '%s\n' "$timers" |
            awk -v unit="sysmaint-report-${report}.timer" \
                'index($0, unit) {print substr($0, 1, 23); exit}')
        next=$(printf '%s' "$next" | sed 's/[[:space:]]*$//')

        printf '  %-12s %-9s %-26s %s\n' \
            "$report" "$state" "$calendar" "${next:--}"
    done

    info "Unit directory: $TIMER_UNIT_DIR"
    info "Use 'sysmaint timer enable <report>' to schedule a report."
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

if (( $# == 0 )); then
    show_help
    exit 0
fi

action="$1"
shift

case "$action" in
    status)
        if (( $# > 0 )); then
            usage_error "Unexpected timer status arguments: $*"
        fi
        report_status
        ;;
    enable)
        (( $# == 1 )) || usage_error "Usage: sysmaint timer enable <report>"
        require_report "$1"
        enable_report_timer "$1"
        ;;
    disable)
        (( $# == 1 )) || usage_error "Usage: sysmaint timer disable <report>"
        require_report "$1"
        disable_report_timer "$1"
        ;;
    interval)
        (( $# == 2 )) || usage_error "Usage: sysmaint timer interval <report> <interval|default>"
        require_report "$1"
        set_report_interval "$1" "$2"
        ;;
    reset)
        (( $# == 1 )) || usage_error "Usage: sysmaint timer reset <report>"
        require_report "$1"
        reset_report_timer "$1"
        ;;
    help|-h|--help)
        show_help
        ;;
    *)
        usage_error "Unknown timer action: $action"
        ;;
esac
