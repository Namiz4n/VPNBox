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
    ip netns exec vpnbxsrv wg-quick down "${SBX}/wg0.conf" >/dev/null 2>&1 || true
    ip netns exec vpnbxcli wg-quick down "${SBX}/client.conf" >/dev/null 2>&1 || true
    ip netns del vpnbxsrv 2>/dev/null || true
    ip netns del vpnbxcli 2>/dev/null || true
    rm -rf -- "${PRIVATE_ROOT:?}"
    return 0
}
trap cleanup EXIT

ns_srv() { ip netns exec vpnbxsrv "$@"; }
ns_cli() { ip netns exec vpnbxcli "$@"; }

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
# Fill a scratch state directory exactly like an install would, using the
# module's own renderers, then drive wg-quick with the results.
export VPNBOX_ETC_DIR="${SBX}/etc" VPNBOX_STATE_DIR="${SBX}/state"
mkdir -p "${SBX}/etc/wireguard" "${SBX}/state/wireguard" "${SBX}/clients"

wg_gen() {
    # params: OUT_FILE MODE(server|client) [SERVER_PUB]
    # $3 is only consulted in client mode; default it for set -u.
    local server_pub="${3:-}"
    VPNBOX_TEST_NO_DISPATCH=1 VPNBOX_TEST_ROOT=1 \
    VPNBOX_ETC_DIR="$VPNBOX_ETC_DIR" VPNBOX_STATE_DIR="$VPNBOX_STATE_DIR" \
    bash -c '
        . "'"$ROOT"'/dist/wireguard.sh"
        VPNBOX_WG_PORT=51999
        VPNBOX_WG_SUBNET=10.77.0.0/24
        VPNBOX_WG_MTU=1420
        VPNBOX_DNS=none
        VPNBOX_WG_IPV6=""
        PUBLIC_ADDRESS=10.77.0.1
        case "'"$2"'" in
            server)
                wg_gen_keypair
                printf "%s" "$WG_PUB" >"'"${SBX}/server.pub"'"
                wg_render_full_server "$WG_PRIV" >"'"$1"'"
                ;;
            client)
                wg_gen_keypair
                printf "%s" "$WG_PUB" >"'"${SBX}/client.pub"'"
                wg genpsk >"'"${SBX}/client.psk"'"
                wg_render_client client "$WG_PRIV" "'"$server_pub"'" \
                    "$(cat '"${SBX}/client.psk"')" 10.77.0.2 "" >"'"$1"'"
                ;;
        esac
    ' >"${SBX}/gen.log" 2>&1
}

if ! wg_gen "${SBX}/wg0.conf" server; then
    fail "module could not render the WireGuard server config"
    cat "${SBX}/gen.log" >&2
    summary
fi
chmod 600 "${SBX}/wg0.conf" 2>/dev/null || true
pass "module rendered the WireGuard server config"
if [[ -s "${SBX}/server.pub" ]]; then
    pass "server key pair generated"
else
    fail "no server key pair"
fi

# wg-quick(8) routes every subcommand through `auto_su`, which re-execs
# under `sudo` unless UID is 0. In a container with no /etc/sudoers entry
# that re-exec is what makes the config unreadable; run the strip as uid
# 0 so the parser is exercised on our file. The real install already runs
# as root, so this matches the shipped path.
cp "${SBX}/wg0.conf" "${SBX}/wg0-parse.conf"
chmod 600 "${SBX}/wg0-parse.conf"
strip_rc=0
if [[ "$(id -u)" -eq 0 ]]; then
    wg-quick strip "${SBX}/wg0-parse.conf" >"${SBX}/wg0.stripped" 2>"${SBX}/strip.err" || strip_rc=$?
else
    # Test process is not root (developer box): run under sudo when it
    # needs no password, otherwise record a visible skip.
    # shellcheck disable=SC2024  # the redirects belong to this shell; the
    # sandbox is writable by it, and wg-quick only needs the file to be
    # readable by root.
    if sudo -n true 2>/dev/null; then
        sudo -n wg-quick strip "${SBX}/wg0-parse.conf" >"${SBX}/wg0.stripped" 2>"${SBX}/strip.err" || strip_rc=$?
    else
        warn_skip "wg-quick needs root (it re-execs under sudo); strip check skipped"
        strip_rc=-1
    fi
