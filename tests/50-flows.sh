#!/bin/bash
# tests/50-flows.sh -- the command-line contract and the guided flows.
#
# VPNBOX_TEST_STOP_BEFORE_CHANGES=1 runs a guided install up to (and not
# including) its first system change, so every prompt and the whole plan
# are exercised without touching the machine.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

SBX="$(sandbox)"
trap 'rm -rf -- "${SBX:?}"' EXIT
export SBX

flow() {
    VPNBOX_TEST_STOP_BEFORE_CHANGES=1 run_bundle "$@"
}

# --- usage -----------------------------------------------------------------
for b in dist/vpnbox.sh dist/wireguard.sh dist/openvpn.sh; do
    if flow "$b" --help >"${SBX}/help.txt" 2>&1; then
        pass "$(basename "$b") --help exits 0"
    else
        fail "$(basename "$b") --help failed"
    fi
    assert_contains 'Usage:' "${SBX}/help.txt" "$(basename "$b") --help prints usage"
done
assert_contains 'add-client' "${SBX}/help.txt" "usage lists the subcommands"
flow dist/vpnbox.sh --help >"${SBX}/menu-help.txt" 2>&1 || true
assert_contains 'all --auto --protocols' "${SBX}/menu-help.txt" \
    "vpnbox.sh usage documents the all command"

# No args and no --help: guided install (not installed), but stop before the
# first change. A pipeline/EOF stdin means the non-tty branch.
if flow dist/wireguard.sh --auto --public-ip 203.0.113.9 </dev/null >"${SBX}/wg-flow.txt" 2>&1; then
    pass "wireguard install flow reaches the stop hook"
else
    fail "wireguard install flow failed"
    tail -20 "${SBX}/wg-flow.txt" >&2
fi
assert_contains 'VPNBOX_TEST_STOP_BEFORE_CHANGES' "${SBX}/wg-flow.txt" \
    "stop hook reports itself"
assert_contains 'UDP/51820' "${SBX}/wg-flow.txt" "plan shows the port"
assert_contains '10.66.66.0/24' "${SBX}/wg-flow.txt" "plan shows the subnet"

if flow dist/openvpn.sh --auto --public-ip 203.0.113.9 </dev/null >"${SBX}/ovpn-flow.txt" 2>&1; then
    pass "openvpn install flow reaches the stop hook"
else
    fail "openvpn install flow failed"
    tail -20 "${SBX}/ovpn-flow.txt" >&2
fi
assert_contains 'UDP instance' "${SBX}/ovpn-flow.txt" "openvpn plan shows the UDP instance"
assert_contains 'TCP instance' "${SBX}/ovpn-flow.txt" "openvpn plan shows the TCP instance"
assert_contains '10.8.0.0/24' "${SBX}/ovpn-flow.txt" "openvpn plan shows the subnets"

# --- vpnbox.sh all --auto --------------------------------------------------
if flow dist/vpnbox.sh all --auto --protocols wireguard,openvpn \
        --public-ip 203.0.113.9 </dev/null >"${SBX}/all.txt" 2>&1; then
    pass "vpnbox.sh all --auto --protocols wireguard,openvpn runs to the stop hook"
else
    fail "vpnbox.sh all --auto failed"
    tail -30 "${SBX}/all.txt" >&2
fi
assert_contains '=== WireGuard ===' "${SBX}/all.txt" "all: WireGuard section"
# The stop hook ends the run at the first module's first change, so the
# second module must not have started: that is the required "stop cleanly".
if grep -q '=== OpenVPN ===' "${SBX}/all.txt"; then
    fail "all: continued into the next module after the first stopped"
else
    pass "all: stops the run at the first module's stop point"
fi
# Order follows --protocols: with OpenVPN first, it is the one that runs.
if flow dist/vpnbox.sh all --auto --protocols openvpn,wireguard         --public-ip 203.0.113.9 </dev/null >"${SBX}/all2.txt" 2>&1; then
    pass "all --protocols openvpn,wireguard runs"
else
    fail "all with a reordered protocol list failed"
fi
assert_contains '=== OpenVPN ===' "${SBX}/all2.txt" "all: honours the given order (OpenVPN first)"
if grep -q '=== WireGuard ===' "${SBX}/all2.txt"; then
    fail "all: WireGuard ran despite being second"
else
    pass "all: second protocol did not start early"
fi

# An unknown protocol must be refused, not guessed.
if flow dist/vpnbox.sh all --auto --protocols wireguard,bogus \
        --public-ip 203.0.113.9 </dev/null >"${SBX}/bad.txt" 2>&1; then
    fail "all: unknown protocol was accepted"
else
    pass "all: unknown protocol refused"
fi
assert_contains 'Unknown protocol' "${SBX}/bad.txt" "all: names the unknown protocol"

# all --auto without --protocols must refuse clearly.
if flow dist/vpnbox.sh all --auto --public-ip 203.0.113.9 </dev/null >"${SBX}/nop.txt" 2>&1; then
    fail "all: missing --protocols was accepted"
else
    pass "all: missing --protocols refused"
fi

# --- public address rules --------------------------------------------------
# A non-local public address is fine (1:1 NAT case) and must not be bound.
flow dist/wireguard.sh print-config --public-ip 203.0.113.9 >"${SBX}/wg-pub.conf" 2>&1 || true
assert_lacks '203.0.113.9' "${SBX}/wg-pub.conf" "print-config never binds the public IP"

# An invalid override is refused at parse time, for any subcommand.
if flow dist/wireguard.sh print-config --public-ip 999.1.2.3 >"${SBX}/badip.txt" 2>&1; then
    fail "invalid --public-ip was accepted"
else
    pass "invalid --public-ip refused"
fi
assert_contains 'not a valid IPv4' "${SBX}/badip.txt" "the refusal names the problem"

# --- subcommand dispatch ---------------------------------------------------
# list-clients with nothing installed prints advice and exits 0.
if run_bundle dist/wireguard.sh list-clients >"${SBX}/list.txt" 2>&1; then
    pass "list-clients on a bare system exits 0"
else
    fail "list-clients on a bare system failed"
fi
assert_contains 'No WireGuard clients' "${SBX}/list.txt" "list-clients explains the empty state"

# An unknown subcommand fails with a hint.
if run_bundle dist/wireguard.sh frobnicate >"${SBX}/unknown.txt" 2>&1; then
    fail "unknown subcommand was accepted"
else
    pass "unknown subcommand refused"
fi

summary
