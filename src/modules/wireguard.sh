# shellcheck shell=bash
# VPNBox module -- WireGuard.
#
# Written from wg(8) and wg-quick(8) only. Server config lives in
# /etc/wireguard (wg-quick's documented default), client files under
# /etc/vpnbox/wireguard/clients, machine state under /var/lib/vpnbox.
#
# Design notes, each traceable to a man page:
#   * PersistentKeepalive appears in CLIENT configs only. wg(8) lists it as
#     a peer option; a server learns a client's endpoint from the first
#     packet and does not need to keep it alive itself.
#   * Adding or removing a peer rewrites wg0.conf and reloads with
#     `wg syncconf wg0 <(wg-quick strip wg0)`: wg(8) documents syncconf as
#     "like setconf ... not disrupting current peer sessions", wg-quick(8)
#     documents strip as a wg(8)-suitable copy of the config.
#   * DNS appears in CLIENT configs only. wg-quick(8) implements DNS with
#     `resolvconf -a tun.INTERFACE`; that would fail on a server without
#     resolvconf at boot, so the server file has no DNS line.
#   * No ListenPort bind address anywhere. WireGuard listens on all local
#     addresses, which is what a host behind 1:1 NAT needs; only the
#     advertised Endpoint uses the public address.
#   * WireGuard has no TCP mode (no such transport in the protocol); a TCP
#     wrapper (udp2raw-style) is a possible later, optional feature.

VPNBOX_WG_DIR="${VPNBOX_WG_DIR:-/etc/wireguard}"
VPNBOX_WG_IFACE="${VPNBOX_WG_IFACE:-wg0}"
VPNBOX_WG_CLIENT_DIR="${VPNBOX_WG_CLIENT_DIR:-${VPNBOX_ETC}/wireguard/clients}"
VPNBOX_WG_STATE="${VPNBOX_WG_STATE:-${VPNBOX_STATE}/wireguard}"
VPNBOX_WG_DEFAULT_PORT=51820
VPNBOX_WG_DEFAULT_SUBNET="10.66.66.0/24"
VPNBOX_WG_IPV6_SUBNET="fd42:42:42::/64"
VPNBOX_WG_DEFAULT_MTU=1420
VPNBOX_WG_KEEPALIVE=25

wg_conf()      { printf '%s/%s.conf' "$VPNBOX_WG_DIR" "$VPNBOX_WG_IFACE"; }
wg_clients()   { printf '%s/clients.tsv' "$VPNBOX_WG_STATE"; }
wg_keys_dir()  { printf '%s/keys' "$VPNBOX_WG_STATE"; }
wg_unit()      { printf 'wg-quick@%s.service' "$VPNBOX_WG_IFACE"; }

# wg_installed -- our config exists and the package is present.
wg_installed() {
    [[ -f "$(wg_conf)" ]] && command_exists wg && command_exists wg-quick
}

# wg_v6_addr HOSTNUM -- the HOSTNUM-th address of the IPv6 /64.
# Only the "2001:db8:1::/64" spelling is accepted (validated at settings
# time): the host part is then simply appended.
wg_v6_addr() {
    local n="$1" base
    base="${VPNBOX_WG_IPV6%/64}"
    [[ "$base" == *:: ]] || die "IPv6 subnet must be written with a trailing '::', e.g. ${VPNBOX_WG_IPV6_SUBNET}."
    printf '%s%s' "$base" "$n"
}

# wg_net_host DELTA -- the DELTA-th address in the WireGuard subnet
# (1 = server, 2 = first client, ...).
wg_net_host() {
    local delta="$1" base
    base="$(ipv4_to_int "$(cidr_network "$VPNBOX_WG_SUBNET")")"
    base=$(( base + delta ))
    printf '%d.%d.%d.%d' $(( (base >> 24) & 255 )) $(( (base >> 16) & 255 )) \
        $(( (base >> 8) & 255 )) $(( base & 255 ))
}

