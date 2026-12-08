#!/bin/bash
# tests/40-nat.sh -- the shared NAT / forwarding mechanism.
#
# Runs the generated nat-apply.sh for real when iptables and root are
# available, so the rules are exercised, not just written. The rules file,
# unit and sysctl drop-in are all redirected into a sandbox; nothing outside
# it changes. Also checks that no public address ever reaches the rules.
set -uo pipefail
exec >&2   # the NAT scripts write iptables chatter to stdout; keep ours visible
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

SBX="$(sandbox)"
trap 'rm -rf -- "${SBX:?}"' EXIT
export VPNBOX_ETC_DIR="${SBX}/etc" VPNBOX_STATE_DIR="${SBX}/state"

trap 'nat_teardown >/dev/null 2>&1 || true; rm -rf -- "${SBX:?}"' EXIT
if ! has iptables; then
    warn_skip "iptables not installed; NAT rule application skipped"
    summary
fi
if [[ "$(id -u)" -ne 0 ]]; then
    warn_skip "not root; applying NAT rules needs CAP_NET_ADMIN, test skipped"
    summary
fi
# Refuse to touch a machine that already has our rules: this test builds and
# tears down its own chains.
if iptables -t nat -S 2>/dev/null | grep -q 'VPNBOX-NAT'; then
    warn_skip "VPNBOX-NAT chain already exists on this host; refusing to interfere"
    summary
fi
if ! has ip; then
    warn_skip "iproute2 not installed; default-route interface unknown"
    summary
fi

source_bundle dist/vpnbox.sh

# Redirect the unit/sysctl paths so the test never writes to /etc.
NAT_UNIT_FILE="${SBX}/vpnbox-nat.service"
SYSCTL_FILE="${SBX}/90-vpnbox.conf"

iface="$(nat_iface || true)"
if [[ -z "$iface" ]]; then
    warn_skip "no default-route interface; NAT test cannot run"
    summary
fi

# nat_teardown covers the unit/sysctl paths above; the sandbox goes with it.
trap 'nat_teardown >/dev/null 2>&1 || true; rm -rf -- "${SBX:?}"' EXIT
# --- add a subnet ----------------------------------------------------------
nat_add 10.99.0.0/24
rc=$?
if ((rc == 0)); then
    pass "nat_add succeeded"
else
    fail "nat_add failed (rc=$rc)"
fi
assert_contains "10.99.0.0/24" "$NAT_RULES_FILE" "rules file records the subnet"
assert_contains "$iface" "$NAT_RULES_FILE" "rules file records the default interface"
if [[ -f "$NAT_UNIT_FILE" ]]; then pass "systemd oneshot unit written"; else fail "no systemd unit"; fi
if [[ -f "$SYSCTL_FILE" ]] && grep -q '^net.ipv4.ip_forward = 1' "$SYSCTL_FILE"; then
    pass "ip_forward persisted in a sysctl drop-in"
else
    fail "sysctl drop-in missing or wrong"
fi

# --- the live rules --------------------------------------------------------
if iptables -t nat -S VPNBOX-NAT 2>/dev/null | grep -q '10.99.0.0/24'; then
    pass "MASQUERADE rule for 10.99.0.0/24 is live"
    if iptables -t nat -S VPNBOX-NAT 2>/dev/null \
        | grep '10.99.0.0/24' | grep -q -- "-o ${iface}"; then
        pass "MASQUERADE is bound to the default-route interface (${iface})"
    else
        fail "MASQUERADE not bound to ${iface}"
    fi
else
    fail "MASQUERADE rule for 10.99.0.0/24 missing"
fi
if iptables -t mangle -S VPNBOX-MSS 2>/dev/null | grep -q 'TCPMSS'; then
    pass "TCP MSS clamping rule present"
else
    fail "TCP MSS clamping missing"
fi
if iptables -t filter -S VPNBOX-FWD 2>/dev/null | grep -q '10.99.0.0/24'; then
    pass "forwarding accept rules present"
else
    fail "forwarding accept rules missing"
fi

# --- the public address must never leak into NAT ---------------------------
# 203.0.113.9 is TEST-NET-3, never local. It belongs in client profiles only.
if iptables -t nat -S VPNBOX-NAT 2>/dev/null | grep -q '203\.0\.113\.9'; then
    fail "public address found in NAT rules"
else
    pass "public address never appears in NAT rules"
fi

# --- idempotent re-apply ---------------------------------------------------
before="$(iptables -t nat -S VPNBOX-NAT 2>/dev/null | sort)"
nat_add 10.99.0.0/24 >/dev/null 2>&1 || true
after="$(iptables -t nat -S VPNBOX-NAT 2>/dev/null | sort)"
assert_eq "$before" "$after" "re-applying the same subnet changes nothing"
n="$(grep -c '^10\.99\.0\.0/24' "$NAT_RULES_FILE" || true)"
assert_eq "1" "$n" "rules file has no duplicate line"

# --- a second subnet, then removal ----------------------------------------
nat_add 10.99.1.0/24
assert_contains "10.99.1.0/24" "$NAT_RULES_FILE" "second subnet recorded"
# Both reservations exist at this point; only the delete below removes the
# first one.
nat_del 10.99.0.0/24 || true
assert_lacks "10.99.0.0/24" "$NAT_RULES_FILE" "nat_del removed the first subnet"
assert_contains "10.99.1.0/24" "$NAT_RULES_FILE" "the second subnet's reservation stays"
# The live chain is rebuilt from the file on every apply; assert the file
# drives it (the first subnet's live rule was checked above). The chain is
# written to a file because assert_contains greps a file, not a string.
iptables -t nat -S VPNBOX-NAT >"${SBX}/live.txt" 2>/dev/null || true
assert_contains "10.99.1.0/24" "${SBX}/live.txt" \
    "the live chain matches the remaining reservation"
assert_lacks "10.99.0.0/24" "${SBX}/live.txt" "the removed subnet is gone from the live chain"

# --- teardown --------------------------------------------------------------
nat_del 10.99.1.0/24 || true
if iptables -t nat -S VPNBOX-NAT >/dev/null 2>&1; then
    fail "VPNBOX-NAT chain still exists after the last subnet was removed"
else
    pass "teardown removed our chains"
fi
if [[ -e "$NAT_UNIT_FILE" ]]; then fail "unit file survived teardown"; else pass "unit file removed"; fi

summary
