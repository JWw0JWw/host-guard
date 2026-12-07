#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Shared Library
# File: lib/common.sh
# Version: 0.7.0
# ============================================================

# ------------------------------------------------------------
# Core paths
# ------------------------------------------------------------

SYSMAINT_ROOT="${SYSMAINT_ROOT:-$(
    cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd
)}"
SYSMAINT_LOG_DIR="$SYSMAINT_ROOT/logs"
SYSMAINT_LOG_FILE="$SYSMAINT_LOG_DIR/sysmaint.log"
SYSMAINT_FINDINGS_ENGINE="$SYSMAINT_ROOT/lib/findings_engine.py"
SYSMAINT_CATALOG_FILE="$SYSMAINT_ROOT/config/diagnostic_catalog.json"
SYSMAINT_REPORTS_DIR="${SYSMAINT_REPORTS_DIR:-$SYSMAINT_ROOT/reports}"
SYSMAINT_RETENTION_ENGINE="$SYSMAINT_ROOT/lib/report_retention.py"
SYSMAINT_NOTIFY_ENGINE="$SYSMAINT_ROOT/lib/notify_engine.py"
SYSMAINT_SETTINGS_FILE="${SYSMAINT_SETTINGS_FILE:-$SYSMAINT_ROOT/config/settings.conf}"
SYSMAINT_NOTIFY_STATE_DIR="${SYSMAINT_NOTIFY_STATE_DIR:-$SYSMAINT_ROOT/snapshots/notifications}"

# Python report/notification helpers, child modules, and catalog
# verification/diagnostic commands run through `bash -c` inherit these paths.
export SYSMAINT_ROOT SYSMAINT_REPORTS_DIR SYSMAINT_SETTINGS_FILE \
    SYSMAINT_NOTIFY_STATE_DIR

# Load tracked defaults followed by optional host-specific overrides.
sysmaint_source_settings() {
    local settings_file="${1:-$SYSMAINT_SETTINGS_FILE}"
    local local_file

    local_file="$(dirname -- "$settings_file")/local.conf"

    if [[ -f "$settings_file" ]]; then
        # shellcheck disable=SC1090
        source "$settings_file"
    fi
    if [[ -f "$local_file" ]]; then
        # shellcheck disable=SC1090
        source "$local_file"
    fi
}

mkdir -p "$SYSMAINT_LOG_DIR"

# ------------------------------------------------------------
# Logging
# ------------------------------------------------------------

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log_write() {
    local level="$1"
    local message="$2"

    printf '[%s] [%s] %s\n' "$(timestamp)" "$level" "$message" >> "$SYSMAINT_LOG_FILE"
}

# ------------------------------------------------------------
# Console output helpers
# ------------------------------------------------------------

info() {
    printf '[INFO] %s\n' "$1"
    log_write "INFO" "$1"
}

notice() {
    printf '[NOTICE] %s\n' "$1"
    log_write "NOTICE" "$1"
}

success() {
    printf '[PASS] %s\n' "$1"
    log_write "PASS" "$1"
}

warning() {
    printf '[WARN] %s\n' "$1"
    log_write "WARN" "$1"
}

critical() {
    printf '[CRITICAL] %s\n' "$1"
    log_write "CRITICAL" "$1"
}

error() {
    printf '[FAIL] %s\n' "$1" >&2
    log_write "FAIL" "$1"
}

section() {
    printf '\n--- %s --- \n' "$1"
}

banner() {
    printf '\n'
    printf '============================================================\n'
    printf '  SYSMAINT - Linux System Maintenance Toolkit\n'
    printf '============================================================\n'
    printf '\n'
}

# ------------------------------------------------------------
# Report capture & compact terminal digest
# ------------------------------------------------------------

SYSMAINT_TERMINAL_DETAIL="${SYSMAINT_TERMINAL_DETAIL:-compact}"

# Print the compact/quiet terminal digest for a saved report.
sysmaint_render_digest() {
    local mode="$1"
    local findings_file="$2"
    local report_file="$3"
    local title="$4"
    local hint="${5:-}"

    if [[ -f "$SYSMAINT_FINDINGS_ENGINE" ]] && command_exists python3; then
        local digest
        digest=$(python3 "$SYSMAINT_FINDINGS_ENGINE" render-digest \
            "$mode" "$findings_file" "$SYSMAINT_CATALOG_FILE" \
            "$report_file" "$title" "$hint" 2>/dev/null || true)
        if [[ -n "$digest" ]]; then
            printf '%s\n' "$digest"
            return 0
        fi
    fi

    printf '[FAIL] Terminal digest unavailable; see %s\n' "$report_file"
}