# wg_resolve_settings -- resolve every install parameter (flags, prompts,
# defaults) and validate them. Leaves results in VPNBOX_WG_* / PUBLIC_ADDRESS
# / VPNBOX_DNS.
wg_resolve_settings() {
    local cand

    VPNBOX_WG_PORT="${VPNBOX_WG_PORT:-}"
    VPNBOX_WG_SUBNET="${VPNBOX_WG_SUBNET:-$VPNBOX_WG_DEFAULT_SUBNET}"

    if [[ -z "$VPNBOX_WG_PORT" ]]; then
        if vpnbox_interactive; then
            VPNBOX_WG_PORT="$(ask "WireGuard UDP port" "$VPNBOX_WG_DEFAULT_PORT")"
        else
            VPNBOX_WG_PORT="$VPNBOX_WG_DEFAULT_PORT"
        fi
    fi
    [[ "$VPNBOX_WG_PORT" =~ ^[0-9]+$ ]] || die "WireGuard port must be numeric."
    ((VPNBOX_WG_PORT >= 1 && VPNBOX_WG_PORT <= 65535)) || die "WireGuard port out of range."
    if ! check_port "$VPNBOX_WG_PORT" udp wireguard; then
        cand="$(suggest_port "$VPNBOX_WG_PORT" udp wireguard || true)"
        [[ -n "$cand" ]] || die "No free UDP port found near ${VPNBOX_WG_PORT}; pass --port."
        warn "UDP/${VPNBOX_WG_PORT} is taken; next free port: ${cand}."
        if vpnbox_interactive && [[ "$(ask_yes_no "Use UDP ${cand} instead?" y)" == "yes" ]]; then
            VPNBOX_WG_PORT="$cand"
        else
            die "Pass --port to choose another port."
        fi
    fi

    if [[ -z "${VPNBOX_WG_SUBNET_GIVEN:-}" ]] && vpnbox_interactive; then
        VPNBOX_WG_SUBNET="$(ask "WireGuard IPv4 subnet" "$VPNBOX_WG_SUBNET")"
    fi
    is_ipv4_cidr "$VPNBOX_WG_SUBNET" || die "Subnet must be an IPv4 CIDR such as ${VPNBOX_WG_DEFAULT_SUBNET}."
    (( $(cidr_prefix_len "$VPNBOX_WG_SUBNET") <= 29 )) \
        || die "Subnet ${VPNBOX_WG_SUBNET} is too small; /29 or larger."
    check_subnet "$VPNBOX_WG_SUBNET" wireguard || die "Subnet ${VPNBOX_WG_SUBNET} is not usable."

    VPNBOX_WG_IPV6="${VPNBOX_WG_IPV6:-}"
    if [[ -z "$VPNBOX_WG_IPV6" ]]; then
        if vpnbox_interactive && [[ "$(ask_yes_no "Also use an IPv6 tunnel subnet (${VPNBOX_WG_IPV6_SUBNET})?" n)" == "yes" ]]; then
            VPNBOX_WG_IPV6="$VPNBOX_WG_IPV6_SUBNET"
        fi
    fi

    VPNBOX_WG_MTU="${VPNBOX_WG_MTU:-$VPNBOX_WG_DEFAULT_MTU}"
    [[ "$VPNBOX_WG_MTU" =~ ^[0-9]+$ ]] || die "MTU must be numeric."
    ((VPNBOX_WG_MTU >= 576 && VPNBOX_WG_MTU <= 9000)) || die "MTU out of range."

    if [[ -z "${VPNBOX_DNS:-}" ]]; then
        if vpnbox_interactive; then
            case "$(ask_choice "Client DNS servers" 1 \
                    "Cloudflare 1.1.1.1, 1.0.0.1" \
                    "Quad9 9.9.9.9, 149.112.112.112" \
                    "Google 8.8.8.8, 8.8.4.4" \
                    "Keep the client's own DNS")" in
                1) VPNBOX_DNS="1.1.1.1, 1.0.0.1" ;;
                2) VPNBOX_DNS="9.9.9.9, 149.112.112.112" ;;
                3) VPNBOX_DNS="8.8.8.8, 8.8.4.4" ;;
                *) VPNBOX_DNS="none" ;;
            esac
        else
            VPNBOX_DNS="1.1.1.1, 1.0.0.1"
        fi
    fi

    resolve_public_address
}

