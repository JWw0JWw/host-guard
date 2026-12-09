#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Shared Library
# File: lib/common.sh
# Version: 0.7.0
# ============================================================

# ------------------------------------------------------------
# Core paths
# ------------------------------------------------------------

KNOWNSTATE_ROOT="${KNOWNSTATE_ROOT:-$(
    cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd
)}"
KNOWNSTATE_LOG_DIR="$KNOWNSTATE_ROOT/logs"
KNOWNSTATE_LOG_FILE="$KNOWNSTATE_LOG_DIR/knownstate.log"
KNOWNSTATE_FINDINGS_ENGINE="$KNOWNSTATE_ROOT/lib/findings_engine.py"
KNOWNSTATE_CATALOG_FILE="$KNOWNSTATE_ROOT/config/diagnostic_catalog.json"
KNOWNSTATE_REPORTS_DIR="${KNOWNSTATE_REPORTS_DIR:-$KNOWNSTATE_ROOT/reports}"
KNOWNSTATE_RETENTION_ENGINE="$KNOWNSTATE_ROOT/lib/report_retention.py"
KNOWNSTATE_NOTIFY_ENGINE="$KNOWNSTATE_ROOT/lib/notify_engine.py"
KNOWNSTATE_SETTINGS_FILE="${KNOWNSTATE_SETTINGS_FILE:-$KNOWNSTATE_ROOT/config/settings.conf}"
KNOWNSTATE_NOTIFY_STATE_DIR="${KNOWNSTATE_NOTIFY_STATE_DIR:-$KNOWNSTATE_ROOT/snapshots/notifications}"

# Python report/notification helpers, child modules, and catalog
# verification/diagnostic commands run through `bash -c` inherit these paths.
export KNOWNSTATE_ROOT KNOWNSTATE_REPORTS_DIR KNOWNSTATE_SETTINGS_FILE \
    KNOWNSTATE_NOTIFY_STATE_DIR

# Load tracked defaults followed by optional host-specific overrides.
knownstate_source_settings() {
    local settings_file="${1:-$KNOWNSTATE_SETTINGS_FILE}"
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

mkdir -p "$KNOWNSTATE_LOG_DIR"

# ------------------------------------------------------------
# Logging
# ------------------------------------------------------------

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log_write() {
    local level="$1"
    local message="$2"

    printf '[%s] [%s] %s\n' "$(timestamp)" "$level" "$message" >> "$KNOWNSTATE_LOG_FILE"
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
    printf '  KNOWNSTATE - Linux System Maintenance Toolkit\n'
    printf '============================================================\n'
    printf '\n'
}

# ------------------------------------------------------------
# Report capture & compact terminal digest
# ------------------------------------------------------------

KNOWNSTATE_TERMINAL_DETAIL="${KNOWNSTATE_TERMINAL_DETAIL:-compact}"

# Resolve one terminal-detail flag against the current mode.
# `--full` and `--quiet` keep their last-wins behavior; `--json` must never be
# combined with either of them, so a conflicting request exits 2.
knownstate_resolve_terminal_detail() {
    local requested="$1"
    local current="${KNOWNSTATE_TERMINAL_DETAIL:-compact}"

    case "$requested" in
        full|quiet)
            if [[ "$current" == "json" ]]; then
                error "Cannot combine --json with --full or --quiet."
                return 2
            fi
            ;;
        json)
            if [[ "$current" == "full" || "$current" == "quiet" ]]; then
                error "Cannot combine --json with --full or --quiet."
                return 2
            fi
            ;;
        *)
            error "Unknown terminal detail: $requested"
            return 2
            ;;
    esac

    KNOWNSTATE_TERMINAL_DETAIL="$requested"
}

