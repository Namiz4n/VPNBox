#!/bin/bash
# tests/70-runtime.sh -- real handshakes, not just parsing.
#
# WireGuard: server config from the module comes up with wg-quick(8) inside
# a network namespace, the module's client profile comes up in a second
# namespace, both sides handshake and ping each other over the tunnel.
#
# OpenVPN: the module's PKI and the module's two server configs start with
# the distro openvpn binary and must reach "Initialization Sequence
# Completed"; the module's .ovpn profile must then connect to the UDP
# instance and reach the same line.
#
# Needs root, NET_ADMIN, /dev/net/tun and the real packages (CI's privileged
# container, or a throwaway VPS). Everything lives in network namespaces and
# is torn down on exit.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

need() {
    local c
    for c in "$@"; do
        if ! has "$c"; then
            warn_skip "missing '$c' (install wireguard-tools iproute2 openvpn openssl curl); skipped"
            summary
        fi
    done
}

[[ "$(id -u)" -eq 0 ]] || { warn_skip "runtime test needs root; skipped"; summary; }
need ip wg wg-quick openvpn openssl
[[ -e /dev/net/tun ]] || { warn_skip "/dev/net/tun is missing (needs --device /dev/net/tun); skipped"; summary; }

ip netns add vpnbxsrv 2>/dev/null || { warn_skip "cannot create netns (needs NET_ADMIN); skipped"; summary; }
ip netns add vpnbxcli 2>/dev/null || { warn_skip "cannot create a second netns; skipped"; summary; }

# wg-quick(8) refuses config files that others can read, and its realpath
# check looks at every ancestor; a private tree keeps the whole path 0700.
PRIVATE_ROOT="$(sandbox_private)"
SBX="${PRIVATE_ROOT}/run"
mkdir -p "$SBX"
chmod 700 "$SBX"

# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
    local wgq
    wgq="$(command -v wg-quick 2>/dev/null || true)"
    if [[ -n "$wgq" ]]; then
        ip netns exec vpnbxsrv bash "$wgq" down "${SBX}/wg0.conf" >/dev/null 2>&1 || true
        ip netns exec vpnbxcli bash "$wgq" down "${SBX}/client.conf" >/dev/null 2>&1 || true
    fi
    ip netns del vpnbxsrv 2>/dev/null || true
    ip netns del vpnbxcli 2>/dev/null || true
    rm -rf -- "${PRIVATE_ROOT:?}"
    return 0
}
trap cleanup EXIT

ns_srv() { ip netns exec vpnbxsrv "$@"; }
ns_cli() { ip netns exec vpnbxcli "$@"; }

# stop_openvpn CONF -- stop every openvpn running that config and wait until
# none is left, so a later test cannot silently reuse a stale listener.
stop_openvpn() {
    local conf="$1" deadline=$(( $(date +%s) + 15 ))
    pkill -f -- "openvpn --config ${conf}" 2>/dev/null || true
    while (( $(date +%s) < deadline )); do
        pgrep -f -- "openvpn --config ${conf}" >/dev/null 2>&1 || return 0
        sleep 0.3
    done
    pkill -9 -f -- "openvpn --config ${conf}" 2>/dev/null || true
    sleep 0.5
    pgrep -f -- "openvpn --config ${conf}" >/dev/null 2>&1 && return 1
    return 0
}

# wait_for_line FILE PATTERN TIMEOUT_SECONDS
wait_for_line() {
    local file="$1" pattern="$2" deadline=$(( $(date +%s) + $3 ))
    while (( $(date +%s) < deadline )); do
        grep -qE "$pattern" "$file" 2>/dev/null && return 0
        sleep 0.5
    done
    return 1
}

# --- WireGuard -------------------------------------------------------------
# Build both configs through the module's own assembly path: the server key
# pair, the clients.tsv row and the peer stanza (wg_append_client +
# wg_render_full_server) are the calls add-client makes, and the client
# profile is the same renderer that writes a client file. Nothing reads a
# key file back into a tool, so the test depends only on the configs.
export VPNBOX_ETC_DIR="${SBX}/etc" VPNBOX_STATE_DIR="${SBX}/state"
mkdir -p "${SBX}/etc/wireguard" "${SBX}/state/wireguard"