# wg_render_server PRIVKEY -- the server's wg0.conf on stdout.
wg_render_server() {
    local priv="$1" prefix
    prefix="$(cidr_prefix_len "$VPNBOX_WG_SUBNET")"
    cat <<EOF
# Managed by VPNBox. Format: wg(8) CONFIGURATION FILE FORMAT; the extra
# keys (Address, MTU) are handled by wg-quick(8).
[Interface]
ListenPort = ${VPNBOX_WG_PORT}
PrivateKey = ${priv}
Address = $(wg_net_host 1)/${prefix}
MTU = ${VPNBOX_WG_MTU}
EOF
    if [[ -n "$VPNBOX_WG_IPV6" ]]; then
        printf 'Address = %s/64\n' "$(wg_v6_addr 1)"
    fi
    # Peers are appended by wg_rewrite_server from clients.tsv.
}

# wg_render_peer_fields NAME PUB PSK IPV4 IPV6 -- peer stanza text.
wg_render_peer() {
    local name="$1" pub="$2" psk="$3" ipv4="$4" ipv6="${5:-}"
    local allowed="${ipv4}/32"
    # shellcheck disable=SC2154  # PUBLIC_ADDRESS set by resolve_public_address
    [[ -n "$ipv6" ]] && allowed="${allowed}, ${ipv6}/128"
    cat <<EOF

[Peer]
# ${name}
PublicKey = ${pub}
PresharedKey = ${psk}
AllowedIPs = ${allowed}
EOF
}

# wg_render_client NAME PRIV PUB PSK IPV4 IPV6 -- client profile on stdout.
wg_render_client() {
    local name="$1" priv="$2" pub="$3" psk="$4" ipv4="$5" ipv6="${6:-}"
    local prefix addr allowed dns_line host="${VPNBOX_DOMAIN:-${PUBLIC_ADDRESS:-}}"
    prefix="$(cidr_prefix_len "$VPNBOX_WG_SUBNET")"
    addr="${ipv4}/${prefix}"
    allowed="0.0.0.0/0"
    if [[ -n "$ipv6" ]]; then
        addr="${addr}, ${ipv6}/128"
        allowed="0.0.0.0/0, ::/0"
    fi
    dns_line=""
    if [[ "$VPNBOX_DNS" != "none" ]]; then
        dns_line="DNS = ${VPNBOX_DNS}"$'\n'
    fi
    printf '# %s -- WireGuard client profile, generated by VPNBox\n' "$name"
    printf '# Keep this file private: it contains the client private key.\n'
    cat <<EOF
[Interface]
PrivateKey = ${priv}
Address = ${addr}
${dns_line}MTU = ${VPNBOX_WG_MTU}

[Peer]
PublicKey = ${pub}
PresharedKey = ${psk}
AllowedIPs = ${allowed}
Endpoint = ${host}:${VPNBOX_WG_PORT}
PersistentKeepalive = ${VPNBOX_WG_KEEPALIVE}
EOF
}

# wg_clients_tsv -- header-less rows: name<TAB>v4<TAB>v6<TAB>pubkey<TAB>psk
# The client's private key lives only in its config file under
# VPNBOX_WG_CLIENT_DIR; the server only ever needs the public one.
#
# The IPv6 column is empty when the client has no IPv6 address. Bash's
# `read` treats a tab in IFS as whitespace, so the empty field would
# collapse and shift every later column; rows are split explicitly instead.
wg_read_clients() {
    [[ -r "$(wg_clients)" ]] && cat "$(wg_clients)" || true
}

# wg_split_row LINE -- sets WG_ROW_* from one clients.tsv row, field by
# field, so an empty IPv6 column keeps its place.
wg_split_row() {
    local rest="$1"
    WG_ROW_NAME="${rest%%$'\t'*}"
    rest="${rest#*$'\t'}"
    WG_ROW_V4="${rest%%$'\t'*}"
    rest="${rest#*$'\t'}"
    WG_ROW_V6="${rest%%$'\t'*}"
    rest="${rest#*$'\t'}"
    WG_ROW_PUB="${rest%%$'\t'*}"
    WG_ROW_PSK="${rest#*$'\t'}"
}