fi
if ((strip_rc == 0)); then
    pass "wg-quick strip accepted the module's server config"
    # wg-quick(8) keeps Address in the stripped copy (it is applied by
    # wg-quick on up, stripped out by syncconf); what must appear is the
    # wg(8) key material and the listen port, and no wg-quick-only DNS.
    assert_contains 'PrivateKey' "${SBX}/wg0.stripped" \
        "strip output keeps the wg(8) key material"
    assert_contains 'ListenPort' "${SBX}/wg0.stripped" \
        "strip output keeps ListenPort"
    assert_lacks 'DNS' "${SBX}/wg0.stripped" \
        "strip output is wg(8) syntax (no wg-quick keys)"
elif ((strip_rc > 0)); then
    fail "wg-quick strip rejected the module's server config"
    cat "${SBX}/strip.err" >&2
fi

# veth pair between the namespaces.
ip link add veth-s type veth peer name veth-c
ip link set veth-s netns vpnbxsrv
ip link set veth-c netns vpnbxcli
ns_srv ip addr add 10.77.0.1/24 dev veth-s
ns_srv ip link set veth-s up
ns_srv ip link set lo up
ns_cli ip addr add 10.77.0.2/24 dev veth-c
ns_cli ip link set veth-c up
ns_cli ip link set lo up

if ns_srv wg-quick up "${SBX}/wg0.conf" >"${SBX}/srv-up.log" 2>&1; then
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
if [[ -n "$server_pub" ]]; then
    pass "server interface has the generated public key"
else
    fail "server interface has no public key"
fi

# Module-rendered client profile, in the client namespace.
if ! wg_gen "${SBX}/client.conf" client "$server_pub"; then
    fail "module could not render the client profile"
    cat "${SBX}/gen.log" >&2
else
    pass "module rendered the client profile"
fi
chmod 600 "${SBX}/client.conf"

if ns_srv wg set wg0 peer "$(cat "${SBX}/client.pub")" \
    preshared-key "${SBX}/client.psk" allowed-ips 10.77.0.2/32 2>"${SBX}/set.err"; then
    pass "server accepted the client as a peer"
else
    fail "wg set peer failed"
    cat "${SBX}/set.err" >&2
fi

if ns_cli wg-quick up "${SBX}/client.conf" >"${SBX}/cli-up.log" 2>&1; then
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

ns_srv wg-quick down "${SBX}/wg0.conf" >/dev/null 2>&1 || true
ns_cli wg-quick down "${SBX}/client.conf" >/dev/null 2>&1 || true

# --- OpenVPN ---------------------------------------------------------------
# The module's PKI lives in a scratch prefix; the server configs get
# absolute paths into it, so the system openvpn can run them unmodified.
export VPNBOX_OVPN_PKI="${SBX}/pki"
export VPNBOX_OVPN_TLS_DIR="${SBX}/tls"
export VPNBOX_OVPN_DIR="${SBX}/serverconf"
mkdir -p "$VPNBOX_OVPN_PKI" "$VPNBOX_OVPN_TLS_DIR" "$VPNBOX_OVPN_DIR"          "${VPNBOX_ETC_DIR}/openvpn/clients"

ovpn_gen() {
    VPNBOX_TEST_NO_DISPATCH=1 VPNBOX_TEST_ROOT=1 \
    VPNBOX_ETC_DIR="$VPNBOX_ETC_DIR" VPNBOX_STATE_DIR="$VPNBOX_STATE_DIR" \
    bash -c '
        . "'"$ROOT"'/dist/openvpn.sh"
        ovpn_init_pki
        ovpn_render_server "$VPNBOX_OVPN_IFACE_UDP" >"$VPNBOX_OVPN_DIR/vpnbox-udp.conf"
        ovpn_render_server "$VPNBOX_OVPN_IFACE_TCP" >"$VPNBOX_OVPN_DIR/vpnbox-tcp.conf"
        PUBLIC_ADDRESS=127.0.0.1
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
    pkill -f "openvpn --config ${conf}" 2>/dev/null || true
}

ovpn_boot udp "${VPNBOX_OVPN_DIR}/vpnbox-udp.conf" "${SBX}/openvpn-udp.log"
ovpn_boot tcp "${VPNBOX_OVPN_DIR}/vpnbox-tcp.conf" "${SBX}/openvpn-tcp.log"

# Client profile against the running UDP server.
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
else
    fail "module did not write the client .ovpn"
fi

summary
