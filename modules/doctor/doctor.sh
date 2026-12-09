#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Doctor (Environment & Readiness Check)
# File: modules/doctor/doctor.sh
# Version: 0.7.0
# Read-only readiness check for a new or troubleshooting setup.
# Never changes system state, never prompts for sudo, and never
# writes a report; it inspects the host and prints fix hints.
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="${KNOWNSTATE_SETTINGS_FILE:-$KNOWNSTATE_ROOT/config/settings.conf}"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

# Sandbox hook: validate a different catalog file without touching the tree.
DOCTOR_CATALOG="${KNOWNSTATE_DOCTOR_CATALOG:-$KNOWNSTATE_CATALOG_FILE}"

DOCTOR_READY=0
DOCTOR_OPTIONAL=0
DOCTOR_ACTION=0
DOCTOR_CORE_FAIL=0

runtime_reports="${KNOWNSTATE_REPORTS_DIR:-$KNOWNSTATE_ROOT/reports}"
runtime_snapshots="${KNOWNSTATE_SNAPSHOT_DIR:-$KNOWNSTATE_ROOT/snapshots}"
runtime_logs="${KNOWNSTATE_LOG_DIR:-$KNOWNSTATE_ROOT/logs}"
runtime_backups="${KNOWNSTATE_BACKUP_DIR:-$KNOWNSTATE_ROOT/backups}"

# ------------------------------------------------------------
# Help & counters
# ------------------------------------------------------------

show_help() {
    cat <<'HELP'
KNOWNSTATE DOCTOR

Usage:
    knownstate doctor
    knownstate doctor help

Read-only readiness check for a new or troubleshooting setup.
It verifies the Bash and Python runtime, the resolved checkout,
runtime-directory write access, PATH and completion install, the
configuration layer and diagnostic catalog, the systemd user
manager and notifications, and the core and optional system
utilities (with the audit module that uses each optional tool).

Exit codes:
    0  Core runtime requirements pass
    1  Python 3, catalog validation, or a runtime directory failed
    2  Invalid usage

No check modifies system state or prompts for sudo.
HELP
}

doctor_ready() {
    success "$1"
    DOCTOR_READY=$((DOCTOR_READY + 1))
}

doctor_optional() {
    notice "$1"
    DOCTOR_OPTIONAL=$((DOCTOR_OPTIONAL + 1))
}

doctor_action() {
    warning "$1"
    DOCTOR_ACTION=$((DOCTOR_ACTION + 1))
}

doctor_core_action() {
    warning "$1"
    DOCTOR_ACTION=$((DOCTOR_ACTION + 1))
    DOCTOR_CORE_FAIL=$((DOCTOR_CORE_FAIL + 1))
}

# True when MAJOR.MINOR.PATCH is at least WANT_MAJOR.WANT_MINOR.
version_at_least() {
    local version="$1" want_major="$2" want_minor="$3"
    local major minor

    if [[ ! "$version" =~ ^([0-9]+)\.([0-9]+) ]]; then
        return 1
    fi

    major="${BASH_REMATCH[1]}"
    minor="${BASH_REMATCH[2]}"

    (( major > want_major || (major == want_major && minor >= want_minor) ))
}

# ------------------------------------------------------------
# 1. Runtime & checkout
# ------------------------------------------------------------

check_runtime_dirs() {
    local -a labels=(reports snapshots logs backups)
    local -a dirs=("$runtime_reports" "$runtime_snapshots" "$runtime_logs" "$runtime_backups")
    local index label dir

    for index in "${!labels[@]}"; do
        label="${labels[$index]}"
        dir="${dirs[$index]}"

        if [[ -d "$dir" ]]; then
            if [[ -w "$dir" ]]; then
                doctor_ready "Runtime directory writable: $label ($dir)"
            else
                doctor_core_action "Runtime directory not writable: $label ($dir)"
            fi
        elif [[ -w "$KNOWNSTATE_ROOT" ]]; then
            doctor_ready "Runtime directory will be created on first run: $label ($dir)"
        else
            doctor_core_action "Runtime directory cannot be created: $label ($dir)"
        fi
    done
}