wg_append_client() {
    local name="$1" ipv4="$2" ipv6="$3" pub="$4" psk="$5"
    ensure_dir "$VPNBOX_WG_STATE" 0700
    printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$ipv4" "$ipv6" "$pub" "$psk" \
        >>"$(wg_clients)"
}


# wg_next_offset -- first unused host offset (server takes 1).
wg_next_offset() {
    local limit n used
    limit=$(( (1 << (32 - $(cidr_prefix_len "$VPNBOX_WG_SUBNET"))) - 2 ))
    used="$(wg_read_clients | cut -f2)"
    for n in $(seq 2 "$limit"); do
        printf '%s\n' "$used" | grep -qxF "$(wg_net_host "$n")" && continue
        printf '%s' "$n"
        return 0
    done
    return 1
}

# wg_render_full_server PRIV -- the complete wg0.conf including all peers.
wg_render_full_server() {
    local priv="$1" line
    wg_render_server "$priv"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        wg_split_row "$line"
        wg_render_peer "$WG_ROW_NAME" "$WG_ROW_PUB" "$WG_ROW_PSK" \
            "$WG_ROW_V4" "$WG_ROW_V6"
    done < <(wg_read_clients)
}

# __wg_server_privkey -- the PrivateKey line from the live config.
__wg_server_privkey() {
    awk -F' = ' '/^PrivateKey/ { print $2; exit }' "$(wg_conf)"
}

# wg_write_server -- rewrite wg0.conf from clients.tsv and hot-reload.
wg_write_server() {
    local priv tmp
    priv="$(__wg_server_privkey)"
    [[ -n "$priv" ]] || die "Cannot read the server private key from $(wg_conf)."
    tmp="$(mktemp "${VPNBOX_WG_DIR}/.wg.XXXXXX")"
    wg_render_full_server "$priv" | write_file "$tmp" 0600
    chmod 0600 -- "$tmp"
    # Replace atomically so wg-quick's own file checks keep passing.
    mv -f -- "$tmp" "$(wg_conf)"
    chmod 0600 -- "$(wg_conf)"
    wg_reload
}

# wg_reload -- may-not-disrupt reload: wg(8) syncconf + wg-quick(8) strip.
wg_reload() {
    if ! ip link show dev "$VPNBOX_WG_IFACE" >/dev/null 2>&1; then
        systemctl restart "$(wg_unit)" >&2 || die "wg-quick@${VPNBOX_WG_IFACE} failed to start."
        return 0
    fi
    wg syncconf "$VPNBOX_WG_IFACE" <(wg-quick strip "$VPNBOX_WG_IFACE") >&2 \
        || die "wg syncconf failed; run: journalctl -u $(wg_unit)"
}

# wg_settings_save / wg_settings_load -- parameters reused by add-client.
wg_settings_file() { printf '%s/settings.env' "$VPNBOX_WG_STATE"; }

wg_settings_save() {
    ensure_dir "$VPNBOX_WG_STATE" 0700
    {
        printf 'VPNBOX_WG_PORT=%q\n' "$VPNBOX_WG_PORT"
        printf 'VPNBOX_WG_SUBNET=%q\n' "$VPNBOX_WG_SUBNET"
        printf 'VPNBOX_WG_IPV6=%q\n' "${VPNBOX_WG_IPV6:-}"
        printf 'VPNBOX_WG_MTU=%q\n' "$VPNBOX_WG_MTU"
        printf 'VPNBOX_DNS=%q\n' "$VPNBOX_DNS"
        printf 'PUBLIC_ADDRESS=%q\n' "$PUBLIC_ADDRESS"
        printf 'VPNBOX_WG_IFACE=%q\n' "$VPNBOX_WG_IFACE"
    } | write_file "$(wg_settings_file)" 0600
}

wg_settings_load() {
    local f
    f="$(wg_settings_file)"
    [[ -r "$f" ]] || return 1
    # shellcheck source=/dev/null
    . "$f"
    VPNBOX_WG_SUBNET_GIVEN=1
    return 0
}

# wg_gen_keypair -- sets WG_PRIV / WG_PUB.
wg_gen_keypair() {
    WG_PRIV="$(wg genkey)"
    WG_PUB="$(printf '%s' "$WG_PRIV" | wg pubkey)"
}