wg_gen() {
    VPNBOX_TEST_NO_DISPATCH=1 VPNBOX_TEST_ROOT=1 \
    VPNBOX_ETC_DIR="$VPNBOX_ETC_DIR" VPNBOX_STATE_DIR="$VPNBOX_STATE_DIR" \
    bash -c '
        set -e
        . "'"$ROOT"'/dist/wireguard.sh"
        VPNBOX_WG_PORT=51999
        VPNBOX_WG_SUBNET=10.77.0.0/24
        VPNBOX_WG_MTU=1420
        VPNBOX_DNS=none
        VPNBOX_WG_IPV6=""
        PUBLIC_ADDRESS=192.0.2.1
        wg_gen_keypair
        server_priv="$WG_PRIV"
        printf "%s" "$WG_PUB" >"'"${SBX}/server.pub"'"
        wg_gen_keypair
        client_priv="$WG_PRIV"
        printf "%s" "$WG_PUB" >"'"${SBX}/client.pub"'"
        psk="$(wg genpsk)"
        ensure_dir "$VPNBOX_WG_STATE" 0700
        wg_append_client lab 10.77.0.2 "" "$WG_PUB" "$psk"
        wg_render_full_server "$server_priv" >"'"${SBX}/wg0.conf"'"
        wg_render_client lab "$client_priv" \
            "$(cat '"${SBX}/server.pub"')" "$psk" 10.77.0.2 "" \
            >"'"${SBX}/client.conf"'"
    ' >"${SBX}/gen.log" 2>&1
}

if ! wg_gen; then
    fail "module could not render the WireGuard configs"
    cat "${SBX}/gen.log" >&2
    summary
fi
chmod 600 "${SBX}/wg0.conf" "${SBX}/client.conf"
pass "module rendered the WireGuard server config and client profile"
if [[ -s "${SBX}/server.pub" && -s "${SBX}/client.pub" ]]; then
    pass "server and client key pairs generated"
else
    fail "missing key pair"
fi

# wg-quick is a bash script. Running it as `/usr/bin/wg-quick ...` goes
# through whatever exec path the container provides; running the very same
# file as `bash /usr/bin/wg-quick ...` is the identical parser and works
# under any wrapper (a diagnostic trace on CI confirmed this: bash -x
# wg-quick strip succeeded while a direct exec failed).
WGQ="$(command -v wg-quick)"
cp "${SBX}/wg0.conf" "${SBX}/wg0-parse.conf"
chmod 600 "${SBX}/wg0-parse.conf"
strip_rc=0
bash "$WGQ" strip "${SBX}/wg0-parse.conf" >"${SBX}/wg0.stripped" 2>"${SBX}/strip.err" || strip_rc=$?
if ((strip_rc == 0)); then
    pass "wg-quick strip accepted the module's server config"
    # wg-quick(8) keeps Address in the stripped copy (it is applied by
    # wg-quick on up, stripped out by syncconf); what must appear is the
    # wg(8) key material, the listen port and the peer's preshared key.
    assert_contains 'PrivateKey' "${SBX}/wg0.stripped" \
        "strip output keeps the wg(8) key material"
    assert_contains 'ListenPort' "${SBX}/wg0.stripped" \
        "strip output keeps ListenPort"
    assert_contains 'PresharedKey' "${SBX}/wg0.stripped" \
        "strip output keeps the client's preshared key"
    assert_lacks 'DNS' "${SBX}/wg0.stripped" \
        "strip output is wg(8) syntax (no wg-quick keys)"
elif ((strip_rc > 0)); then
    fail "wg-quick strip rejected the module's server config"
    cat "${SBX}/strip.err" >&2
fi

# veth pair between the namespaces. The transport subnet (TEST-NET-1) is
# deliberately different from the tunnel subnet: the server's advertised
# address is its transport address, exactly as on a VPS, and reusing the
# tunnel subnet here would make both routes overlap and the test meaningless.
ip link add veth-s type veth peer name veth-c
ip link set veth-s netns vpnbxsrv
ip link set veth-c netns vpnbxcli
ns_srv ip addr add 192.0.2.1/24 dev veth-s
ns_srv ip link set veth-s up
ns_srv ip link set lo up
ns_cli ip addr add 192.0.2.2/24 dev veth-c
ns_cli ip link set veth-c up
ns_cli ip link set lo up

if ns_srv bash "$WGQ" up "${SBX}/wg0.conf" >"${SBX}/srv-up.log" 2>&1; then
    pass "wg-quick up brought the module's server config up"
else
    fail "wg-quick up failed for the module's server config"
    tail -20 "${SBX}/srv-up.log" >&2
    summary
fi
# wg-quick(8) rewrites the file on up (strips Address/DNS, adds routes), so
# validating the on-disk copy after `up` would test wg-quick's output, not
# ours; the strip check above ran against the module's own file.
assert_eq "51999" "$(ns_srv wg show wg0 listen-port 2>/dev/null)" \
    "server listens on the configured port"
server_pub="$(ns_srv wg show wg0 public-key 2>/dev/null || true)"
if [[ -n "$server_pub" && "$server_pub" == "$(cat "${SBX}/server.pub")" ]]; then
    pass "server interface has the generated public key"
else
    fail "server interface has no/other public key"
fi
if ns_srv wg show wg0 peers 2>/dev/null | grep -qxF "$(cat "${SBX}/client.pub")"; then
    pass "server config carries the client as a peer"
