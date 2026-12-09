#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Scheduled Report Timers
# File: modules/timers/report_timers.sh
# Version: 0.8.0
# Manage unprivileged systemd user timers that run audit
# commands with --quiet, so scheduled reports are saved under
# reports/ in the same format as manual runs.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="${KNOWNSTATE_SETTINGS_FILE:-$KNOWNSTATE_ROOT/config/settings.conf}"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

TIMER_ENGINE="$KNOWNSTATE_ROOT/lib/timer_engine.py"
TIMER_UNIT_DIR="${KNOWNSTATE_TIMER_UNIT_DIR:-$HOME/.config/systemd/user}"
TIMER_REPORTS=(
    overview health boot network storage security
    packages maintenance hardware duplicates
)

# ------------------------------------------------------------
# Help
# ------------------------------------------------------------

show_help() {
    cat <<'HELP'
KNOWNSTATE SCHEDULED REPORT TIMERS

Usage:
    knownstate timer status
    knownstate timer enable <report>
    knownstate timer disable <report>
    knownstate timer interval <report> <interval|default>
    knownstate timer reset <report>
    knownstate timer notify <on|off|status>
    knownstate timer help

Reports:
    overview health boot network storage security
    packages maintenance hardware duplicates

Timers are unprivileged systemd user units in
~/.config/systemd/user/knownstate-report-<report>.{service,timer}.
Scheduled runs execute with --quiet and save their full report
    under reports/ exactly like a manual run.

Notifications:
    `timer notify on|off` saves TIMER_NOTIFY_ENABLED in the
    gitignored config/local.conf (the tracked settings.conf keeps
    its portable default) and writes or removes a systemd drop-in
    for existing timer services, so notifications can be toggled
    without regenerating units.
    Scheduled runs notify only while enabled; a manual run can
    request one notification with --notify.

Intervals:
    hourly, daily, weekly, monthly, or a systemd OnCalendar
    expression (for example "Mon..Fri *-*-* 07:00:00").
    Defaults come from TIMER_INTERVAL_* in config/settings.conf;
    `default` re-renders a timer with its configured default.

Notes:
    Run this as your desktop user, never through sudo/root.
    A user timer runs while your systemd user manager is active.
    `loginctl enable-linger` can keep schedules running while
    logged out (manual step; Knownstate never asks for root).
    Persistent timers may run a catch-up report on first enable.
HELP
}

# ------------------------------------------------------------
# Validation & unit rendering
# ------------------------------------------------------------

usage_error() {
    error "$1"
    info "Usage: knownstate timer (status|enable|disable|interval|reset|notify|help) [report]"
    exit 2
}

# Unit/drop-in writes require a reachable systemd user manager. The probe
# runs before mutation so a broken D-Bus session cannot leave partial units.
require_user_manager() {
    [[ "${KNOWNSTATE_TIMER_DRY_RUN:-0}" == "1" ]] && return 0

    if ! command_exists systemctl; then
        error "systemctl is unavailable; scheduled report timers cannot be managed."
        info "Install systemd, or use KNOWNSTATE_TIMER_DRY_RUN=1 only for sandboxed tests."
        return 1
    fi

    if ! systemctl --user show-environment >/dev/null 2>&1; then
        error "The systemd user manager is unreachable in this session."
        info "Run 'knownstate timer' from a graphical login with a working user D-Bus session."
        info "For headless systems, enable linger after logging in normally."
        return 1
    fi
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
    printf '%s/knownstate-report-%s.service\n' "$TIMER_UNIT_DIR" "$1"
}

timer_unit_path() {
    printf '%s/knownstate-report-%s.timer\n' "$TIMER_UNIT_DIR" "$1"
}

notify_dropin_dir() {
    printf '%s.d\n' "$(service_unit_path "$1")"
}

notify_dropin_path() {
    printf '%s/notify.conf\n' "$(notify_dropin_dir "$1")"
}

write_notify_dropin() {
    local report="$1" directory

    directory=$(notify_dropin_dir "$report")
    mkdir -p "$directory" || {
        error "Unable to create notification drop-in directory: $directory"
        return 1
    }

    if ! printf '[Service]\nEnvironment=KNOWNSTATE_TIMER_NOTIFY=1\n' \
        > "$directory/notify.conf"; then
        error "Unable to write notification drop-in: $directory/notify.conf"
        return 1
    fi
}