# wg_add_client NAME [--auto-password] -- create keys, file, peer entry.
wg_add_client() {
    local name="$1" offset v4 v6="" priv pub psk file
    validate_client_name "$name"

    if [[ -e "${VPNBOX_WG_CLIENT_DIR}/${name}.conf" ]]; then
        die "Client '${name}' already exists (${VPNBOX_WG_CLIENT_DIR}/${name}.conf)."
    fi
    if wg_read_clients | cut -f1 | grep -qxF "$name"; then
        die "Client '${name}' is already registered."
    fi

    offset="$(wg_next_offset)" || die "The subnet ${VPNBOX_WG_SUBNET} has no free addresses left."
    v4="$(wg_net_host "$offset")"
    if [[ -n "${VPNBOX_WG_IPV6:-}" ]]; then
        v6="$(wg_v6_addr "$offset")"
    fi

    wg_gen_keypair
    priv="$WG_PRIV"
    pub="$WG_PUB"
    psk="$(wg genpsk)"

    ensure_dir "$VPNBOX_WG_CLIENT_DIR" 0700
    file="${VPNBOX_WG_CLIENT_DIR}/${name}.conf"
    wg_render_client "$name" "$priv" "$pub" "$psk" "$v4" "$v6" \
        | write_file "$file" 0600
    wg_append_client "$name" "$v4" "$v6" "$pub" "$psk"
    wg_write_server

    # Never print the private key outside the file; the summary shows the
    # path and the assigned address only.
    log "Client '${name}' added: ${v4}${v6:+, ${v6}}"
    info "Profile: ${file}   (also printed by: show-client ${name})"
}

# wg_del_client NAME
wg_del_client() {
    local name="$1" file tmp
    file="${VPNBOX_WG_CLIENT_DIR}/${name}.conf"
    wg_read_clients | cut -f1 | grep -qxF "$name" \
        || die "No such client: ${name}"

    tmp="$(mktemp "${VPNBOX_WG_STATE}/.clients.XXXXXX")"
    awk -F'\t' -v n="$name" '$1 != n' "$(wg_clients)" >"$tmp"
    mv -f -- "$tmp" "$(wg_clients)"
    if [[ -e "$file" ]]; then
        rm -f -- "$file"
    fi
    wg_write_server
    log "Client '${name}' removed."
}

# wg_list_clients -- table on stderr.
wg_list_clients() {
    if [[ -z "$(wg_read_clients)" ]]; then
        info "No WireGuard clients yet. Add one with: add-client NAME"
        return 0
    fi
    printf '%-20s %-16s %-40s %s\n' NAME IPv4 IPv6 CREATED_BY_VPNBOX >&2
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        wg_split_row "$line"
        printf '%-20s %-16s %-40s %s\n' "$WG_ROW_NAME" "$WG_ROW_V4" \
            "${WG_ROW_V6:-—}" "vpnbox" >&2
    done < <(wg_read_clients)
    return 0
}

# wg_show_client NAME -- print the stored profile (contains secrets; it is
# the operator's own client file, 0600).
wg_show_client() {
    local name="$1" file
    file="${VPNBOX_WG_CLIENT_DIR}/${name}.conf"
    [[ -r "$file" ]] || die "No profile for '${name}' (looked in ${file})."
    [[ -t 1 ]] && warn "The next lines contain the client's private key."
    cat "$file"
}

# wg_show_qr NAME -- terminal QR of the profile when qrencode exists.
wg_show_qr() {
    local name="$1" file
    file="${VPNBOX_WG_CLIENT_DIR}/${name}.conf"
    [[ -r "$file" ]] || die "No profile for '${name}'."
    if command_exists qrencode; then
        # -t ansiutf8: as documented in qrencode(1).
        qrencode -t ansiutf8 <"$file"
    else
        warn "qrencode is not installed; showing the profile text instead."
        cat "$file"
    fi
}