else
    fail "server has no peer for the client"
fi

if ns_cli bash "$WGQ" up "${SBX}/client.conf" >"${SBX}/cli-up.log" 2>&1; then
    pass "wg-quick up accepted the module's client profile"
else
    fail "wg-quick up rejected the module's client profile"
    tail -20 "${SBX}/cli-up.log" >&2
fi

# Handshake then ping. wg-quick does not start traffic on its own.
hs=0
for _ in $(seq 1 30); do
    ns_cli wg show 2>/dev/null | grep -q 'latest handshake' && { hs=1; break; }
    ns_cli ping -c 1 -W 1 10.77.0.1 >/dev/null 2>&1 || true
    sleep 0.5
done
if ((hs)); then
    pass "WireGuard handshake completed between server and client"
else
    fail "no WireGuard handshake within 15s"
    ns_srv wg show >&2 || true
    ns_cli wg show >&2 || true
fi

if ns_srv ping -c 3 -W 2 10.77.0.2 >"${SBX}/ping-s.log" 2>&1; then
    pass "server pings the client through the tunnel"
else
    fail "server -> client ping failed"
    cat "${SBX}/ping-s.log" >&2
fi
if ns_cli ping -c 3 -W 2 10.77.0.1 >"${SBX}/ping-c.log" 2>&1; then
    pass "client pings the server through the tunnel"
else
    fail "client -> server ping failed"
    cat "${SBX}/ping-c.log" >&2
fi

ns_srv bash "$WGQ" down "${SBX}/wg0.conf" >/dev/null 2>&1 || true
ns_cli bash "$WGQ" down "${SBX}/client.conf" >/dev/null 2>&1 || true

# --- OpenVPN ---------------------------------------------------------------
# The module's PKI lives in a scratch prefix; the server configs get
# absolute paths into it, so the system openvpn can run them unmodified.
export VPNBOX_OVPN_PKI="${SBX}/pki"
export VPNBOX_OVPN_TLS_DIR="${SBX}/tls"
export VPNBOX_OVPN_DIR="${SBX}/serverconf"
mkdir -p "$VPNBOX_OVPN_PKI" "$VPNBOX_OVPN_TLS_DIR" "$VPNBOX_OVPN_DIR"          "${VPNBOX_ETC_DIR}/openvpn/clients"

ovpn_gen() {
    # The instances listen on the veth address, not on loopback: the client
    # lives in its own namespace and must reach the server's transport
    # address, like a real VPS. `local` is a bind option and appears only in
    # this test; the module itself never sets one.
    VPNBOX_TEST_NO_DISPATCH=1 VPNBOX_TEST_ROOT=1 \
    VPNBOX_ETC_DIR="$VPNBOX_ETC_DIR" VPNBOX_STATE_DIR="$VPNBOX_STATE_DIR" \
    bash -c '
        set -e
        . "'"$ROOT"'/dist/openvpn.sh"
        ovpn_init_pki
        ovpn_render_server "$VPNBOX_OVPN_IFACE_UDP" \
            | sed "s/^proto udp$/proto udp\nlocal 192.0.2.1/" >"$VPNBOX_OVPN_DIR/vpnbox-udp.conf"
        ovpn_render_server "$VPNBOX_OVPN_IFACE_TCP" \
            | sed "s/^proto tcp$/proto tcp\nlocal 192.0.2.1/" >"$VPNBOX_OVPN_DIR/vpnbox-tcp.conf"
        PUBLIC_ADDRESS=192.0.2.1
        ovpn_add_client offline
    ' >>"${SBX}/ovpn-gen.log" 2>&1
}

if ovpn_gen; then
    pass "module created the OpenVPN PKI and both server configs"
else
    fail "OpenVPN PKI/config generation failed"
    tail -30 "${SBX}/ovpn-gen.log" >&2
    summary
fi
for f in "${VPNBOX_OVPN_DIR}/vpnbox-udp.conf" "${VPNBOX_OVPN_DIR}/vpnbox-tcp.conf"; do
    if [[ -s "$f" ]]; then
        pass "$(basename "$f") rendered"
    else
        fail "$(basename "$f") missing"
    fi
done

# Start each instance inside the server namespace; wait for the completion
# line, then stop it. A server that dies before that line is a failure.
ovpn_boot() {
    local which="$1" conf="$2" logf="$3"
    : >"$logf"
    ns_srv openvpn --config "$conf" --verb 3 >"$logf" 2>&1 &
    local pid=$!
    if wait_for_line "$logf" 'Initialization Sequence Completed' 25; then
        pass "OpenVPN ${which} server reached 'Initialization Sequence Completed'"
    else
        fail "OpenVPN ${which} server did not initialize"
        tail -30 "$logf" >&2
    fi
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    stop_openvpn "$conf" || fail "OpenVPN ${which} instance would not stop"
}

