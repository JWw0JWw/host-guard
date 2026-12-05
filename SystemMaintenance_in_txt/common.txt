#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Shared Library
# File: lib/common.sh
# Version: 0.5.0
# ============================================================

# ------------------------------------------------------------
# Core paths
# ------------------------------------------------------------

SYSMAINT_ROOT="${SYSMAINT_ROOT:-$HOME/SystemMaintenance}"
SYSMAINT_LOG_DIR="$SYSMAINT_ROOT/logs"
SYSMAINT_LOG_FILE="$SYSMAINT_LOG_DIR/sysmaint.log"
SYSMAINT_FINDINGS_ENGINE="$SYSMAINT_ROOT/lib/findings_engine.py"
SYSMAINT_CATALOG_FILE="$SYSMAINT_ROOT/config/diagnostic_catalog.json"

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
# Utility helpers
# ------------------------------------------------------------

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

sysmaint_init() {
    mkdir -p \
        "$SYSMAINT_LOG_DIR" \
        "$SYSMAINT_ROOT/reports" \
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