# wg_status -- service + live peers on stdout? Keep stderr for humans.
wg_status() {
    local unit state
    unit="$(wg_unit)"
    state="inactive"
    service_active "$unit" && state="active"
    printf 'WireGuard (%s): %s\n' "$VPNBOX_WG_IFACE" "$state" >&2
    printf '  unit:    %s\n' "$unit" >&2
    printf '  config:  %s\n' "$(wg_conf)" >&2
    printf '  port:    UDP/%s\n' "$VPNBOX_WG_PORT" >&2
    printf '  subnet:  %s\n' "$VPNBOX_WG_SUBNET" >&2
    if ip link show dev "$VPNBOX_WG_IFACE" >/dev/null 2>&1; then
        printf '  peers:   %s configured, %s with a handshake\n' \
            "$(wg show "$VPNBOX_WG_IFACE" peers 2>/dev/null | wc -l)" \
            "$(wg show "$VPNBOX_WG_IFACE" latest-handshakes 2>/dev/null | awk '$2 != 0' | wc -l)" >&2
    fi
    wg_list_clients
}

# wg_install -- full guided install.
wg_install() {
    require_root
    detect_os

    if wg_installed; then
        info "WireGuard is already installed (config ${VPNBOX_WG_DIR}/${VPNBOX_WG_IFACE}.conf)."
        info "Use the management menu or subcommands instead."
        return 0
    fi

    wg_resolve_settings
    info "WireGuard plan:"
    info "  interface: ${VPNBOX_WG_IFACE} (systemd $(wg_unit))"
    info "  port:      UDP/${VPNBOX_WG_PORT}"
    info "  subnet:    ${VPNBOX_WG_SUBNET}${VPNBOX_WG_IPV6:+ + ${VPNBOX_WG_IPV6}}"
    info "  MTU:       ${VPNBOX_WG_MTU}"
    info "  public:    ${PUBLIC_ADDRESS}"
    if vpnbox_interactive && [[ "$(ask_yes_no "Proceed with installation?" y)" != "yes" ]]; then
        die "Aborted."
    fi

    vpnbox_stop_before_changes

    wg_registry_check

    # Packages: wireguard-tools is packaged in every supported release; the
    # kernel module ships with the distro kernel.
    apt_refresh
    preflight_packages wireguard-tools
    apt_install wireguard-tools

    if pkg_available qrencode; then
        apt_install qrencode
    else
        warn "qrencode is not available here; QR codes will be disabled."
    fi

    wg_create_server

    systemctl enable "$(wg_unit)" >&2 || die "Could not enable $(wg_unit)."
    systemctl start "$(wg_unit)" >&2 || die "Could not start $(wg_unit); see: journalctl -u $(wg_unit)"
    fw_open "$VPNBOX_WG_PORT" udp wireguard
    nat_add "$VPNBOX_WG_SUBNET"
    registry_add_port wireguard udp "$VPNBOX_WG_PORT"
    registry_add_subnet wireguard "$VPNBOX_WG_SUBNET"
    wg_settings_save

    fw_warn_provider "UDP ${VPNBOX_WG_PORT}"

    info ""
    log "WireGuard is running."
    info "Create a client profile with:  add-client laptop"
    return 0
}

# wg_registry_check -- shared preflight against the registry and the host.
wg_registry_check() {
    registry_init
    check_port "$VPNBOX_WG_PORT" udp wireguard \
        || die "Port UDP/${VPNBOX_WG_PORT} is not available."
    check_subnet "$VPNBOX_WG_SUBNET" wireguard \
        || die "Subnet ${VPNBOX_WG_SUBNET} is not available."
}

# wg_create_server -- keys, config, backup bookkeeping.
wg_create_server() {
    local priv cfg
    cfg="$(wg_conf)"

    ensure_dir "$VPNBOX_WG_DIR" 0700
    ensure_dir "$(wg_keys_dir)" 0700
    ensure_dir "$VPNBOX_WG_CLIENT_DIR" 0700
    ensure_dir "$VPNBOX_WG_STATE" 0700

    if [[ -e "$cfg" ]]; then
        warn "${cfg} already exists; backing it up before replacing."
        remember_file "$cfg" >/dev/null
        pristine_backup "$cfg" >/dev/null
    else
        remember_absent "$cfg"
    fi

    wg_gen_keypair
    priv="$WG_PRIV"
    printf '%s\n' "$priv" | write_file "$(wg_keys_dir)/server.key" 0600

    wg_render_full_server "$priv" | write_file "$cfg" 0600
    chmod 0600 -- "$cfg"
    on_failure wg_rollback
}

