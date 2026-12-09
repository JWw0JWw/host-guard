#!/usr/bin/env bash

# ============================================================
# KNOWNSTATE - Network Health & Configuration Audit Module
# File: modules/network/network_audit.sh
# Version: 0.7.0
# Read-only analysis of gateway routing, DNS, and link errors
# ============================================================

set -o nounset
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KNOWNSTATE_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

source "$KNOWNSTATE_ROOT/lib/common.sh"

KNOWNSTATE_CONFIG="$KNOWNSTATE_ROOT/config/settings.conf"
knownstate_source_settings "$KNOWNSTATE_CONFIG"

# Tests source this module to exercise helpers without a full audit run.
if [[ -n "${KNOWNSTATE_NETWORK_NO_AUTORUN:-}" ]]; then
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
            info "Usage: knownstate network [--full|--quiet] [--notify]"
            exit 0
            ;;
        *)
            error "Unexpected network arguments: $*"
            info "Usage: knownstate network [--full|--quiet] [--notify]"
            exit 2
            ;;
    esac
    shift
done

# Start findings only after flags validate so invalid usage leaks nothing.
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
            record_finding "PASS" "KNOWNSTATE_NET_GATEWAY_OK" \
                "Default network gateway is configured ($default_route)" "" ""
        else
            warning "No default IPv4 network gateway route is configured."
            record_finding "WARN" "KNOWNSTATE_NET_GATEWAY_MISSING" \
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
        record_finding "PASS" "KNOWNSTATE_NET_DNS_OK" \
            "System DNS resolver is configured and responsive" "" ""
    else
        warning "DNS resolver missing nameservers or failed lookup test."
        record_finding "WARN" "KNOWNSTATE_NET_DNS_FAILED" \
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
        record_finding "PASS" "KNOWNSTATE_NET_IFACE_ERRORS_NONE" \
            "Network interfaces show zero TX/RX error counters" "" ""
    else
        warning "Network interface packet errors detected: ${error_summary}"
        record_finding "WARN" "KNOWNSTATE_NET_IFACE_ERRORS" \
            "Network interface packet errors detected (${total_errors} total)" \
            "$error_summary" ""
    fi
}

# ------------------------------------------------------------
# Listening socket exposure
# ------------------------------------------------------------

port_is_allowed() {
    local port="$1"
    local list="${2:-}"
    local entry

    [[ -z "$port" || -z "$list" ]] && return 1

    # Accept comma-, semicolon-, space- and tab-separated lists without
    # touching IFS: normalise every separator to a newline and compare whole
    # entries one at a time.
    list="${list//[;,]/$'\n'}"
    list="${list//[[:space:]]/$'\n'}"

    while IFS= read -r entry; do
        [[ "$entry" == "$port" ]] && return 0
    done <<< "$list"

    return 1
}

check_listening_exposure() {
    section "Listening Socket Exposure"

    if ! command_exists ss; then
        info "ss utility not available; skipping exposure check."
        return
    fi

    local sockets
    sockets=$(ss -tulnp 2>/dev/null || true)

    if [[ -z "$sockets" ]]; then
        warning "Could not enumerate listening sockets."
        return
    fi

    local allowed="${ALLOWED_EXTERNAL_PORTS:-}"
    local -a exposed=()
    declare -A seen=()
    local netid state recv send local_addr peer proc_name rest
    local addr port key program

    while read -r netid state recv send local_addr peer proc_name rest; do
        [[ "$netid" == "Netid" ]] && continue
        [[ -z "$netid" || -z "$local_addr" ]] && continue
        [[ "$state" == "LISTEN" || "$state" == "UNCONN" ]] || continue

        addr="${local_addr%:*}"
        port="${local_addr##*:}"
        addr="${addr%%%*}"   # strip the interface scope (127.0.0.53%lo)
        addr="${addr#[}"     # [::1] -> ::1]
        addr="${addr%]}"     # ::1] -> ::1

        # Localhost-only and multicast listeners are not remotely exposed.
        case "$addr" in
            127.*|::1|localhost)
                continue
                ;;
            224.*|239.*|ff*)
                # Multicast (mDNS/SSDP) does not accept unicast connections.
                continue
                ;;
        esac

        # One finding per protocol/port even when bound to multiple addresses.
        key="${netid}/${port}"
        [[ -n "${seen[$key]:-}" ]] && continue
        seen[$key]=1

        if port_is_allowed "$port" "$allowed"; then
            info "Allowed external listener: ${netid}/${port} (${addr})"
            continue
        fi

        program="unknown process"
        if [[ "$proc_name" == *'users:(('* ]]; then
            program=$(printf '%s\n' "$proc_name" |
                sed -E 's/.*users:\(\("([^"]+)".*/\1/')
        fi

        exposed+=("${netid}/${port} (${addr}) [${program}]")
    done <<< "$sockets"

    if (( ${#exposed[@]} == 0 )); then
        success "No unexpected externally bound TCP/UDP listeners detected."
        record_finding "PASS" "KNOWNSTATE_NET_NO_EXPOSED_PORTS" \
            "No unexpected externally bound TCP/UDP listeners detected" \
            "ALLOWED_EXTERNAL_PORTS=${allowed}" ""
    else
        local entry
        for entry in "${exposed[@]}"; do
            warning "Unexpected externally bound listener: ${entry}"
            record_finding "WARN" "KNOWNSTATE_NET_EXPOSED_PORT" \
                "Externally bound TCP/UDP listener: ${entry}" \
                "ss -tulnp listed ${entry}" ""
        done
    fi
}

# ------------------------------------------------------------
# Main execution
# ------------------------------------------------------------

run_network_audit() {
    banner
    check_gateway_and_interfaces
    check_dns_resolution
    check_interface_errors
    check_listening_exposure
}

if [[ "${KNOWNSTATE_OVERVIEW_MODE:-0}" == "1" ]]; then
    # overview.sh composes the master report; keep this capture unchanged.
    run_network_audit
    finalize_findings
else
    knownstate_report_module "network" "KNOWNSTATE NETWORK AUDIT" \
        run_network_audit "knownstate network --full"
fi