# Print the compact/quiet terminal digest for a saved report.
knownstate_render_digest() {
    local mode="$1"
    local findings_file="$2"
    local report_file="$3"
    local title="$4"
    local hint="${5:-}"

    if [[ -f "$KNOWNSTATE_FINDINGS_ENGINE" ]] && command_exists python3; then
        local digest
        digest=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-digest \
            "$mode" "$findings_file" "$KNOWNSTATE_CATALOG_FILE" \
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
knownstate_prune_reports() {
    local report_type="$1"
    local output status

    [[ -f "$KNOWNSTATE_RETENTION_ENGINE" ]] || return 0
    command_exists python3 || return 0
    [[ -d "$KNOWNSTATE_REPORTS_DIR" ]] || return 0

    output=$(python3 "$KNOWNSTATE_RETENTION_ENGINE" prune \
        --reports-dir "$KNOWNSTATE_REPORTS_DIR" \
        --type "$report_type" \
        --settings "$KNOWNSTATE_SETTINGS_FILE" 2>&1)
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
knownstate_notify_report() {
    local report_type="$1"
    local findings_file="$2"
    local report_file="$3"
    local deliver="no" notify_bin output status
    local -a command

    [[ -f "$KNOWNSTATE_NOTIFY_ENGINE" ]] || return 0
    command_exists python3 || return 0
    [[ -f "$findings_file" ]] || return 0

    if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" && "$report_type" != "overview" ]]; then
        return 0
    fi

    if [[ "${KNOWNSTATE_NOTIFY_REQUESTED:-0}" == "1" || "${KNOWNSTATE_TIMER_NOTIFY:-0}" == "1" ]]; then
        deliver="yes"
    fi

    notify_bin="${KNOWNSTATE_NOTIFY_SEND:-notify-send}"
    if [[ "$deliver" == "yes" && "${KNOWNSTATE_NOTIFY_DRY_RUN:-0}" != "1" ]]; then
        if ! command_exists "$notify_bin"; then
            log_write "INFO" "Desktop notification skipped (${report_type}): ${notify_bin} is unavailable."
            deliver="no"
        elif [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" && -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
            log_write "INFO" "Desktop notification skipped (${report_type}): no graphical/D-Bus session."
            deliver="no"
        fi
    fi

    command=(python3 "$KNOWNSTATE_NOTIFY_ENGINE" report \
        --type "$report_type" \
        --findings "$findings_file" \
        --report "$report_file" \
        --catalog "$KNOWNSTATE_CATALOG_FILE" \
        --state-dir "${KNOWNSTATE_NOTIFY_STATE_DIR:-$KNOWNSTATE_ROOT/snapshots/notifications}" \
        --deliver "$deliver" \
        --notify-send "$notify_bin")
    [[ "${KNOWNSTATE_NOTIFY_DRY_RUN:-0}" == "1" ]] && command+=(--dry-run)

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
# `KNOWNSTATE_OVERVIEW_MODE=1` keeps the legacy capture used by
# overview.sh, which composes its own master report.
knownstate_report_module() {
    local module="$1"
    local title="$2"
    local audit_function="$3"
    local hint="${4:-}"

    local report_dir="$KNOWNSTATE_REPORTS_DIR"
    mkdir -p "$report_dir"

    local report_file
    report_file="$report_dir/${module}_$(date '+%Y%m%d_%H%M%S_%N').txt"

    if [[ "$KNOWNSTATE_TERMINAL_DETAIL" == "full" ]]; then
        {
            "$audit_function"
            knownstate_notify_report "$module" "$KNOWNSTATE_FINDINGS_FILE" "$report_file"
            finalize_findings
            printf '\nReport saved to: %s\n' "$report_file"
        } | tee "$report_file"
        knownstate_prune_reports "$module"
        return
    fi

    if [[ "$KNOWNSTATE_TERMINAL_DETAIL" == "json" ]]; then
        "$audit_function" > "$report_file"

        # Render before finalize_findings consumes (and removes) the file.
        local json_document=""
        if [[ -f "$KNOWNSTATE_FINDINGS_ENGINE" ]] && command_exists python3; then
            json_document=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-json \
                "$KNOWNSTATE_FINDINGS_FILE" "$KNOWNSTATE_CATALOG_FILE" \
                "$report_file" "knownstate ${module}" 2>/dev/null || true)
        fi

        knownstate_notify_report "$module" "$KNOWNSTATE_FINDINGS_FILE" "$report_file"
        finalize_findings >> "$report_file"
        printf '\nReport saved to: %s\n' "$report_file" >> "$report_file"

        if [[ -n "$json_document" ]]; then
            printf '%s\n' "$json_document"
        else
            printf '[FAIL] JSON output unavailable; see %s\n' "$report_file" >&2
        fi

        # Keep stdout parseable: retention warnings go to stderr.
        knownstate_prune_reports "$module" >&2
        return
    fi

    "$audit_function" > "$report_file"

    # Render before finalize_findings consumes the findings file.
    knownstate_render_digest "$KNOWNSTATE_TERMINAL_DETAIL" \
        "$KNOWNSTATE_FINDINGS_FILE" "$report_file" "$title" "$hint"

    knownstate_notify_report "$module" "$KNOWNSTATE_FINDINGS_FILE" "$report_file"
    finalize_findings >> "$report_file"
    printf '\nReport saved to: %s\n' "$report_file" >> "$report_file"
    knownstate_prune_reports "$module"
}

# ------------------------------------------------------------
# Utility helpers
# ------------------------------------------------------------

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

knownstate_init() {
    mkdir -p \
        "$KNOWNSTATE_LOG_DIR" \
        "$KNOWNSTATE_REPORTS_DIR" \
        "$KNOWNSTATE_ROOT/snapshots" \
        "$KNOWNSTATE_ROOT/backups"
    touch "$KNOWNSTATE_LOG_FILE"
}

# ------------------------------------------------------------
# Unified Findings Engine helpers
# ------------------------------------------------------------

KNOWNSTATE_ACTIVE_MODULE=""
KNOWNSTATE_FINDINGS_FILE=""
KNOWNSTATE_OWNS_FINDINGS_FILE=0

# ------------------------------------------------------------
# Findings contract (loaded once per process by init_findings)
# ------------------------------------------------------------

KNOWNSTATE_VALID_SEVERITIES=" PASS INFO NOTICE WARN CRITICAL "
KNOWNSTATE_DECLARED_PLACEHOLDERS=""
KNOWNSTATE_CONTRACT_LOADED=0
declare -A KNOWNSTATE_VALID_IDS=()

knownstate_load_contract() {
    KNOWNSTATE_CONTRACT_LOADED=0

    if [[ ! -f "$KNOWNSTATE_FINDINGS_ENGINE" ]] || ! command_exists python3; then
        return 0
    fi

    if [[ ! -f "$KNOWNSTATE_CATALOG_FILE" ]]; then
        return 0
    fi

    local id_output
    if ! id_output=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" \
        list-finding-ids "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null); then
        return 0
    fi

    if [[ -z "$id_output" ]]; then
        return 0
    fi

    local id
    while IFS= read -r id; do
        if [[ -n "$id" ]]; then
            KNOWNSTATE_VALID_IDS["$id"]=1
        fi
    done <<< "$id_output"

    KNOWNSTATE_DECLARED_PLACEHOLDERS=$(python3 "$KNOWNSTATE_FINDINGS_ENGINE" \
        list-placeholders "$KNOWNSTATE_CATALOG_FILE" 2>/dev/null | tr '\n' ' ')
    KNOWNSTATE_CONTRACT_LOADED=1
}

init_findings() {
    local module_name="${1:-unknown}"
    KNOWNSTATE_ACTIVE_MODULE="$module_name"
    knownstate_load_contract

    if [[ -n "${KNOWNSTATE_SHARED_FINDINGS_FILE:-}" ]]; then
        KNOWNSTATE_FINDINGS_FILE="$KNOWNSTATE_SHARED_FINDINGS_FILE"
        KNOWNSTATE_OWNS_FINDINGS_FILE=0
    else
        KNOWNSTATE_FINDINGS_FILE=$(mktemp "/tmp/knownstate_findings_${module_name}.XXXXXX")
        KNOWNSTATE_OWNS_FINDINGS_FILE=1
    fi
}

record_finding() {
    local severity="${1:-INFO}"
    local finding_id="${2:-KNOWNSTATE_UNCLASSIFIED}"
    local message="${3:-}"
    local evidence="${4:-}"
    local context="${5:-}"

    # Fail loudly instead of silently recording invalid contract values.
    case "$KNOWNSTATE_VALID_SEVERITIES" in
        *" $severity "*)
            ;;
        *)
            error "Invalid finding severity '$severity' in module '${KNOWNSTATE_ACTIVE_MODULE:-unknown}' (allowed: PASS INFO NOTICE WARN CRITICAL)"
            return 2
            ;;
    esac

    if (( KNOWNSTATE_CONTRACT_LOADED == 1 )) \
        && [[ -z "${KNOWNSTATE_VALID_IDS[$finding_id]:-}" ]]; then
        error "Unregistered finding ID '$finding_id' in module '${KNOWNSTATE_ACTIVE_MODULE:-unknown}' (register it in config/diagnostic_catalog.json)"
        return 2
    fi

    [[ -z "$KNOWNSTATE_FINDINGS_FILE" ]] && return 0

    local clean_msg clean_ev clean_ctx
    clean_msg=$(printf '%s' "$message" | tr '\t\r' '  ' | sed ':a;N;$!ba;s/\n/\\n/g')
    clean_ev=$(printf '%s' "$evidence" | tr '\t\r' '  ' | sed ':a;N;$!ba;s/\n/\\n/g')
    clean_ctx=$(printf '%s' "$context" | tr '\t\r\n' '   ')

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$(timestamp)" \
        "${KNOWNSTATE_ACTIVE_MODULE:-unknown}" \
        "$severity" \
        "$finding_id" \
        "$clean_msg" \
        "$clean_ev" \
        "$clean_ctx" >> "$KNOWNSTATE_FINDINGS_FILE"
}

finalize_findings() {
    [[ -z "$KNOWNSTATE_FINDINGS_FILE" ]] && return 0

    if (( KNOWNSTATE_OWNS_FINDINGS_FILE == 1 )); then
        if [[ -f "$KNOWNSTATE_FINDINGS_ENGINE" ]] && command_exists python3; then
            python3 "$KNOWNSTATE_FINDINGS_ENGINE" render-module \
                "$KNOWNSTATE_FINDINGS_FILE" \
                "$KNOWNSTATE_CATALOG_FILE"
        fi
        rm -f -- "$KNOWNSTATE_FINDINGS_FILE"
        KNOWNSTATE_FINDINGS_FILE=""
    fi
}