remove_notify_dropin() {
    local report="$1" directory

    directory=$(notify_dropin_dir "$report")
    rm -f -- "$directory/notify.conf"
    rmdir -- "$directory" 2>/dev/null || true
}

notify_dropin_count() {
    local service report count=0

    for service in "$TIMER_UNIT_DIR"/knownstate-report-*.service; do
        [[ -e "$service" ]] || continue
        report=$(basename "$service" .service)
        report=${report#knownstate-report-}
        if [[ -f "$(notify_dropin_path "$report")" ]]; then
            ((count += 1))
        fi
    done

    printf '%s\n' "$count"
}

reconcile_notify_dropins() {
    local enabled="$1" service report changed=0

    for service in "$TIMER_UNIT_DIR"/knownstate-report-*.service; do
        [[ -e "$service" ]] || continue
        report=$(basename "$service" .service)
        report=${report#knownstate-report-}

        if [[ "$enabled" == "true" ]]; then
            write_notify_dropin "$report" || return 1
        else
            remove_notify_dropin "$report"
        fi
        changed=1
    done

    if (( changed == 1 )); then
        run_systemctl daemon-reload
    fi

    return 0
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
    if [[ "${KNOWNSTATE_TIMER_DRY_RUN:-0}" == "1" ]]; then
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
    printf '%s/.knownstate-report-%s.enabled\n' "$TIMER_UNIT_DIR" "$1"
}

# Sandboxed tests track the enabled state explicitly so disable/enable
# sequences behave like the live user manager without touching it.
mark_timer_enabled() {
    [[ "${KNOWNSTATE_TIMER_DRY_RUN:-0}" == "1" ]] || return 0
    mkdir -p "$TIMER_UNIT_DIR" 2>/dev/null || true
    : > "$(timer_state_path "$1")"
}

mark_timer_disabled() {
    [[ "${KNOWNSTATE_TIMER_DRY_RUN:-0}" == "1" ]] || return 0
    rm -f -- "$(timer_state_path "$1")"
}

timer_is_enabled() {
    local report="$1"

    if [[ ! -f "$(timer_unit_path "$report")" ]]; then
        return 1
    fi

    # Sandboxed tests never consult the live user manager.
    if [[ "${KNOWNSTATE_TIMER_DRY_RUN:-0}" == "1" ]]; then
        [[ -f "$(timer_state_path "$report")" ]]
        return
    fi

    systemctl --user is-enabled "knownstate-report-${report}.timer" >/dev/null 2>&1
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

    if ! python3 "$TIMER_ENGINE" render-service "$report" "$KNOWNSTATE_ROOT" "$HOME" > "$target"; then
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

    require_user_manager || exit 1

    if timer_is_enabled "$report"; then
        # Keep an already-enabled timer in sync with the current preference.
        if [[ "${TIMER_NOTIFY_ENABLED:-false}" == "true" ]]; then
            if [[ ! -f "$(notify_dropin_path "$report")" ]]; then
                write_notify_dropin "$report" || exit 1
                run_systemctl daemon-reload
            fi
        elif [[ -f "$(notify_dropin_path "$report")" ]]; then
            remove_notify_dropin "$report"
            run_systemctl daemon-reload
        fi
        notice "Timer already enabled: knownstate-report-${report}.timer"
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

    if [[ "${TIMER_NOTIFY_ENABLED:-false}" == "true" ]]; then
        write_notify_dropin "$report" || exit 1
    else
        remove_notify_dropin "$report"
    fi

    run_systemctl daemon-reload
    run_systemctl enable --now "knownstate-report-${report}.timer"
    mark_timer_enabled "$report"

    success "Enabled scheduled ${report} report (OnCalendar: $calendar)"
}

disable_report_timer() {
    local report="$1"

    if ! timer_is_enabled "$report"; then
        notice "Timer already disabled: knownstate-report-${report}.timer"
        return 0
    fi

    run_systemctl disable --now "knownstate-report-${report}.timer"
    mark_timer_disabled "$report"
    success "Disabled scheduled ${report} report timer"
}

set_report_interval() {
    local report="$1" value="$2" interval calendar

    require_user_manager || exit 1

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
        run_systemctl restart "knownstate-report-${report}.timer"
    fi

    success "Updated ${report} timer (OnCalendar: $calendar)"
}

reset_report_timer() {
    local report="$1" target removed=0

    if timer_is_enabled "$report"; then
        run_systemctl disable --now "knownstate-report-${report}.timer"
    fi
    mark_timer_disabled "$report"

    for target in "$(service_unit_path "$report")" "$(timer_unit_path "$report")"; do
        if [[ -f "$target" ]]; then
            rm -f -- "$target"
            removed=1
        fi
    done

    if [[ -f "$(notify_dropin_path "$report")" ]]; then
        remove_notify_dropin "$report"
        removed=1
    else
        remove_notify_dropin "$report"
    fi

    if (( removed == 1 )); then
        run_systemctl daemon-reload
        success "Removed timer units for ${report} reports"
    else
        notice "No timer units to reset for ${report} reports"
    fi
}

notify_status() {
    local enabled="${TIMER_NOTIFY_ENABLED:-false}"
    local count local_config

    count=$(notify_dropin_count)
    local_config="$(dirname -- "$KNOWNSTATE_CONFIG")/local.conf"

    section "KNOWNSTATE SCHEDULED REPORT NOTIFICATIONS"
    info "Setting      : $enabled"
    info "Persisted in : $local_config"
    if command_exists notify-send; then
        info "notify-send  : $(command -v notify-send)"
    else
        info "notify-send  : unavailable"
    fi
    if [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" || -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]]; then
        info "Session      : available"
    else
        info "Session      : unavailable (headless/SSH; notifications are skipped)"
    fi
    info "Timer drop-ins: $count"

    if [[ "$enabled" != "true" ]] && (( count > 0 )); then
        warning "Notification drop-ins remain while the setting is off; run 'knownstate timer notify off'."
    fi
}

notify_timer_toggle() {
    local value="$1" enabled

    case "$value" in
        on)
            enabled="true"
            ;;
        off)
            enabled="false"
            ;;
        status)
            notify_status
            return 0
            ;;
        *)
            usage_error "Usage: knownstate timer notify <on|off|status>"
            ;;
    esac

    require_user_manager || exit 1

    if ! python3 "$TIMER_ENGINE" set-notify \
        --settings "$KNOWNSTATE_CONFIG" "$value" >/dev/null; then
        error "Unable to save TIMER_NOTIFY_ENABLED beside $KNOWNSTATE_CONFIG"
        exit 1
    fi
    TIMER_NOTIFY_ENABLED="$enabled"

    reconcile_notify_dropins "$enabled" || exit 1

    success "Desktop notifications for scheduled reports: $enabled"
}