# wg_rollback -- undo a failed install (trap target; must never fail).
wg_rollback() {
    systemctl stop "$(wg_unit)" >/dev/null 2>&1 || true
    systemctl disable "$(wg_unit)" >/dev/null 2>&1 || true
    fw_close "$VPNBOX_WG_PORT" udp || true
    nat_del "$VPNBOX_WG_SUBNET" || true
    registry_del_port wireguard "$VPNBOX_WG_PORT" udp || true
    registry_del_subnet wireguard "$VPNBOX_WG_SUBNET" || true
    rollback
    return 0
}

# wg_renew_server_key -- WireGuard has no PKI; this rotates the server key,
# so every client profile must then be re-issued.
wg_renew_server_key() {
    local priv tmp
    wg_installed || die "WireGuard is not installed."
    warn "Rotating the server key. Every existing client profile must be re-issued."
    if vpnbox_interactive && [[ "$(ask_yes_no "Continue?" n)" != "yes" ]]; then
        return 0
    fi
    wg_gen_keypair
    priv="$WG_PRIV"
    printf '%s\n' "$priv" | write_file "$(wg_keys_dir)/server.key" 0600
    tmp="$(mktemp "${VPNBOX_WG_DIR}/.wg.XXXXXX")"
    wg_render_full_server "$priv" | write_file "$tmp" 0600
    chmod 0600 -- "$tmp"
    mv -f -- "$tmp" "$(wg_conf)"
    wg_reload
    log "Server key rotated."
}

# wg_uninstall -- remove everything this module created.
wg_uninstall() {
    require_root
    wg_installed || die "WireGuard is not installed."
    if vpnbox_interactive; then
        warn "This removes WireGuard, its configuration and all client profiles."
        [[ "$(ask_yes_no "Uninstall WireGuard?" n)" == "yes" ]] || return 0
    fi

    systemctl stop "$(wg_unit)" >/dev/null 2>&1 || true
    systemctl disable "$(wg_unit)" >/dev/null 2>&1 || true

    local port subnet
    if [[ -r "$(wg_settings_file)" ]]; then
        # shellcheck source=/dev/null
        . "$(wg_settings_file)"
    fi
    port="${VPNBOX_WG_PORT:-$VPNBOX_WG_DEFAULT_PORT}"
    subnet="${VPNBOX_WG_SUBNET:-$VPNBOX_WG_DEFAULT_SUBNET}"

    fw_close "$port" udp || true
    nat_del "$subnet" || true
    registry_del_port wireguard "$port" udp || true
    registry_del_subnet wireguard "$subnet" || true

    ip link delete dev "$VPNBOX_WG_IFACE" >/dev/null 2>&1 || true

    if [[ -e "$(wg_conf)" ]]; then
        rm -f -- "$(wg_conf)"
    fi
    safe_rm_rf "$VPNBOX_WG_CLIENT_DIR" "$VPNBOX_ETC" \
        || warn "Could not remove ${VPNBOX_WG_CLIENT_DIR}."
    safe_rm_rf "$VPNBOX_WG_STATE" "$VPNBOX_STATE" \
        || warn "Could not remove ${VPNBOX_WG_STATE}."

    if ! apt-get remove -y --purge wireguard-tools </dev/null >&2; then
        warn "wireguard-tools could not be removed with apt; leaving the package."
    fi

    log "WireGuard uninstalled."
    info "Backups of files that were replaced live in ${VPNBOX_BACKUP_DIR}."
    return 0
}