ovpn_boot udp "${VPNBOX_OVPN_DIR}/vpnbox-udp.conf" "${SBX}/openvpn-udp.log"
ovpn_boot tcp "${VPNBOX_OVPN_DIR}/vpnbox-tcp.conf" "${SBX}/openvpn-tcp.log"

# Client profile against the running UDP server. The profile must point at
# the server namespace's transport address; 127.0.0.1 would be the client's
# own loopback once it is started in its own namespace.
profile="${VPNBOX_ETC_DIR}/openvpn/clients/offline.ovpn"
if [[ -s "$profile" ]]; then
    pass "module wrote the client .ovpn"
    : >"${SBX}/client-run.log"
    ns_srv openvpn --config "${VPNBOX_OVPN_DIR}/vpnbox-udp.conf" --verb 3 \
        >"${SBX}/server-for-client.log" 2>&1 &
    srv_pid=$!
    if wait_for_line "${SBX}/server-for-client.log" 'Initialization Sequence Completed' 25; then
        ns_cli openvpn --config "$profile" --verb 3 --connect-retry-max 2 \
            >"${SBX}/client-run.log" 2>&1 &
        cli_pid=$!
        if wait_for_line "${SBX}/client-run.log" 'Initialization Sequence Completed' 30; then
            pass "the module's .ovpn profile connected (UDP) and initialized"
        else
            fail "the module's .ovpn profile did not connect"
            tail -40 "${SBX}/client-run.log" >&2
        fi
        kill "$cli_pid" 2>/dev/null || true
        wait "$cli_pid" 2>/dev/null || true
    else
        fail "UDP server for the client test did not start"
        tail -30 "${SBX}/server-for-client.log" >&2
    fi
    kill "$srv_pid" 2>/dev/null || true
    wait "$srv_pid" 2>/dev/null || true
    stop_openvpn "${VPNBOX_OVPN_DIR}/vpnbox-udp.conf"         || fail "the UDP instance kept running after the client test"
else
    fail "module did not write the client .ovpn"
fi

# The TCP fallback, driven without a proxy: only the TCP instance runs, so
# the profile's UDP remote is refused and the client must move on to the
# TCP remote -- the exact path a network blocking UDP takes. Nothing may
# still be listening on UDP/1194 here, so the next start also fails loudly
# if a previous instance survived.
if [[ -s "$profile" ]]; then
    : >"${SBX}/tcp-server.log"
    ns_srv openvpn --config "${VPNBOX_OVPN_DIR}/vpnbox-tcp.conf" --verb 3 \
        >"${SBX}/tcp-server.log" 2>&1 &
    tcp_srv_pid=$!
    if wait_for_line "${SBX}/tcp-server.log" 'Initialization Sequence Completed' 25; then
        : >"${SBX}/client-tcp.log"
        # openvpn(8): "The client will move on to the next host in the list,
        # in the event of connection failure", and --server-poll-timeout is
        # how long it waits for a reply before trying the next server. 5 s
        # keeps the documented failover quick for UDP, which has no
        # connection of its own; --connect-retry-max bounds each remote.
        ns_cli openvpn --config "$profile" --verb 3 \
            --server-poll-timeout 5 --connect-retry-max 1 \
            >"${SBX}/client-tcp.log" 2>&1 &
        cli_pid=$!
        if wait_for_line "${SBX}/client-tcp.log" 'Initialization Sequence Completed' 40; then
            pass "the .ovpn profile fell back to TCP and initialized"
            udp_at="$(grep -nE 'UDPv4 link remote' "${SBX}/client-tcp.log" | head -1 | cut -d: -f1)"
            tcp_at="$(grep -nE 'TCPv[46]_CLIENT link remote|TCPv[46].*link remote'                 "${SBX}/client-tcp.log" | head -1 | cut -d: -f1)"
            if [[ -n "$udp_at" && -n "$tcp_at" ]] && ((udp_at < tcp_at)); then
                pass "the fallback tried UDP first, then TCP"
            else
                fail "the fallback did not show UDP-then-TCP order"
                grep -E 'link remote' "${SBX}/client-tcp.log" >&2 || true
            fi
        else
            fail "the .ovpn profile did not connect over TCP"
            tail -40 "${SBX}/client-tcp.log" >&2
        fi
        kill "$cli_pid" 2>/dev/null || true
        wait "$cli_pid" 2>/dev/null || true
    else
        fail "TCP server for the fallback test did not start"
        tail -30 "${SBX}/tcp-server.log" >&2
    fi
    kill "$tcp_srv_pid" 2>/dev/null || true
    wait "$tcp_srv_pid" 2>/dev/null || true
    stop_openvpn "${VPNBOX_OVPN_DIR}/vpnbox-tcp.conf"         || fail "the TCP instance kept running after the fallback test"
fi

summary