check_runtime() {
    local bash_version="${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}.${BASH_VERSINFO[2]}"
    local python_path="" python_version=""

    section "RUNTIME & CHECKOUT"

    if version_at_least "$bash_version" 4 0; then
        doctor_ready "Bash $bash_version (>= 4.0)"
    else
        doctor_action "Bash $bash_version is older than 4.0"
    fi

    if command_exists python3; then
        python_path="$(command -v python3)"
        python_version="$(python3 -c \
            'import sys; print("%d.%d.%d" % sys.version_info[:3])' 2>/dev/null || true)"
    fi

    if [[ -z "$python_version" ]]; then
        doctor_core_action "Python 3 is not installed (the findings and report engines need it)"
    elif version_at_least "$python_version" 3 8; then
        doctor_ready "Python $python_version at $python_path (>= 3.8)"
    else
        doctor_core_action "Python $python_version is older than 3.8"
    fi

    if [[ -f "$KNOWNSTATE_ROOT/knownstate" ]]; then
        doctor_ready "Checkout resolved to $KNOWNSTATE_ROOT"
    else
        doctor_core_action "Checkout entrypoint missing: $KNOWNSTATE_ROOT/knownstate"
    fi

    check_runtime_dirs
}

# ------------------------------------------------------------
# 2. CLI & shell integration
# ------------------------------------------------------------

check_integration() {
    local knownstate_path="" completion_user completion_system
    local path_hint='export PATH="$HOME/.local/bin:$PATH"'

    section "CLI & SHELL INTEGRATION"

    knownstate_path="$(command -v knownstate 2>/dev/null || true)"
    if [[ -n "$knownstate_path" ]]; then
        doctor_ready "knownstate is on PATH ($knownstate_path)"
    else
        doctor_action "knownstate is not on PATH"
        info "Fix: run ./scripts/install.sh, or add: $path_hint"
    fi

    completion_user="${XDG_DATA_HOME:-${HOME:-}/.local/share}/bash-completion/completions/knownstate"
    completion_system="/usr/share/bash-completion/completions/knownstate"
    if [[ -e "$completion_user" ]]; then
        doctor_ready "Bash completion installed ($completion_user)"
    elif [[ -e "$completion_system" ]]; then
        doctor_ready "Bash completion installed ($completion_system)"
    else
        doctor_action "Bash completion is not installed"
        info "Fix: run ./scripts/install.sh (it links completion for knownstate and sysmaint)"
    fi
}

# ------------------------------------------------------------
# 3. Configuration layer
# ------------------------------------------------------------

check_configuration() {
    local local_config="" catalog_output="" catalog_status=0 line

    section "CONFIGURATION LAYER"

    if [[ -r "$KNOWNSTATE_CONFIG" ]]; then
        doctor_ready "Settings readable: $KNOWNSTATE_CONFIG"
    else
        doctor_action "Settings file missing or unreadable: $KNOWNSTATE_CONFIG"
    fi

    local_config="$(dirname -- "$KNOWNSTATE_CONFIG")/local.conf"
    if [[ -f "$local_config" ]]; then
        info "Host overrides : active ($local_config)"
    else
        info "Host overrides : none (tracked defaults only; config/local.conf is optional)"
    fi

    if [[ ! -f "$DOCTOR_CATALOG" ]]; then
        doctor_core_action "Diagnostic catalog not found: $DOCTOR_CATALOG"
        return
    fi

    catalog_output="$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" \
        validate-catalog "$DOCTOR_CATALOG" 2>&1)" || catalog_status=$?

    if (( catalog_status == 0 )); then
        info "Catalog        : ${catalog_output:-valid}"
        doctor_ready "Diagnostic catalog validated"
    else
        doctor_core_action "Diagnostic catalog validation failed: $DOCTOR_CATALOG"
        while IFS= read -r line; do
            [[ -n "$line" ]] && info "  $line"
        done <<< "$catalog_output"
    fi
}

# ------------------------------------------------------------
# 4. systemd user manager & timers
# ------------------------------------------------------------

check_notifications() {
    if ! command_exists notify-send; then
        doctor_optional "Optional utility missing: notify-send (timer and --notify desktop alerts; package: libnotify-bin)"
        return
    fi

    if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
        doctor_ready "Desktop alerts available (notify-send + graphical/D-Bus session)"
    else
        doctor_ready "notify-send installed (no GUI/D-Bus session; alerts are skipped when headless)"
    fi
}