report_status() {
    local timers="" report state calendar next unit_path

    if command_exists systemctl; then
        timers=$(systemctl --user list-timers --all --no-legend --no-pager 2>/dev/null || true)
    fi

    section "KNOWNSTATE SCHEDULED REPORT TIMERS"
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
            awk -v unit="knownstate-report-${report}.timer" \
                'index($0, unit) {print substr($0, 1, 23); exit}')
        next=$(printf '%s' "$next" | sed 's/[[:space:]]*$//')

        printf '  %-12s %-9s %-26s %s\n' \
            "$report" "$state" "$calendar" "${next:--}"
    done

    info "Unit directory: $TIMER_UNIT_DIR"
    info "Use 'knownstate timer enable <report>' to schedule a report."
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

if [[ "$action" != "help" && "$action" != "-h" && "$action" != "--help" ]]; then
    if (( EUID == 0 )); then
        error "KNOWNSTATE report timers are unprivileged systemd user units."
        info "Do not run 'knownstate timer' with sudo/root; run it as your desktop user."
        exit 2
    fi
fi

case "$action" in
    status)
        if (( $# > 0 )); then
            usage_error "Unexpected timer status arguments: $*"
        fi
        report_status
        ;;
    enable)
        (( $# == 1 )) || usage_error "Usage: knownstate timer enable <report>"
        require_report "$1"
        enable_report_timer "$1"
        ;;
    disable)
        (( $# == 1 )) || usage_error "Usage: knownstate timer disable <report>"
        require_report "$1"
        disable_report_timer "$1"
        ;;
    interval)
        (( $# == 2 )) || usage_error "Usage: knownstate timer interval <report> <interval|default>"
        require_report "$1"
        set_report_interval "$1" "$2"
        ;;
    reset)
        (( $# == 1 )) || usage_error "Usage: knownstate timer reset <report>"
        require_report "$1"
        reset_report_timer "$1"
        ;;
    notify)
        (( $# == 1 )) || usage_error "Usage: knownstate timer notify <on|off|status>"
        notify_timer_toggle "$1"
        ;;
    help|-h|--help)
        show_help
        ;;
    *)
        usage_error "Unknown timer action: $action"
        ;;
esac
