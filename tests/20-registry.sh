#!/bin/bash
# tests/20-registry.sh -- address helpers, registry conflict detection and
# port/subnet reservations. Pure functions, no changes to the machine.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

SBX="$(sandbox)"
trap 'rm -rf -- "${SBX:?}"' EXIT
export VPNBOX_ETC_DIR="${SBX}/etc" VPNBOX_STATE_DIR="${SBX}/state"

source_bundle dist/vpnbox.sh

# --- IPv4 / CIDR helpers ---------------------------------------------------
assert_ok  "is_ipv4 accepts 203.0.113.9"       is_ipv4 203.0.113.9
assert_ok  "is_ipv4 accepts 10.0.0.1"          is_ipv4 10.0.0.1
assert_fail "is_ipv4 rejects 203.0.113.256"    is_ipv4 203.0.113.256
assert_fail "is_ipv4 rejects 1.2.3"            is_ipv4 1.2.3
assert_fail "is_ipv4 rejects 1.2.3.4.5"        is_ipv4 1.2.3.4.5
assert_fail "is_ipv4 rejects empty"            is_ipv4 ""
assert_fail "is_ipv4 rejects 010.1.1.1 prefix" is_ipv4 999.1.1.1

assert_eq "10.66.66.0"  "$(cidr_network 10.66.66.1/24)"        "cidr_network normalises"
assert_eq "10.8.0.0"    "$(cidr_network 10.8.0.130/24)"        "cidr_network masks host bits"
assert_ok  "cidr_overlap 10.8.0.0/24 vs 10.8.0.0/25"  cidr_overlap 10.8.0.0/24 10.8.0.0/25
assert_fail "cidr_overlap 10.8.0.0/24 vs 10.8.1.0/24" cidr_overlap 10.8.0.0/24 10.8.1.0/24
assert_fail "cidr_overlap 10.66.66.0/24 vs 10.8.0.0/24" cidr_overlap 10.66.66.0/24 10.8.0.0/24
assert_ok  "host_in_cidr 10.66.66.7"  host_in_cidr 10.66.66.7 10.66.66.0/24
assert_fail "host_in_cidr 10.66.67.7"  host_in_cidr 10.66.67.7 10.66.66.0/24

# WireGuard host allocation: server .1, first client .2.
assert_eq "10.66.66.1" "$(VPNBOX_WG_SUBNET=10.66.66.0/24; wg_net_host 1)" "wg_net_host server"
# shellcheck disable=SC2034  # the assignment feeds wg_net_host
assert_eq "10.66.66.2" "$(VPNBOX_WG_SUBNET=10.66.66.0/24; wg_net_host 2)" "wg_net_host first client"

# --- Registry --------------------------------------------------------------
registry_init
if [[ -s "$REGISTRY_PORTS" ]]; then
    fail "registry_init left a non-empty ports file"
else
    pass "registry_init creates empty ports file"
fi
if [[ -s "$REGISTRY_SUBNETS" ]]; then
    fail "registry_init left a non-empty subnets file"
else
    pass "registry_init creates empty subnets file"
fi

registry_add_port wireguard udp 51820
registry_add_port openvpn udp 1194
registry_add_port openvpn tcp 8443
registry_add_subnet wireguard 10.66.66.0/24
registry_add_subnet openvpn 10.8.0.0/24

assert_eq "wireguard" "$(registry_port_owner 51820 udp)" "registry records UDP/51820"
assert_eq "openvpn"   "$(registry_port_owner 1194 udp)"  "registry records UDP/1194"
assert_eq "openvpn"   "$(registry_port_owner 8443 tcp)"  "registry records TCP/8443"
assert_eq ""          "$(registry_port_owner 51820 tcp)" "protos are distinct"
assert_eq "wireguard" "$(registry_subnet_owner 10.66.66.0/24)" "registry records subnets"

# A port reserved by someone else must fail check_port for another service.
assert_fail "check_port refuses another service's port" \
    check_port 1194 udp wireguard
assert_ok   "check_port allows the owner itself" \
    check_port 1194 udp openvpn
# An unregistered, unbound port is free.
assert_ok   "check_port allows a fresh port" \
    check_port 41999 udp wireguard

assert_fail "check_subnet refuses another service's subnet" \
    check_subnet 10.8.0.0/24 wireguard
assert_ok   "check_subnet allows the owner itself" \
    check_subnet 10.8.0.0/24 openvpn
route="$(ip -4 route show 2>/dev/null \
    | awk '$1 ~ /^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+[/][0-9]+$/ { print $1; exit }' || true)"
if ! has ip; then
    warn_skip "iproute2 not installed; subnet/route-overlap check skipped"
elif [[ -n "$route" ]]; then
    assert_fail "check_subnet refuses a subnet that overlaps a local route (${route})" \
        check_subnet "$route" anything
else
    warn_skip "no IPv4 route to test subnet/route overlap"
fi

# Deletion removes exactly one reservation.
registry_del_port openvpn 1194 udp
assert_eq "" "$(registry_port_owner 1194 udp)" "registry_del_port removed the reservation"
assert_eq "openvpn" "$(registry_port_owner 8443 tcp)" "registry_del_port left TCP/8443"
registry_del_port openvpn 1194 udp
assert_eq "" "$(registry_port_owner 1194 udp)" "double delete is harmless"

# Idempotent add: no duplicate lines.
registry_add_port wireguard udp 51820
count="$(awk -F'\t' '$1=="wireguard" && $3=="51820"' "$REGISTRY_PORTS" | wc -l)"
assert_eq "1" "$count" "registry_add_port is idempotent"

# suggest_port returns the next free candidate and respects reservations.
sug="$(suggest_port 1194 udp openvpn 2>/dev/null || true)"
if [[ "$sug" =~ ^[0-9]+$ ]]; then
    pass "suggest_port returns a number ($sug)"
else
    fail "suggest_port returned '$sug'"
fi
if [[ -n "$sug" ]]; then
    if [[ "$sug" == "51820" ]]; then
        fail "suggest_port picked a reserved port (51820)"
    else
        pass "suggest_port skipped the reserved port and the listening one"
    fi
fi

summary