check_systemd() {
    local linger_user="" linger_line="" linger_state="unknown"

    section "SYSTEMD USER MANAGER & TIMERS"

    if command_exists systemctl; then
        doctor_ready "systemctl is installed"
        if systemctl --user show-environment >/dev/null 2>&1; then
            doctor_ready "systemd user manager is reachable (scheduled timers can run)"
        else
            doctor_action "systemd user manager is unreachable (headless or broken D-Bus session)"
            info "Timers need a graphical login; for headless hosts run once: loginctl enable-linger <user>"
        fi
    else
        doctor_action "systemctl is not installed (scheduled report timers are unavailable)"
    fi

    linger_user="${USER:-$(id -un 2>/dev/null || printf 'unknown')}"
    if command_exists loginctl; then
        linger_line="$(loginctl show-user "$linger_user" -p Linger 2>/dev/null || true)"
        linger_state="${linger_line#Linger=}"
        [[ -n "$linger_state" ]] || linger_state="unknown"
        info "Linger         : $linger_state (informational; keeps user timers running after logout)"
    else
        info "Linger         : unknown (loginctl is not installed)"
    fi

    check_notifications
}

# ------------------------------------------------------------
# 5. Core & optional system utilities
# ------------------------------------------------------------

check_utilities() {
    local -a core=(systemctl journalctl ss ip findmnt dpkg-query apt-get tar gzip sha256sum)
    local -a optional=(sensors smartctl ufw aa-status notify-send)
    local -a packages=(lm-sensors smartmontools ufw apparmor-utils libnotify-bin)
    local -a uses=(
        "hardware thermal readings; the /sys/class/thermal fallback still works"
        "hardware SMART drive health"
        "security firewall status"
        "security AppArmor status"
        "timer and --notify desktop alerts"
    )
    local tool index
    local -a missing=()

    section "CORE & OPTIONAL SYSTEM UTILITIES"

    for tool in "${core[@]}"; do
        if ! command_exists "$tool"; then
            missing+=("$tool")
        fi
    done

    if (( ${#missing[@]} == 0 )); then
        doctor_ready "Core utilities present (${#core[@]}/${#core[@]}): ${core[*]}"
    else
        doctor_action "Core utilities missing: ${missing[*]}"
        info "Fix: install the matching package (coreutils, util-linux, iproute2, dpkg, apt, tar, gzip)"
    fi

    # notify-send is reported with the session detail in section 4.
    for index in "${!optional[@]}"; do
        tool="${optional[$index]}"
        [[ "$tool" == "notify-send" ]] && continue

        if command_exists "$tool"; then
            doctor_ready "Optional utility present: $tool"
        else
            doctor_optional "Optional utility missing: $tool (${uses[$index]}; package: ${packages[$index]})"
        fi
    done
}

# ------------------------------------------------------------
# Summary
# ------------------------------------------------------------

print_summary() {
    section "DOCTOR SUMMARY"
    printf '  %-16s: %d\n' "Ready" "$DOCTOR_READY"
    printf '  %-16s: %d\n' "Optional missing" "$DOCTOR_OPTIONAL"
    printf '  %-16s: %d\n' "Action needed" "$DOCTOR_ACTION"

    if (( DOCTOR_CORE_FAIL > 0 )); then
        error "Core readiness failed; fix the actions above, then run 'knownstate doctor' again."
        return 1
    fi

    success "Core readiness passed; Knownstate can run its read-only audits on this host."
    return 0
}

run_doctor() {
    banner
    printf '  KNOWNSTATE DOCTOR - environment & readiness check\n'
    info "Toolkit      : Knownstate 0.7.0"

    check_runtime
    check_integration
    check_configuration
    check_systemd
    check_utilities

    print_summary
}

# ------------------------------------------------------------
# Entry point
# ------------------------------------------------------------

case "${1:-}" in
    "")
        run_doctor
        exit $?
        ;;
    help|-h|--help)
        if (( $# > 1 )); then
            error "Unexpected doctor arguments: ${*:2}"
            info "Usage: knownstate doctor [help]"
            exit 2
        fi
        show_help
        exit 0
        ;;
    *)
        error "Unknown doctor argument: $1"
        info "Usage: knownstate doctor [help]"
        exit 2
        ;;
esac