# Apply age and per-type count retention after a report is saved.
# Failures are logged but never fail the audit that produced the report.
sysmaint_prune_reports() {
    local report_type="$1"
    local output status

    [[ -f "$SYSMAINT_RETENTION_ENGINE" ]] || return 0
    command_exists python3 || return 0
    [[ -d "$SYSMAINT_REPORTS_DIR" ]] || return 0

    output=$(python3 "$SYSMAINT_RETENTION_ENGINE" prune \
        --reports-dir "$SYSMAINT_REPORTS_DIR" \
        --type "$report_type" \
        --settings "$SYSMAINT_SETTINGS_FILE" 2>&1)
    status=$?

    if [[ -n "$output" ]]; then
        log_write "INFO" "Report retention (${report_type}): ${output//$'\n'/ | }"
    fi
    if (( status != 0 )); then
        warning "Automatic report retention for '${report_type}' did not complete cleanly."
    fi

    return 0
}

# Record the current non-passing findings for future new-issue diffing and,
# when requested, deliver a non-intrusive desktop notification. Delivery
# failures never change the report's exit status.
sysmaint_notify_report() {
    local report_type="$1"
    local findings_file="$2"
    local report_file="$3"
    local deliver="no" notify_bin output status
    local -a command

    [[ -f "$SYSMAINT_NOTIFY_ENGINE" ]] || return 0
    command_exists python3 || return 0
    [[ -f "$findings_file" ]] || return 0

    if [[ "${SYSMAINT_OVERVIEW_MODE:-0}" == "1" && "$report_type" != "overview" ]]; then
        return 0
    fi

    if [[ "${SYSMAINT_NOTIFY_REQUESTED:-0}" == "1" || "${SYSMAINT_TIMER_NOTIFY:-0}" == "1" ]]; then
        deliver="yes"
    fi

    notify_bin="${SYSMAINT_NOTIFY_SEND:-notify-send}"
    if [[ "$deliver" == "yes" && "${SYSMAINT_NOTIFY_DRY_RUN:-0}" != "1" ]]; then
        if ! command_exists "$notify_bin"; then
            log_write "INFO" "Desktop notification skipped (${report_type}): ${notify_bin} is unavailable."
            deliver="no"
        elif [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" && -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
            log_write "INFO" "Desktop notification skipped (${report_type}): no graphical/D-Bus session."
            deliver="no"
        fi
    fi

    command=(python3 "$SYSMAINT_NOTIFY_ENGINE" report \
        --type "$report_type" \
        --findings "$findings_file" \
        --report "$report_file" \
        --catalog "$SYSMAINT_CATALOG_FILE" \
        --state-dir "${SYSMAINT_NOTIFY_STATE_DIR:-$SYSMAINT_ROOT/snapshots/notifications}" \
        --deliver "$deliver" \
        --notify-send "$notify_bin")
    [[ "${SYSMAINT_NOTIFY_DRY_RUN:-0}" == "1" ]] && command+=(--dry-run)

    output=$("${command[@]}" 2>&1)
    status=$?

    if [[ -n "$output" ]]; then
        log_write "INFO" "Notification (${report_type}): ${output//$'\n'/ | }"
    fi
    if (( status != 0 )); then
        log_write "INFO" "Notification (${report_type}) did not complete; report status is unchanged."
    fi

    return 0
}

# Run an audit body function and persist its complete output.
#
#   full     stream exactly what the report contains (tee)
#   compact  save the full report, print concerns plus fix hints
#   quiet    save the full report, print counts and the report path
#
# `SYSMAINT_OVERVIEW_MODE=1` keeps the legacy capture used by
# overview.sh, which composes its own master report.
sysmaint_report_module() {
    local module="$1"
    local title="$2"
    local audit_function="$3"
    local hint="${4:-}"

    local report_dir="$SYSMAINT_REPORTS_DIR"
    mkdir -p "$report_dir"

    local report_file
    report_file="$report_dir/${module}_$(date '+%Y%m%d_%H%M%S_%N').txt"

    if [[ "$SYSMAINT_TERMINAL_DETAIL" == "full" ]]; then
        {
            "$audit_function"
            sysmaint_notify_report "$module" "$SYSMAINT_FINDINGS_FILE" "$report_file"
            finalize_findings
            printf '\nReport saved to: %s\n' "$report_file"
        } | tee "$report_file"
        sysmaint_prune_reports "$module"
        return
    fi

    "$audit_function" > "$report_file"

    # Render before finalize_findings consumes the findings file.
    sysmaint_render_digest "$SYSMAINT_TERMINAL_DETAIL" \
        "$SYSMAINT_FINDINGS_FILE" "$report_file" "$title" "$hint"

    sysmaint_notify_report "$module" "$SYSMAINT_FINDINGS_FILE" "$report_file"
    finalize_findings >> "$report_file"
    printf '\nReport saved to: %s\n' "$report_file" >> "$report_file"
    sysmaint_prune_reports "$module"
}

# ------------------------------------------------------------
# Utility helpers
# ------------------------------------------------------------

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

sysmaint_init() {
    mkdir -p \
        "$SYSMAINT_LOG_DIR" \
        "$SYSMAINT_REPORTS_DIR" \
        "$SYSMAINT_ROOT/snapshots" \
        "$SYSMAINT_ROOT/backups"
    touch "$SYSMAINT_LOG_FILE"
}

# ------------------------------------------------------------
# Unified Findings Engine helpers
# ------------------------------------------------------------

SYSMAINT_ACTIVE_MODULE=""
SYSMAINT_FINDINGS_FILE=""
SYSMAINT_OWNS_FINDINGS_FILE=0

# ------------------------------------------------------------
# Findings contract (loaded once per process by init_findings)
# ------------------------------------------------------------

SYSMAINT_VALID_SEVERITIES=" PASS INFO NOTICE WARN CRITICAL "
SYSMAINT_DECLARED_PLACEHOLDERS=""
SYSMAINT_CONTRACT_LOADED=0
declare -A SYSMAINT_VALID_IDS=()

sysmaint_load_contract() {
    SYSMAINT_CONTRACT_LOADED=0

    if [[ ! -f "$SYSMAINT_FINDINGS_ENGINE" ]] || ! command_exists python3; then
        return 0
    fi

    if [[ ! -f "$SYSMAINT_CATALOG_FILE" ]]; then
        return 0
    fi

    local id_output
    if ! id_output=$(python3 "$SYSMAINT_FINDINGS_ENGINE" \
        list-finding-ids "$SYSMAINT_CATALOG_FILE" 2>/dev/null); then
        return 0
    fi

    if [[ -z "$id_output" ]]; then
        return 0
    fi

    local id
    while IFS= read -r id; do
        if [[ -n "$id" ]]; then
            SYSMAINT_VALID_IDS["$id"]=1
        fi
    done <<< "$id_output"

    SYSMAINT_DECLARED_PLACEHOLDERS=$(python3 "$SYSMAINT_FINDINGS_ENGINE" \
        list-placeholders "$SYSMAINT_CATALOG_FILE" 2>/dev/null | tr '\n' ' ')
    SYSMAINT_CONTRACT_LOADED=1
}

init_findings() {
    local module_name="${1:-unknown}"
    SYSMAINT_ACTIVE_MODULE="$module_name"
    sysmaint_load_contract

    if [[ -n "${SYSMAINT_SHARED_FINDINGS_FILE:-}" ]]; then
        SYSMAINT_FINDINGS_FILE="$SYSMAINT_SHARED_FINDINGS_FILE"
        SYSMAINT_OWNS_FINDINGS_FILE=0
    else
        SYSMAINT_FINDINGS_FILE=$(mktemp "/tmp/sysmaint_findings_${module_name}.XXXXXX")
        SYSMAINT_OWNS_FINDINGS_FILE=1
    fi
}

record_finding() {
    local severity="${1:-INFO}"
    local finding_id="${2:-SYSMAINT_UNCLASSIFIED}"
    local message="${3:-}"
    local evidence="${4:-}"
    local context="${5:-}"

    # Fail loudly instead of silently recording invalid contract values.
    case "$SYSMAINT_VALID_SEVERITIES" in
        *" $severity "*)
            ;;
        *)
            error "Invalid finding severity '$severity' in module '${SYSMAINT_ACTIVE_MODULE:-unknown}' (allowed: PASS INFO NOTICE WARN CRITICAL)"
            return 2
            ;;
    esac

    if (( SYSMAINT_CONTRACT_LOADED == 1 )) \
        && [[ -z "${SYSMAINT_VALID_IDS[$finding_id]:-}" ]]; then
        error "Unregistered finding ID '$finding_id' in module '${SYSMAINT_ACTIVE_MODULE:-unknown}' (register it in config/diagnostic_catalog.json)"
        return 2
    fi

    [[ -z "$SYSMAINT_FINDINGS_FILE" ]] && return 0

    local clean_msg clean_ev clean_ctx
    clean_msg=$(printf '%s' "$message" | tr '\t\r' '  ' | sed ':a;N;$!ba;s/\n/\\n/g')
    clean_ev=$(printf '%s' "$evidence" | tr '\t\r' '  ' | sed ':a;N;$!ba;s/\n/\\n/g')
    clean_ctx=$(printf '%s' "$context" | tr '\t\r\n' '   ')

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$(timestamp)" \
        "${SYSMAINT_ACTIVE_MODULE:-unknown}" \
        "$severity" \
        "$finding_id" \
        "$clean_msg" \
        "$clean_ev" \
        "$clean_ctx" >> "$SYSMAINT_FINDINGS_FILE"
}

finalize_findings() {
    [[ -z "$SYSMAINT_FINDINGS_FILE" ]] && return 0

    if (( SYSMAINT_OWNS_FINDINGS_FILE == 1 )); then
        if [[ -f "$SYSMAINT_FINDINGS_ENGINE" ]] && command_exists python3; then
            python3 "$SYSMAINT_FINDINGS_ENGINE" render-module \
                "$SYSMAINT_FINDINGS_FILE" \
                "$SYSMAINT_CATALOG_FILE"
        fi
        rm -f -- "$SYSMAINT_FINDINGS_FILE"
        SYSMAINT_FINDINGS_FILE=""
    fi
}
