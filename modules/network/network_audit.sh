#!/usr/bin/env bash

# ============================================================
# SYSMAINT - Network Health & Configuration Audit Module
# File: modules/network/network_audit.sh
# Version: 0.5.0
# Read-only analysis of gateway routing, DNS, and link errors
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

init_findings "network"

# ------------------------------------------------------------
# Interface overview & default gateway route
# ------------------------------------------------------------

check_gateway_and_interfaces() {
    section "Network Interfaces & Default Gateway"

    if command_exists ip; then
        ip -brief addr 2>/dev/null | sed 's/^/  /'
        printf '\n'

        local default_route
        default_route=$(ip route show default 2>/dev/null | head -n 1 || true)

        if [[ -n "$default_route" ]]; then
            success "Default gateway route active: $default_route"
            record_finding "PASS" "SYSMAINT_NET_GATEWAY_OK" \
                "Default network gateway is configured ($default_route)" "" ""
        else
            warning "No default IPv4 network gateway route is configured."
            record_finding "WARN" "SYSMAINT_NET_GATEWAY_MISSING" \
                "No default network gateway route configured" \
                "ip route show default returned empty" ""
        fi
    else
        info "ip utility unavailable; skipping routing check."
    fi
}

# ------------------------------------------------------------
# DNS resolver health
# ------------------------------------------------------------

check_dns_resolution() {
    section "DNS Resolver Configuration & Lookup"

    local has_nameserver=0
    if [[ -r /etc/resolv.conf ]] && grep -Eq '^[[:space:]]*nameserver[[:space:]]+' /etc/resolv.conf; then
        has_nameserver=1
    fi

    local dns_ok=0
    if (( has_nameserver == 1 )) && command_exists getent; then
        if getent hosts ubuntu.com >/dev/null 2>&1; then
            dns_ok=1
        fi
    fi

    if (( dns_ok == 1 )); then
        success "DNS resolver is configured and resolved ubuntu.com cleanly."
        record_finding "PASS" "SYSMAINT_NET_DNS_OK" \
            "System DNS resolver is configured and responsive" "" ""
    else
        warning "DNS resolver missing nameservers or failed lookup test."
        record_finding "WARN" "SYSMAINT_NET_DNS_FAILED" \
            "DNS resolver configuration missing or hostname lookup failed" \
            "Checked /etc/resolv.conf and getent hosts ubuntu.com" ""
    fi
}

# ------------------------------------------------------------
# Interface RX/TX error counters
# ------------------------------------------------------------

check_interface_errors() {
    section "Network Interface Error Counters"

    local total_errors=0
    local error_summary=""
    local iface_dir iface rx_err tx_err

    for iface_dir in /sys/class/net/*; do
        [[ -d "$iface_dir" ]] || continue
        iface=$(basename "$iface_dir")
        [[ "$iface" == "lo" ]] && continue

        rx_err=$(cat "$iface_dir/statistics/rx_errors" 2>/dev/null || echo 0)
        tx_err=$(cat "$iface_dir/statistics/tx_errors" 2>/dev/null || echo 0)
        rx_err="${rx_err:-0}"
        tx_err="${tx_err:-0}"

        info "Interface ${iface}: rx_errors=${rx_err}, tx_errors=${tx_err}"

        if (( rx_err > 0 || tx_err > 0 )); then
            ((total_errors += rx_err + tx_err))
            error_summary+="${iface}(rx=${rx_err},tx=${tx_err}) "
        fi
    done

    if (( total_errors == 0 )); then
        success "All network interfaces report zero RX/TX packet errors."
        record_finding "PASS" "SYSMAINT_NET_IFACE_ERRORS_NONE" \
            "Network interfaces show zero TX/RX error counters" "" ""
    else
        warning "Network interface packet errors detected: ${error_summary}"
        record_finding "WARN" "SYSMAINT_NET_IFACE_ERRORS" \
            "Network interface packet errors detected (${total_errors} total)" \
            "$error_summary" ""
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

banner
check_gateway_and_interfaces
check_dns_resolution
check_interface_errors

finalize_findings
