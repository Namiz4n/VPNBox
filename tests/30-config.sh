#!/bin/bash
# tests/30-config.sh -- the generated server configs.
#
# The public address is deliberately an address this host does not have
# (203.0.113.9, TEST-NET-3): a config that only works because the public
# address happens to be local must fail here. Nothing may bind to it.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

SBX="$(sandbox)"
trap 'rm -rf -- "${SBX:?}"' EXIT
export VPNBOX_ETC_DIR="${SBX}/etc" VPNBOX_STATE_DIR="${SBX}/state"

PUBLIC_IP=203.0.113.9   # TEST-NET-3: never a local address.

# --- WireGuard -------------------------------------------------------------
run_bundle dist/wireguard.sh print-config --public-ip "$PUBLIC_IP" \
    >"${SBX}/wg0.conf" 2>"${SBX}/wg.err" \
    || true
:
if [[ -s "${SBX}/wg0.conf" ]]; then
    pass "WireGuard print-config produces output"
else
    fail "WireGuard print-config produced no output"
    cat "${SBX}/wg.err" >&2
fi

assert_contains '[Interface]' "${SBX}/wg0.conf" "wg0.conf has an [Interface] section"
assert_contains 'ListenPort = 51820' "${SBX}/wg0.conf" "wg0.conf listens on UDP/51820"
assert_contains 'Address = 10.66.66.1/24' "${SBX}/wg0.conf" "wg0.conf uses the documented subnet"
assert_contains 'MTU = 1420' "${SBX}/wg0.conf" "wg0.conf has the default MTU"
assert_lacks '203.0.113.9' "${SBX}/wg0.conf" "public address never appears in the server config"
assert_lacks 'ListenAddress' "${SBX}/wg0.conf" "server config has no bind address"
assert_lacks 'DNS' "${SBX}/wg0.conf" "server config has no DNS line (client-only)"
if grep -qE '^PrivateKey = [A-Za-z0-9+/]{43}=' "${SBX}/wg0.conf"; then
    pass "wg0.conf has a well-formed PrivateKey"
else
    fail "wg0.conf PrivateKey is malformed"
fi

# The console-only test hook must never be needed for a real config: the same
# output has to come from the defaults with no flags at all.
run_bundle dist/wireguard.sh print-config >"${SBX}/wg0-plain.conf" 2>/dev/null || true
assert_contains 'ListenPort = 51820' "${SBX}/wg0-plain.conf" \
    "wg print-config works with no flags (defaults)"

# wg-quick(8) strip needs the real tool; when it exists, use it.
if has wg && has wg-quick; then
    if wg-quick strip "${SBX}/wg0.conf" >"${SBX}/wg0.stripped" 2>"${SBX}/strip.err"; then
        pass "wg-quick strip accepted the generated config"
        # wg-quick(8) keeps Address in the stripped copy (it is applied by
        # wg-quick on up, stripped out by syncconf); what must appear is the
        # wg(8) key material and the listen port, and no wg-quick-only DNS.
        assert_contains 'PrivateKey' "${SBX}/wg0.stripped" \
            "strip output keeps the wg(8) key material"
        assert_contains 'ListenPort' "${SBX}/wg0.stripped" \
            "strip output keeps ListenPort"
        assert_lacks 'DNS' "${SBX}/wg0.stripped" \
            "strip output is wg(8) syntax (no wg-quick keys)"
    else
        fail "wg-quick strip rejected the generated config"
        cat "${SBX}/strip.err" >&2
    fi
else
    warn_skip "wg-quick not installed; real strip validation skipped"
fi

# --- OpenVPN ---------------------------------------------------------------
for which in udp tcp; do
    conf="${SBX}/ovpn-${which}.conf"
    run_bundle dist/openvpn.sh print-config "$which" >"$conf" 2>"${SBX}/ovpn.err" || true
    if [[ -s "$conf" ]]; then
        pass "OpenVPN print-config $which produces output"
    else
        fail "OpenVPN print-config $which produced no output"
        cat "${SBX}/ovpn.err" >&2
    fi
done

assert_contains 'proto udp'   "${SBX}/ovpn-udp.conf" "UDP instance uses proto udp"
assert_contains 'port 1194'   "${SBX}/ovpn-udp.conf" "UDP instance port 1194"
assert_contains 'server 10.8.0.0 255.255.255.0' "${SBX}/ovpn-udp.conf" \
    "UDP instance subnet 10.8.0.0/24"
assert_contains 'proto tcp'   "${SBX}/ovpn-tcp.conf" "TCP instance uses proto tcp"
assert_contains 'port 8443'   "${SBX}/ovpn-tcp.conf" "TCP instance port 8443"
assert_contains 'server 10.8.1.0 255.255.255.0' "${SBX}/ovpn-tcp.conf" \
    "TCP instance subnet 10.8.1.0/24"
