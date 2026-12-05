#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Security Baseline Audit Module
# File: modules/security/security_audit.sh
# Version: 0.5.0
# Read-only host security posture baseline checks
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

init_findings "security"

# ------------------------------------------------------------
# UID 0 account check
# ------------------------------------------------------------

check_uid_zero() {
    section "Superuser (UID 0) Accounts"

    local -a uid0_users=()
    mapfile -t uid0_users < <(awk -F: '$3 == 0 {print $1}' /etc/passwd 2>/dev/null)

    if (( ${#uid0_users[@]} == 1 )) && [[ "${uid0_users}" == "root" ]]; then
        success "Only 'root' holds UID 0 privileges."
        record_finding "PASS" "SYSMAINT_SECURITY_UID0_OK" \
            "Only root holds UID 0 privileges" "" ""
    else
        critical "Unexpected UID 0 accounts detected: ${uid0_users[*]:-none}"
        record_finding "CRITICAL" "SYSMAINT_SECURITY_UID0_EXTRA" \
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
        record_finding "WARN" "SYSMAINT_FIREWALL_INACTIVE" \
            "UFW firewall utility is not installed" "" ""
        return
    fi

    local ufw_state=""
    if ufw_state=$(ufw status 2>/dev/null | head -n 1); then
        if [[ "$ufw_state" == *"Status: active"* ]]; then
            success "UFW firewall is active."
            record_finding "PASS" "SYSMAINT_FIREWALL_ACTIVE" \
                "UFW host firewall is active" "" ""
            return
        elif [[ "$ufw_state" == *"Status: inactive"* ]]; then
            warning "UFW firewall is inactive."
            record_finding "WARN" "SYSMAINT_FIREWALL_INACTIVE" \
                "UFW host firewall is inactive" "$ufw_state" ""
            return
        fi
    fi

    if [[ -f /etc/ufw/ufw.conf ]] && grep -q '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null; then
        success "UFW firewall is enabled in /etc/ufw/ufw.conf."
        record_finding "PASS" "SYSMAINT_FIREWALL_ACTIVE" \
            "UFW host firewall is enabled in /etc/ufw/ufw.conf" "" ""
    else
        warning "UFW firewall appears disabled or requires sudo to inspect."
        record_finding "WARN" "SYSMAINT_FIREWALL_INACTIVE" \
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
        record_finding "PASS" "SYSMAINT_APPARMOR_ACTIVE" \
            "AppArmor kernel module is enabled" "" ""
    else
        warning "AppArmor is disabled or unavailable."
        record_finding "WARN" "SYSMAINT_APPARMOR_DISABLED" \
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
        record_finding "PASS" "SYSMAINT_TMP_PERMS_OK" \
            "/tmp and /var/tmp match 1777 root:root permissions" "" ""
    else
        record_finding "WARN" "SYSMAINT_TMP_PERMS_WARN" \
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
        record_finding "PASS" "SYSMAINT_SECURITY_UPDATES_NONE" \
            "No pending security package updates found" \
            "apt-get -s upgrade listed no package changes" ""
        return
    fi

    local pending
    pending=$(printf '%s\n' "$simulation" | grep -ci 'security' || true)
    pending="${pending:-0}"

    if (( pending == 0 )); then
        success "No security-pocket package updates are pending."
        record_finding "PASS" "SYSMAINT_SECURITY_UPDATES_NONE" \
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

    record_finding "WARN" "SYSMAINT_SECURITY_UPDATES_PENDING" \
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
    if ! drift_output=$(python3 "$SYSMAINT_ROOT/lib/drift_engine.py" \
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
# Main execution
# ------------------------------------------------------------

banner
check_uid_zero
check_firewall
check_apparmor
check_tmp_permissions
check_security_updates
check_security_drift

finalize_findings
