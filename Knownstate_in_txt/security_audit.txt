#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Security Baseline Audit Module
# File: modules/security/security_audit.sh
# Version: 0.7.0
# Read-only host security posture baseline checks
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

# ------------------------------------------------------------
# UID 0 account check
# ------------------------------------------------------------

check_uid_zero() {
    section "Superuser (UID 0) Accounts"

    local -a uid0_users=()
    mapfile -t uid0_users < <(awk -F: '$3 == 0 {print $1}' /etc/passwd 2>/dev/null)

    if (( ${#uid0_users[@]} == 1 )) && [[ "${uid0_users}" == "root" ]]; then
        success "Only 'root' holds UID 0 privileges."
        record_finding "PASS" "KNOWNSTATE_SECURITY_UID0_OK" \
            "Only root holds UID 0 privileges" "" ""
    else
        critical "Unexpected UID 0 accounts detected: ${uid0_users[*]:-none}"
        record_finding "CRITICAL" "KNOWNSTATE_SECURITY_UID0_EXTRA" \
            "Unexpected UID 0 account configuration: ${uid0_users[*]:-none}" \
            "UID 0 entries in /etc/passwd: ${uid0_users[*]:-none}" ""
    fi
}

# ------------------------------------------------------------
# UFW firewall status
# ------------------------------------------------------------

check_firewall() {
    section "Host Firewall Status (UFW)"

    if ! command_exists ufw; then
        warning "UFW is not installed."
        record_finding "WARN" "KNOWNSTATE_FIREWALL_INACTIVE" \
            "UFW firewall utility is not installed" "" ""
        return
    fi

    local ufw_state=""
    if ufw_state=$(ufw status 2>/dev/null | head -n 1); then
        if [[ "$ufw_state" == *"Status: active"* ]]; then
            success "UFW firewall is active."
            record_finding "PASS" "KNOWNSTATE_FIREWALL_ACTIVE" \
                "UFW host firewall is active" "" ""
            return
        elif [[ "$ufw_state" == *"Status: inactive"* ]]; then
            warning "UFW firewall is inactive."
            record_finding "WARN" "KNOWNSTATE_FIREWALL_INACTIVE" \
                "UFW host firewall is inactive" "$ufw_state" ""
            return
        fi
    fi

    if [[ -f /etc/ufw/ufw.conf ]] && grep -q '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null; then
        success "UFW firewall is enabled in /etc/ufw/ufw.conf."
        record_finding "PASS" "KNOWNSTATE_FIREWALL_ACTIVE" \
            "UFW host firewall is enabled in /etc/ufw/ufw.conf" "" ""
    else
        warning "UFW firewall appears disabled or requires sudo to inspect."
        record_finding "WARN" "KNOWNSTATE_FIREWALL_INACTIVE" \
            "UFW host firewall is disabled or inactive" \
            "Checked /etc/ufw/ufw.conf ENABLED flag" ""
    fi
}

# ------------------------------------------------------------
# AppArmor status
# ------------------------------------------------------------

check_apparmor() {
    section "AppArmor Mandatory Access Control"

    local aa_enabled="/sys/module/apparmor/parameters/enabled"

    if [[ -r "$aa_enabled" ]] && [[ "$(cat "$aa_enabled" 2>/dev/null)" == "Y" ]]; then
        success "AppArmor kernel module is enabled."
        record_finding "PASS" "KNOWNSTATE_APPARMOR_ACTIVE" \
            "AppArmor kernel module is enabled" "" ""
    else
        warning "AppArmor is disabled or unavailable."
        record_finding "WARN" "KNOWNSTATE_APPARMOR_DISABLED" \
            "AppArmor mandatory access control is disabled" "" ""
    fi
}

# ------------------------------------------------------------
# Temporary directory permissions
# ------------------------------------------------------------

check_tmp_permissions() {
    section "Temporary Directory Permissions"

    local dir mode owner
    local issues=0

    for dir in /tmp /var/tmp; do
        if [[ ! -d "$dir" ]]; then
            continue
        fi
        mode=$(stat -c '%a' "$dir" 2>/dev/null || echo "")
        owner=$(stat -c '%U:%G' "$dir" 2>/dev/null || echo "")
        info "$dir -> mode=$mode owner=$owner"

        if [[ "$mode" != "1777" || "$owner" != "root:root" ]]; then
            warning "$dir permissions/ownership unexpected ($mode $owner; expected 1777 root:root)."
            ((issues += 1))
        fi
    done

    if (( issues == 0 )); then
        success "/tmp and /var/tmp have standard 1777 root:root permissions."
        record_finding "PASS" "KNOWNSTATE_TMP_PERMS_OK" \
            "/tmp and /var/tmp match 1777 root:root permissions" "" ""
    else
        record_finding "WARN" "KNOWNSTATE_TMP_PERMS_WARN" \
            "Temporary directory permissions or ownership differ from 1777 root:root" \
            "Detected $issues directory mismatch(es)" ""
    fi
}

# ------------------------------------------------------------
# Pending security updates (read-only APT simulation)
# ------------------------------------------------------------

check_security_updates() {
    section "Pending Security Updates"

    if ! command_exists apt-get; then
        info "apt-get unavailable; skipping security-update check."
        return
    fi

    local simulation
    simulation=$(apt-get -s upgrade 2>/dev/null | grep '^Inst ' || true)

    if [[ -z "$simulation" ]]; then
        success "No pending security updates were found."
        record_finding "PASS" "KNOWNSTATE_SECURITY_UPDATES_NONE" \
            "No pending security package updates found" \
            "apt-get -s upgrade listed no package changes" ""
        return
    fi

    local pending
    pending=$(printf '%s\n' "$simulation" | grep -ci 'security' || true)
    pending="${pending:-0}"

    if (( pending == 0 )); then
        success "No security-pocket package updates are pending."
        record_finding "PASS" "KNOWNSTATE_SECURITY_UPDATES_NONE" \
            "No pending security package updates found" \
            "apt-get -s upgrade listed no security-pocket packages" ""
        return
    fi

    local sample
    sample=$(printf '%s\n' "$simulation" | grep -i 'security' |
        head -n 5 | awk '{print $2}' | tr '\n' ' ')

    warning "${pending} pending security package update(s) detected."
    printf '%s\n' "$simulation" | grep -i 'security' |
        head -n 10 | sed 's/^/  /' || true

    record_finding "WARN" "KNOWNSTATE_SECURITY_UPDATES_PENDING" \
        "${pending} pending security package update(s): ${sample}" \
        "apt-get -s upgrade matched ${pending} security line(s)" ""
}

# ------------------------------------------------------------
# Privileged group & critical config drift
# ------------------------------------------------------------

check_security_drift() {
    section "Privileged Groups & Critical Config Drift"

    if ! command_exists python3; then
        info "python3 unavailable; skipping security drift check."
        return
    fi

    local drift_output
    if ! drift_output=$(python3 "$KNOWNSTATE_ROOT/lib/drift_engine.py" \
        security-drift 2>/dev/null); then
        warning "Security drift baseline engine failed."
        return
    fi

    if [[ -z "$drift_output" ]]; then
        info "No privileged groups or readable critical config files tracked."
        return
    fi

    local sev fid message evidence
    while IFS=$'\t' read -r sev fid message evidence; do
        [[ -z "$sev" ]] && continue
        record_finding "$sev" "$fid" "$message" "$evidence" ""
    done <<< "$drift_output"
}

# ------------------------------------------------------------
# World-writable files in sensitive system paths
# ------------------------------------------------------------

WORLD_WRITABLE_MAX_DEPTH=3
WORLD_WRITABLE_ROOTS=(/etc /usr/local/bin /usr/local/sbin)

world_writable_entries() {
    local root="$1"
    local max_depth="${2:-$WORLD_WRITABLE_MAX_DEPTH}"

    [[ -d "$root" ]] || return 0

    # Bounded, read-only scan: never cross filesystems (-xdev), keep the
    # walk shallow (-maxdepth), skip symlinks, and ignore sticky-bit
    # directories such as /tmp-style shared drop boxes.
    find "$root" -xdev -maxdepth "$max_depth" \
        -perm -0002 ! -type l \
        \( -type f -o \( -type d ! -perm -1000 \) \) \
        -print 2>/dev/null || true
}

check_world_writable_paths() {
    section "World-Writable Files in Sensitive Paths"

    local root entry path scanned=0 sample=""
    local -a matches=()

    for root in "${WORLD_WRITABLE_ROOTS[@]}"; do
        [[ -d "$root" ]] || continue
        (( scanned += 1 ))

        while IFS= read -r entry; do
            [[ -n "$entry" ]] && matches+=("$entry")
        done < <(world_writable_entries "$root")
    done

    if (( scanned == 0 )); then
        info "None of the sensitive system paths exist on this host."
        return
    fi

    if (( ${#matches[@]} == 0 )); then
        success "No world-writable files in sensitive system paths."
        record_finding "PASS" "KNOWNSTATE_SECURITY_WORLD_WRITABLE_OK" \
            "No world-writable files or non-sticky directories in sensitive paths" \
            "Scanned $scanned root(s) with -xdev -maxdepth $WORLD_WRITABLE_MAX_DEPTH" ""
        return
    fi

    warning "${#matches[@]} world-writable entry(ies) in sensitive system paths."
    for path in "${matches[@]:0:5}"; do
        printf '  %s\n' "$path"
        sample+="${sample:+, }$path"
    done

    record_finding "WARN" "KNOWNSTATE_SECURITY_WORLD_WRITABLE" \
        "${#matches[@]} world-writable entry(ies) under /etc or /usr/local/{bin,sbin}" \
        "$sample" ""
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

# Tests source this module to exercise helpers without a full audit run.
if [[ -n "${KNOWNSTATE_SECURITY_NO_AUTORUN:-}" ]]; then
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
            info "Usage: knownstate security [--full|--quiet] [--notify]"
            exit 0
            ;;
        *)
            error "Unexpected security arguments: $*"
            info "Usage: knownstate security [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

# Start findings only after flags validate so invalid usage leaks nothing.
init_findings "security"

run_security_audit() {
    banner
    check_uid_zero
    check_firewall
    check_apparmor
    check_tmp_permissions
    check_security_updates
    check_security_drift
    check_world_writable_paths
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_security_audit
    finalize_findings
else
    knownstate_report_module "security" "KNOWNSTATE SECURITY AUDIT" \
        run_security_audit "knownstate security --full"
fi