assert_contains 'topology subnet' "${SBX}/ovpn-udp.conf" "topology subnet"
assert_contains 'dh none' "${SBX}/ovpn-udp.conf" "EC keys: dh none"
assert_contains 'tls-crypt' "${SBX}/ovpn-udp.conf" "tls-crypt enabled"
assert_contains 'crl-verify' "${SBX}/ovpn-udp.conf" "CRL checking enabled"
assert_contains 'tls-version-min 1.2' "${SBX}/ovpn-udp.conf" "TLS 1.0/1.1 refused"
assert_contains 'data-ciphers AES-256-GCM:AES-128-GCM' "${SBX}/ovpn-udp.conf" \
    "AEAD data ciphers"
assert_lacks '203.0.113.9' "${SBX}/ovpn-udp.conf" "public address never in the server config"
assert_lacks 'nobody' "${SBX}/ovpn-udp.conf" "no user/group switch (the package drops privileges)"

# --- the client profile ----------------------------------------------------
# Build a throwaway PKI and a client profile from it, then check the profile
# carries both remotes over the public address and inline material.
if has openssl; then
    pki="${SBX}/pki"
    mkdir -p "$pki/clients"
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' \
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -nodes -days 1 -keyout "$pki/ca.key" -out "$pki/ca.crt" \
            -subj "/CN=test CA" >/dev/null 2>&1
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' \
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -nodes -days 1 -keyout "$pki/clients/client.key" \
            -out "$pki/clients/client.csr" -subj "/CN=client" >/dev/null 2>&1
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' \
        openssl x509 -req -in "$pki/clients/client.csr" -days 1 \
            -CA "$pki/ca.crt" -CAkey "$pki/ca.key" -CAcreateserial \
            -out "$pki/clients/client.crt" >/dev/null 2>&1
    printf -- '-----BEGIN OpenVPN Static key V1-----\n00\n-----END OpenVPN Static key V1-----\n' \
        >"$pki/tls-crypt.key"

    ovpn_profile() {
        VPNBOX_TEST_NO_DISPATCH=1 VPNBOX_TEST_ROOT=1 \
        VPNBOX_ETC_DIR="$VPNBOX_ETC_DIR" VPNBOX_STATE_DIR="$VPNBOX_STATE_DIR" \
        VPNBOX_OVPN_PKI="$pki" \
        VPNBOX_OVPN_TLS_DIR="$pki" \
        VPNBOX_DOMAIN="" \
            bash -c '. "'"$ROOT"'/dist/openvpn.sh";
                     PUBLIC_ADDRESS="'"$PUBLIC_IP"'";
                     ovpn_tls_crypt() { printf "%s/tls-crypt.key" "'"$pki"'"; }
                     ovpn_render_client client both'
    }
    ovpn_profile >"${SBX}/client.ovpn" 2>"${SBX}/profile.err" || true
    if [[ -s "${SBX}/client.ovpn" ]]; then
        pass "client profile renders"
        assert_contains "remote ${PUBLIC_IP} 1194 udp" "${SBX}/client.ovpn" \
            "profile: UDP remote first"
        assert_contains "remote ${PUBLIC_IP} 8443 tcp" "${SBX}/client.ovpn" \
            "profile: TCP fallback remote"
        # UDP must come before TCP: fallback order is what makes it a fallback.
        udp_line="$(grep -n "remote ${PUBLIC_IP} 1194 udp" "${SBX}/client.ovpn" | cut -d: -f1)"
        tcp_line="$(grep -n "remote ${PUBLIC_IP} 8443 tcp" "${SBX}/client.ovpn" | cut -d: -f1)"
        if [[ -n "$udp_line" && -n "$tcp_line" ]] && ((udp_line < tcp_line)); then
            pass "profile: UDP remote precedes the TCP fallback"
        else
            fail "profile: remote order is wrong"
        fi
        assert_contains '<ca>'        "${SBX}/client.ovpn" "profile: inline <ca>"
        assert_contains '<cert>'      "${SBX}/client.ovpn" "profile: inline <cert>"
        assert_contains '<key>'       "${SBX}/client.ovpn" "profile: inline <key>"
        assert_contains '<tls-crypt>' "${SBX}/client.ovpn" "profile: inline <tls-crypt>"
        assert_contains 'remote-cert-tls server' "${SBX}/client.ovpn" \
            "profile: server certificate required"
        assert_lacks '10.8.0.0' "${SBX}/client.ovpn" \
            "profile: no server subnet baked in (wrong for the TCP instance)"
    else
        fail "client profile did not render"
        cat "${SBX}/profile.err" >&2
    fi
else
    warn_skip "openssl not installed; client-profile rendering skipped"
fi

summary