# wg_print_config -- complete server config on stdout. When the server is
# installed this is the live file; otherwise it is rendered from the saved
# settings (or the defaults) without touching the system, so CI can validate
# it with `wg-quick strip`. The throwaway key below is 32 zero bytes in
# base64 -- valid WireGuard key material, used only for parsing.
wg_print_config() {
    local priv
    if [[ -r "$(wg_conf)" ]]; then
        cat "$(wg_conf)"
        return 0
    fi
    wg_settings_load || true
    VPNBOX_WG_PORT="${VPNBOX_WG_PORT:-$VPNBOX_WG_DEFAULT_PORT}"
    VPNBOX_WG_SUBNET="${VPNBOX_WG_SUBNET:-$VPNBOX_WG_DEFAULT_SUBNET}"
    VPNBOX_WG_MTU="${VPNBOX_WG_MTU:-$VPNBOX_WG_DEFAULT_MTU}"
    VPNBOX_DNS="${VPNBOX_DNS:-1.1.1.1, 1.0.0.1}"
    VPNBOX_WG_IPV6="${VPNBOX_WG_IPV6:-}"
    is_ipv4_cidr "$VPNBOX_WG_SUBNET" || die "Subnet must be an IPv4 CIDR."
    if command_exists wg; then
        priv="$(wg genkey)"
    else
        priv="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    fi
    wg_render_full_server "$priv"
}

# wg_dispatch -- module entry point; $1 is the subcommand.
wg_dispatch() {
    local cmd="${1:-menu}"
    shift || true
    case "$cmd" in
        install)        wg_install ;;
        add-client)     [[ $# -ge 1 ]] || die "Usage: add-client NAME"
                        wg_settings_load || wg_resolve_settings
                        wg_add_client "$1" ;;
        remove-client)  [[ $# -ge 1 ]] || die "Usage: remove-client NAME"
                        wg_settings_load || true
                        wg_del_client "$1" ;;
        list-clients)   wg_settings_load || true
                        wg_list_clients ;;
        show-client)    [[ $# -ge 1 ]] || die "Usage: show-client NAME"
                        wg_show_client "$1" ;;
        show-qr)        [[ $# -ge 1 ]] || die "Usage: show-qr NAME"
                        wg_show_qr "$1" ;;
        status)         wg_settings_load || true
                        wg_status ;;
        print-config)   wg_print_config ;;
        renew-server-key) wg_settings_load || wg_resolve_settings
                        wg_renew_server_key ;;
        uninstall)      wg_uninstall ;;
        menu)           wg_menu ;;
        *)              die "Unknown WireGuard subcommand: ${cmd} (see --help)" ;;
    esac
}

# wg_menu -- management menu, shown when called with no arguments and the
# module is already installed.
wg_menu() {
    local choice
    wg_settings_load || true
    while true; do
        clear_screen
        printf '%s\n' "${C_BOLD}WireGuard${C_OFF}" >&2
        printf '%s\n' \
            "  1) status" \
            "  2) add client" \
            "  3) remove client" \
            "  4) list clients" \
            "  5) show client config / QR" \
            "  6) renew server key" \
            "  7) uninstall" \
            "  0) back" >&2
        printf 'Choose: ' >&2
        read -r choice || return 0
        case "$choice" in
            1) wg_status ;;
            2) wg_prompt_add_client ;;
            3) wg_prompt_remove_client ;;
            4) wg_list_clients ;;
            5) wg_prompt_show_client ;;
            6) wg_renew_server_key ;;
            7) wg_uninstall; return 0 ;;
            0|"") return 0 ;;
            *) warn "Invalid choice." ;;
        esac
        pause_for_enter
    done
}

wg_prompt_add_client() {
    local name
    [[ -t 0 ]] || die "In non-interactive mode pass the name: add-client NAME"
    name="$(ask "Client name" "")"
    [[ -n "$name" ]] || { warn "Empty name; nothing done."; return 0; }
    wg_add_client "$name"
}

wg_prompt_remove_client() {
    local name
    [[ -t 0 ]] || die "In non-interactive mode pass the name: remove-client NAME"
    wg_list_clients
    name="$(ask "Client to remove" "")"
    [[ -n "$name" ]] || { warn "Empty name; nothing done."; return 0; }
    [[ "$(ask_yes_no "Remove client '${name}'?" n)" == "yes" ]] || return 0
    wg_del_client "$name"
}

wg_prompt_show_client() {
    local name
    wg_list_clients
    name="$(ask "Client to show" "")"
    [[ -n "$name" ]] || return 0
    wg_show_client "$name"
    if [[ -t 1 && "$(ask_yes_no "Show a QR code as well?" n)" == "yes" ]]; then
        wg_show_qr "$name"
    fi
}

module_register wireguard "WireGuard" "Modern, fast UDP VPN managed by wg-quick" wg
