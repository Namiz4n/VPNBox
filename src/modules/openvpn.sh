# shellcheck shell=bash
# VPNBox module -- OpenVPN.
#
# Written from the OpenVPN 2.6 reference manual, openvpn(8) and the unit
# files shipped by Debian/Ubuntu (verified from the packages: the
# openvpn-server@.service template runs
#   openvpn --status %t/openvpn-server/status-%i.log --config %i.conf
# with WorkingDirectory=/etc/openvpn/server, so /etc/openvpn/server/NAME.conf
# is started by `systemctl start openvpn-server@NAME`).
#
# PKI: created with openssl only (no easy-rsa): EC P-256 keys, a private CA,
# a CRL kept in the CA database so revocation is immediate. tls-crypt hides
# and authenticates the control channel.
#
# Two server instances run at the same time:
#   udp  -- /etc/openvpn/server/vpnbox-udp.conf   port 1194  subnet 10.8.0.0/24
#   tcp  -- /etc/openvpn/server/vpnbox-tcp.conf   port 8443  subnet 10.8.1.0/24
# One client profile lists both remotes: UDP first, TCP as the fallback
# (the manual documents multiple `remote` lines being tried in order).
# --only udp|tcp limits a profile to one instance.

# Every path is overridable: the test suite (and the per-release CI matrix)
# redirects the whole set into a scratch prefix so nothing touches /etc.
VPNBOX_OVPN_DIR="${VPNBOX_OVPN_DIR:-/etc/openvpn/server}"
VPNBOX_OVPN_PKI="${VPNBOX_OVPN_PKI:-${VPNBOX_ETC}/openvpn/pki}"
VPNBOX_OVPN_CLIENT_DIR="${VPNBOX_OVPN_CLIENT_DIR:-${VPNBOX_ETC}/openvpn/clients}"
VPNBOX_OVPN_STATE="${VPNBOX_OVPN_STATE:-${VPNBOX_STATE}/openvpn}"
VPNBOX_OVPN_TLS_DIR="${VPNBOX_OVPN_TLS_DIR:-/etc/openvpn}"
VPNBOX_OVPN_IFACE_UDP="${VPNBOX_OVPN_IFACE_UDP:-vpnbox-udp}"
VPNBOX_OVPN_IFACE_TCP="${VPNBOX_OVPN_IFACE_TCP:-vpnbox-tcp}"
VPNBOX_OVPN_PORT_UDP="${VPNBOX_OVPN_PORT_UDP:-1194}"
VPNBOX_OVPN_PORT_TCP="${VPNBOX_OVPN_PORT_TCP:-8443}"
VPNBOX_OVPN_SUBNET_UDP="${VPNBOX_OVPN_SUBNET_UDP:-10.8.0.0/24}"
VPNBOX_OVPN_SUBNET_TCP="${VPNBOX_OVPN_SUBNET_TCP:-10.8.1.0/24}"
VPNBOX_OVPN_DAYS=3650

ovpn_pki()       { printf '%s' "$VPNBOX_OVPN_PKI"; }
ovpn_ca_crt()    { printf '%s/ca.crt' "$(ovpn_pki)"; }
ovpn_ca_key()    { printf '%s/ca.key' "$(ovpn_pki)"; }
ovpn_server_crt(){ printf '%s/server.crt' "$(ovpn_pki)"; }
ovpn_server_key(){ printf '%s/server.key' "$(ovpn_pki)"; }
ovpn_tls_crypt(){ printf '%s/vpnbox-tls-crypt.key' "$VPNBOX_OVPN_TLS_DIR"; }
ovpn_crl()       { printf '%s/crl.pem' "$(ovpn_pki)"; }
ovpn_conf()      { printf '%s/%s.conf' "$VPNBOX_OVPN_DIR" "$1"; }
ovpn_unit()      { printf 'openvpn-server@%s.service' "$1"; }

# ovpn_installed -- our PKI and at least the UDP config exist.
ovpn_installed() {
    [[ -r "$(ovpn_ca_crt)" ]] && [[ -r "$(ovpn_conf "$VPNBOX_OVPN_IFACE_UDP")" ]]
}

# ovpn_write_ca_config -- openssl ca(1)-style configuration.
ovpn_write_ca_config() {
    local dir
    dir="$(ovpn_pki)"
    write_file "${dir}/openssl.cnf" 0600 <<EOF
# Managed by VPNBox. Used with: openssl ca -config openssl.cnf ...
[ca]
default_ca = VPNBOX

[VPNBOX]
dir               = ${dir}
database          = \$dir/index.txt
new_certs_dir     = \$dir/newcerts
certificate       = \$dir/ca.crt
serial            = \$dir/serial
crlnumber         = \$dir/crlnumber
private_key       = \$dir/ca.key
default_md        = sha256
default_days      = ${VPNBOX_OVPN_DAYS}
default_crl_days  = ${VPNBOX_OVPN_DAYS}
policy            = policy_vpnbox
unique_subject    = no

[policy_vpnbox]
commonName = supplied

[server_ext]
basicConstraints     = critical,CA:FALSE
keyUsage             = critical,digitalSignature
extendedKeyUsage     = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid

[client_ext]
basicConstraints     = critical,CA:FALSE
keyUsage             = critical,digitalSignature
extendedKeyUsage     = clientAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
    ensure_dir "${dir}/newcerts" 0700
    [[ -e "${dir}/index.txt" ]] || : >"${dir}/index.txt"
    [[ -e "${dir}/serial" ]]    || printf '1000\n' >"${dir}/serial"
    [[ -e "${dir}/crlnumber" ]] || printf '1000\n' >"${dir}/crlnumber"
}

# ovpn_init_pki -- CA, server cert, tls-crypt key, CRL.
ovpn_init_pki() {
    local dir
    dir="$(ovpn_pki)"
    ensure_dir "$dir" 0700
    ensure_dir "${dir}/newcerts" 0700

    # CA key + self-signed CA cert (basic constraints: CA:TRUE).
    openssl ecparam -name prime256v1 -genkey -noout -out "$(ovpn_ca_key)" 2>/dev/null \
        || die "openssl could not generate the CA key."
    chmod 0600 "$(ovpn_ca_key)"
    # shellcheck disable=SC2016  # -subj wants a literal /CN=...
    openssl req -x509 -new -key "$(ovpn_ca_key)" -sha256 -days "$VPNBOX_OVPN_DAYS" \
        -subj "/CN=VPNBox CA" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -out "$(ovpn_ca_crt)" 2>/dev/null \
        || die "openssl could not create the CA certificate."
    chmod 0644 "$(ovpn_ca_crt)"
    ovpn_write_ca_config

    # Server key + certificate signed by the CA (serverAuth usage).
    openssl ecparam -name prime256v1 -genkey -noout -out "$(ovpn_server_key)" 2>/dev/null
    chmod 0600 "$(ovpn_server_key)"
    # shellcheck disable=SC2016
    openssl req -new -key "$(ovpn_server_key)" -subj "/CN=vpnbox-server" \
        -out "${dir}/server.csr" 2>/dev/null
    openssl ca -config "${dir}/openssl.cnf" -batch -notext \
        -in "${dir}/server.csr" -out "$(ovpn_server_crt)" \
        -extensions server_ext >&2 2>/dev/null \
        || die "openssl ca could not sign the server certificate."
    chmod 0644 "$(ovpn_server_crt)"

    # tls-crypt key: openvpn(8) 2.6 form `--genkey secret FILE`.
    openvpn --genkey secret "$(ovpn_tls_crypt)" 2>/dev/null \
        || die "openvpn --genkey secret failed."
    chmod 0600 "$(ovpn_tls_crypt)"

    openssl ca -config "${dir}/openssl.cnf" -gencrl -out "$(ovpn_crl)" >&2 2>/dev/null \
        || die "openssl ca could not generate the CRL."
    chmod 0644 "$(ovpn_crl)"
}

# ovpn_next_client_serial -- last serial issued to a client, from index.txt.
ovpn_get_setting() {
    local key="$1" f
    f="${VPNBOX_OVPN_STATE}/settings.env"
    [[ -r "$f" ]] || return 0
    # shellcheck source=/dev/null
    ( . "$f"; printf '%s' "${!key:-}" )
}

# ovpn_resolve_settings -- parameters for the two instances.
ovpn_resolve_settings() {
    local cand

    if ! check_port "$VPNBOX_OVPN_PORT_UDP" udp openvpn; then
        cand="$(suggest_port "$VPNBOX_OVPN_PORT_UDP" udp openvpn || true)"
        [[ -n "$cand" ]] || die "No free UDP port near ${VPNBOX_OVPN_PORT_UDP}; pass --port-udp."
        warn "UDP/${VPNBOX_OVPN_PORT_UDP} is taken; next free: ${cand}."
        if vpnbox_interactive && [[ "$(ask_yes_no "Use UDP ${cand}?" y)" == "yes" ]]; then
            VPNBOX_OVPN_PORT_UDP="$cand"
        else
            die "Pass --port-udp to choose another port."
        fi
    fi
    if ! check_port "$VPNBOX_OVPN_PORT_TCP" tcp openvpn; then
        cand="$(suggest_port "$VPNBOX_OVPN_PORT_TCP" tcp openvpn || true)"
        [[ -n "$cand" ]] || die "No free TCP port near ${VPNBOX_OVPN_PORT_TCP}; pass --port-tcp."
        warn "TCP/${VPNBOX_OVPN_PORT_TCP} is taken; next free: ${cand}."
        if vpnbox_interactive && [[ "$(ask_yes_no "Use TCP ${cand}?" y)" == "yes" ]]; then
            VPNBOX_OVPN_PORT_TCP="$cand"
        else
            die "Pass --port-tcp to choose another port."
        fi
    fi

    check_subnet "$VPNBOX_OVPN_SUBNET_UDP" openvpn || die "Subnet ${VPNBOX_OVPN_SUBNET_UDP} is not usable."
    check_subnet "$VPNBOX_OVPN_SUBNET_TCP" openvpn || die "Subnet ${VPNBOX_OVPN_SUBNET_TCP} is not usable."
    cidr_overlap "$VPNBOX_OVPN_SUBNET_UDP" "$VPNBOX_OVPN_SUBNET_TCP" \
        && die "The UDP and TCP client subnets must differ."

    resolve_public_address
}

# ovpn_render_server IFACE -- instance config on stdout.
#   $1 = vpnbox-udp | vpnbox-tcp
# Paths are parameterised so the test suite can render a config that points
# at a scratch PKI (VPNBOX_OVPN_PKI=/tmp/... and so on).
ovpn_render_server() {
    local iface="$1" proto port subnet
    case "$iface" in
        "$VPNBOX_OVPN_IFACE_UDP") proto=udp;  port="$VPNBOX_OVPN_PORT_UDP"; subnet="$VPNBOX_OVPN_SUBNET_UDP" ;;
        "$VPNBOX_OVPN_IFACE_TCP") proto=tcp;  port="$VPNBOX_OVPN_PORT_TCP"; subnet="$VPNBOX_OVPN_SUBNET_TCP" ;;
        *) die "ovpn_render_server: unknown instance ${iface}" ;;
    esac

    cat <<EOF
# Managed by VPNBox -- OpenVPN 2.6 server instance: ${iface}
# Options: OpenVPN 2.6 reference manual, openvpn(8) 2.6.

port ${port}
proto ${proto}
dev tun
topology subnet
server ${subnet%/*} $(ovpn_netmask "$subnet")

ca   $(ovpn_ca_crt)
cert $(ovpn_server_crt)
key  $(ovpn_server_key)
dh none
tls-crypt $(ovpn_tls_crypt)
crl-verify $(ovpn_crl)

# Modern AEAD ciphers only; CHACHA20-POLY1305 is included as optional so
# older builds still negotiate AES-GCM. tls-version-min 1.2 refuses TLS 1.0/1.1.
data-ciphers AES-256-GCM:AES-128-GCM:?CHACHA20-POLY1305
tls-version-min 1.2

keepalive 10 60
persist-key
persist-tun


status ${VPNBOX_OVPN_DIR}/${iface}.status
verb 3
mute 20
EOF
    # Forced-tunnel route and DNS are pushed to the client.
    cat <<'EOF'
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 1.0.0.1"
EOF
}

# ovpn_netmask CIDR -- dotted-quad netmask for the `server` directive.
ovpn_netmask() {
    local prefix
    prefix="$(cidr_prefix_len "$1")"
    local mask=0
    if ((10#$prefix > 0)); then mask=$(( (0xFFFFFFFF << (32 - 10#$prefix)) & 0xFFFFFFFF )); fi
    printf '%d.%d.%d.%d' $(( (mask >> 24) & 255 )) $(( (mask >> 16) & 255 )) \
        $(( (mask >> 8) & 255 )) $(( mask & 255 ))
}

# ovpn_render_client NAME [ONLY] -- one .ovpn with inline material and
# both remotes (UDP first, TCP as fallback). ONLY=udp|tcp limits it.
ovpn_render_client() {
    local name="$1" profile_only="${2:-both}" pki
    pki="$(ovpn_pki)"
    cat <<EOF
# ${name} -- OpenVPN client profile generated by VPNBox
# Contains the client private key; keep it private.
client
dev tun
remote-cert-tls server
tls-version-min 1.2
data-ciphers AES-256-GCM:AES-128-GCM:?CHACHA20-POLY1305
nobind
persist-key
persist-tun
verb 3
EOF
    local host="${VPNBOX_DOMAIN:-$PUBLIC_ADDRESS}"
    if [[ "$profile_only" == "both" || "$profile_only" == "udp" ]]; then
        cat <<EOF
# UDP first (preferred); TCP is the fallback when UDP is blocked.
remote ${host} ${VPNBOX_OVPN_PORT_UDP} udp
EOF
    fi
    if [[ "$profile_only" == "both" || "$profile_only" == "tcp" ]]; then
        cat <<EOF
# TCP fallback on ${VPNBOX_OVPN_PORT_TCP}.
remote ${host} ${VPNBOX_OVPN_PORT_TCP} tcp
EOF
    fi
    cat <<EOF
<ca>
$(cat "$pki/ca.crt")
</ca>
<cert>
$(openssl x509 -in "$pki/clients/${name}.crt")
</cert>
<key>
$(cat "$pki/clients/${name}.key")
</key>
<tls-crypt>
$(cat "$(ovpn_tls_crypt)")
</tls-crypt>
EOF
}

# ovpn_client_dir -- per-client pieces live here.
ovpn_client_dir() { printf '%s' "$VPNBOX_OVPN_CLIENT_DIR"; }

# ovpn_add_client NAME [--only udp|tcp]
ovpn_add_client() {
    local name="$1" only="${2:-both}" dir
    validate_client_name "$name"
    ovpn_installed || die "OpenVPN is not installed."
    [[ -e "${VPNBOX_OVPN_CLIENT_DIR}/${name}.ovpn" ]] \
        && die "Client '${name}' already exists."

    ensure_dir "$VPNBOX_OVPN_CLIENT_DIR" 0700
    dir="$(ovpn_pki)/clients"
    ensure_dir "$dir" 0700

    openssl ecparam -name prime256v1 -genkey -noout -out "${dir}/${name}.key" 2>/dev/null
    chmod 0600 "${dir}/${name}.key"
    # shellcheck disable=SC2016
    openssl req -new -key "${dir}/${name}.key" -subj "/CN=${name}" \
        -out "${dir}/${name}.csr" 2>/dev/null
    openssl ca -config "$(ovpn_pki)/openssl.cnf" -batch -notext \
        -in "${dir}/${name}.csr" -out "${dir}/${name}.crt" \
        -extensions client_ext >&2 2>/dev/null \
        || die "openssl ca could not sign the certificate for '${name}'."
    chmod 0644 "${dir}/${name}.crt"

    # Client addresses come from each instance's own pool; a fixed-address
    # CCD variant is not implemented.
    ovpn_render_client "$name" "$only" \
        | write_file "${VPNBOX_OVPN_CLIENT_DIR}/${name}.ovpn" 0600
    log "Client '${name}' added: ${VPNBOX_OVPN_CLIENT_DIR}/${name}.ovpn"
}

# ovpn_del_client NAME -- revoke (CRL) + remove files.
ovpn_del_client() {
    local name="$1" dir
    dir="$(ovpn_pki)/clients"
    [[ -e "${dir}/${name}.crt" ]] || die "No such client: ${name}"
    if [[ -e "${VPNBOX_OVPN_CLIENT_DIR}/${name}.ovpn" ]]; then
        rm -f -- "${VPNBOX_OVPN_CLIENT_DIR}/${name}.ovpn"
    fi
    # openssl ca -revoke adds the serial to index.txt, then regenerate CRL.
    openssl ca -config "$(ovpn_pki)/openssl.cnf" -revoke "${dir}/${name}.crt" >&2 2>/dev/null \
        || die "Could not revoke the certificate for '${name}'."
    openssl ca -config "$(ovpn_pki)/openssl.cnf" -gencrl -out "$(ovpn_crl)" >&2 2>/dev/null \
        || die "Could not regenerate the CRL."
    chmod 0644 "$(ovpn_crl)"
    rm -f -- "${dir}/${name}.key" "${dir}/${name}.crt" "${dir}/${name}.csr" \
        "${dir}/${name}.req" 2>/dev/null || true
    # A revoked client must be dropped from the instance status/pool at the
    # next connection; the CRL check happens per handshake, so no restart.
    log "Client '${name}' revoked. Existing connections drop at their next handshake."
}

# ovpn_list_clients -- all certificates not marked R in the CA database.
ovpn_list_clients() {
    local db
    db="$(ovpn_pki)/index.txt"
    if [[ ! -s "$db" ]]; then
        info "No OpenVPN clients yet."
        return 0
    fi
    printf '%-22s %-8s %-10s %s\n' CLIENT STATUS SERIAL EXPIRES >&2
    # Fields: status  expires  revoked-at  serial  unknown  subject-CN
    awk -F'\t' '{
        printf "%-22s %-8s %-10s %s\n", $6, ($1 == "V" ? "valid" : "revoked"), $4, $2
    }' "$db" >&2
    return 0
}

ovpn_show_client() {
    local name="$1" file
    file="${VPNBOX_OVPN_CLIENT_DIR}/${name}.ovpn"
    [[ -r "$file" ]] || die "No profile for '${name}' (looked in ${file})."
    [[ -t 1 ]] && warn "The next lines contain the client's private key."
    cat "$file"
}

ovpn_show_qr() {
    local name="$1" file
    file="${VPNBOX_OVPN_CLIENT_DIR}/${name}.ovpn"
    [[ -r "$file" ]] || die "No profile for '${name}'."
    if command_exists qrencode; then
        qrencode -t ansiutf8 <"$file"
    else
        warn "qrencode is not installed; showing the profile text instead."
        cat "$file"
    fi
}

# ovpn_status
ovpn_status() {
    local iface
    printf 'OpenVPN instances:\n' >&2
    for iface in "$VPNBOX_OVPN_IFACE_UDP" "$VPNBOX_OVPN_IFACE_TCP"; do
        local state="inactive"
        service_active "$(ovpn_unit "$iface")" && state="active"
        printf '  %-12s %-10s config: %s\n' "$iface" "$state" "$(ovpn_conf "$iface")" >&2
    done
    info "Ports: UDP/${VPNBOX_OVPN_PORT_UDP}, TCP/${VPNBOX_OVPN_PORT_TCP}"
    info "Subnets: ${VPNBOX_OVPN_SUBNET_UDP} (udp), ${VPNBOX_OVPN_SUBNET_TCP} (tcp)"
    ovpn_list_clients
}

# ovpn_renew_server_cert -- sign a fresh server certificate with the same CA.
ovpn_renew_server_cert() {
    local dir
    ovpn_installed || die "OpenVPN is not installed."
    if vpnbox_interactive && [[ "$(ask_yes_no "Renew the server certificate?" y)" != "yes" ]]; then
        return 0
    fi
    dir="$(ovpn_pki)"
    openssl ecparam -name prime256v1 -genkey -noout -out "${dir}/server-new.key" 2>/dev/null
    chmod 0600 "${dir}/server-new.key"
    # shellcheck disable=SC2016
    openssl req -new -key "${dir}/server-new.key" -subj "/CN=vpnbox-server" \
        -out "${dir}/server-new.csr" 2>/dev/null
    openssl ca -config "${dir}/openssl.cnf" -batch -notext \
        -in "${dir}/server-new.csr" -out "${dir}/server-new.crt" \
        -extensions server_ext >&2 2>/dev/null \
        || die "openssl ca could not sign the new server certificate."
    mv -f "${dir}/server-new.key" "$(ovpn_server_key)"
    mv -f "${dir}/server-new.crt" "$(ovpn_server_crt)"
    rm -f "${dir}/server-new.csr"
    chmod 0600 "$(ovpn_server_key)"
    chmod 0644 "$(ovpn_server_crt)"
    systemctl restart "$(ovpn_unit "$VPNBOX_OVPN_IFACE_UDP")" >&2 || warn "UDP instance did not restart."
    systemctl restart "$(ovpn_unit "$VPNBOX_OVPN_IFACE_TCP")" >&2 || warn "TCP instance did not restart."
    log "Server certificate renewed; clients need no change (same CA)."
}

# ovpn_settings_save / ovpn_settings_load
ovpn_settings_file() { printf '%s/settings.env' "$VPNBOX_OVPN_STATE"; }

ovpn_settings_save() {
    ensure_dir "$VPNBOX_OVPN_STATE" 0700
    {
        printf 'VPNBOX_OVPN_PORT_UDP=%q\n' "$VPNBOX_OVPN_PORT_UDP"
        printf 'VPNBOX_OVPN_PORT_TCP=%q\n' "$VPNBOX_OVPN_PORT_TCP"
        printf 'VPNBOX_OVPN_SUBNET_UDP=%q\n' "$VPNBOX_OVPN_SUBNET_UDP"
        printf 'VPNBOX_OVPN_SUBNET_TCP=%q\n' "$VPNBOX_OVPN_SUBNET_TCP"
        printf 'PUBLIC_ADDRESS=%q\n' "$PUBLIC_ADDRESS"
    } | write_file "$(ovpn_settings_file)" 0600
}

ovpn_settings_load() {
    local f
    f="$(ovpn_settings_file)"
    [[ -r "$f" ]] || return 1
    # shellcheck source=/dev/null
    . "$f"
    return 0
}

# ovpn_install -- guided install of both instances.
ovpn_install() {
    require_root
    detect_os

    if ovpn_installed; then
        info "OpenVPN is already installed (PKI: $(ovpn_pki))."
        return 0
    fi

    registry_init
    ovpn_resolve_settings
    info "OpenVPN plan:"
    info "  UDP instance: port ${VPNBOX_OVPN_PORT_UDP}, subnet ${VPNBOX_OVPN_SUBNET_UDP} ($(ovpn_unit "$VPNBOX_OVPN_IFACE_UDP"))"
    info "  TCP instance: port ${VPNBOX_OVPN_PORT_TCP}, subnet ${VPNBOX_OVPN_SUBNET_TCP} ($(ovpn_unit "$VPNBOX_OVPN_IFACE_TCP"))"
    info "  public:       ${PUBLIC_ADDRESS}"
    info "  PKI:          EC P-256, private CA, CRL, tls-crypt"
    if vpnbox_interactive && [[ "$(ask_yes_no "Proceed with installation?" y)" != "yes" ]]; then
        die "Aborted."
    fi

    vpnbox_stop_before_changes

    apt_refresh
    preflight_packages openvpn openssl qrencode
    apt_install openvpn openssl qrencode

    ovpn_create_all

    local iface
    for iface in "$VPNBOX_OVPN_IFACE_UDP" "$VPNBOX_OVPN_IFACE_TCP"; do
        systemctl enable "$(ovpn_unit "$iface")" >&2 \
            || die "Could not enable $(ovpn_unit "$iface")."
        systemctl restart "$(ovpn_unit "$iface")" >&2 \
            || die "Could not start $(ovpn_unit "$iface"); check: journalctl -u $(ovpn_unit "$iface")"
    done

    fw_open "$VPNBOX_OVPN_PORT_UDP" udp openvpn
    fw_open "$VPNBOX_OVPN_PORT_TCP" tcp openvpn
    nat_add "$VPNBOX_OVPN_SUBNET_UDP"
    nat_add "$VPNBOX_OVPN_SUBNET_TCP"
    registry_add_port openvpn udp "$VPNBOX_OVPN_PORT_UDP"
    registry_add_port openvpn tcp "$VPNBOX_OVPN_PORT_TCP"
    registry_add_subnet openvpn "$VPNBOX_OVPN_SUBNET_UDP"
    registry_add_subnet openvpn "$VPNBOX_OVPN_SUBNET_TCP"
    ovpn_settings_save

    fw_warn_provider "UDP ${VPNBOX_OVPN_PORT_UDP}" "TCP ${VPNBOX_OVPN_PORT_TCP}"
    log "OpenVPN is running (UDP + TCP)."
    info "Create a profile with:  add-client laptop"
}

# ovpn_create_all -- PKI and the two server configs.
ovpn_create_all() {
    ensure_dir "$VPNBOX_OVPN_DIR" 0755
    ensure_dir "$VPNBOX_OVPN_CLIENT_DIR" 0700
    ensure_dir "$VPNBOX_OVPN_STATE" 0700

    local iface cfg
    for iface in "$VPNBOX_OVPN_IFACE_UDP" "$VPNBOX_OVPN_IFACE_TCP"; do
        cfg="$(ovpn_conf "$iface")"
        if [[ -e "$cfg" ]]; then
            remember_file "$cfg" >/dev/null
            pristine_backup "$cfg" >/dev/null
        else
            remember_absent "$cfg"
        fi
    done

    ovpn_init_pki
    for iface in "$VPNBOX_OVPN_IFACE_UDP" "$VPNBOX_OVPN_IFACE_TCP"; do
        ovpn_render_server "$iface" | write_file "$(ovpn_conf "$iface")" 0600
        chmod 0600 -- "$(ovpn_conf "$iface")"
    done
    on_failure ovpn_rollback
}

# ovpn_rollback
ovpn_rollback() {
    local iface
    for iface in "$VPNBOX_OVPN_IFACE_UDP" "$VPNBOX_OVPN_IFACE_TCP"; do
        systemctl stop "$(ovpn_unit "$iface")" >/dev/null 2>&1 || true
        systemctl disable "$(ovpn_unit "$iface")" >/dev/null 2>&1 || true
    done
    fw_close "$VPNBOX_OVPN_PORT_UDP" udp || true
    fw_close "$VPNBOX_OVPN_PORT_TCP" tcp || true
    nat_del "$VPNBOX_OVPN_SUBNET_UDP" || true
    nat_del "$VPNBOX_OVPN_SUBNET_TCP" || true
    registry_del_port openvpn "$VPNBOX_OVPN_PORT_UDP" udp || true
    registry_del_port openvpn "$VPNBOX_OVPN_PORT_TCP" tcp || true
    registry_del_subnet openvpn "$VPNBOX_OVPN_SUBNET_UDP" || true
    registry_del_subnet openvpn "$VPNBOX_OVPN_SUBNET_TCP" || true
    rollback
    return 0
}

# ovpn_uninstall
ovpn_uninstall() {
    require_root
    ovpn_installed || die "OpenVPN is not installed."
    if vpnbox_interactive; then
        warn "This removes both OpenVPN instances, the PKI and all client profiles."
        [[ "$(ask_yes_no "Uninstall OpenVPN?" n)" == "yes" ]] || return 0
    fi

    local iface port_udp port_tcp sub_udp sub_tcp
    if ovpn_settings_load; then :; fi
    port_udp="${VPNBOX_OVPN_PORT_UDP:-1194}"
    port_tcp="${VPNBOX_OVPN_PORT_TCP:-8443}"
    sub_udp="${VPNBOX_OVPN_SUBNET_UDP:-10.8.0.0/24}"
    sub_tcp="${VPNBOX_OVPN_SUBNET_TCP:-10.8.1.0/24}"

    for iface in "$VPNBOX_OVPN_IFACE_UDP" "$VPNBOX_OVPN_IFACE_TCP"; do
        systemctl stop "$(ovpn_unit "$iface")" >/dev/null 2>&1 || true
        systemctl disable "$(ovpn_unit "$iface")" >/dev/null 2>&1 || true
        rm -f -- "${VPNBOX_OVPN_DIR:?}/${iface:?}.conf" "${VPNBOX_OVPN_DIR:?}/${iface:?}.status"
    done

    fw_close "$port_udp" udp || true
    fw_close "$port_tcp" tcp || true
    nat_del "$sub_udp" || true
    nat_del "$sub_tcp" || true
    registry_del_port openvpn "$port_udp" udp || true
    registry_del_port openvpn "$port_tcp" tcp || true
    registry_del_subnet openvpn "$sub_udp" || true
    registry_del_subnet openvpn "$sub_tcp" || true

    safe_rm_rf "$VPNBOX_OVPN_PKI" "$VPNBOX_ETC" || warn "Could not remove the PKI directory."
    safe_rm_rf "$VPNBOX_OVPN_CLIENT_DIR" "$VPNBOX_ETC" || warn "Could not remove client profiles."
    safe_rm_rf "$VPNBOX_OVPN_STATE" "$VPNBOX_STATE" || warn "Could not remove module state."
    rm -f -- "$(ovpn_tls_crypt)"
    rm -f /etc/openvpn/vpnbox-udp.conf /etc/openvpn/vpnbox-tcp.conf 2>/dev/null || true

    if ! apt-get remove -y --purge openvpn </dev/null >&2; then
        warn "openvpn could not be removed with apt; leaving the package."
    fi
    log "OpenVPN uninstalled."
}

# ovpn_print_config [udp|tcp] -- render an instance config to stdout. When
# the server is installed this is the live file; otherwise it is rendered
# from the saved settings (or the defaults), so CI can validate it without
# touching the system.
ovpn_print_config() {
    local which="${1:-udp}"
    ovpn_settings_load || true
    if [[ "$which" == "tcp" ]]; then
        if [[ -r "$(ovpn_conf "$VPNBOX_OVPN_IFACE_TCP")" ]]; then
            cat "$(ovpn_conf "$VPNBOX_OVPN_IFACE_TCP")"
            return 0
        fi
        ovpn_render_server "$VPNBOX_OVPN_IFACE_TCP"
    else
        if [[ -r "$(ovpn_conf "$VPNBOX_OVPN_IFACE_UDP")" ]]; then
            cat "$(ovpn_conf "$VPNBOX_OVPN_IFACE_UDP")"
            return 0
        fi
        ovpn_render_server "$VPNBOX_OVPN_IFACE_UDP"
    fi
}

# ovpn_dispatch
ovpn_dispatch() {
    local cmd="${1:-menu}"
    shift || true
    case "$cmd" in
        install)        ovpn_install ;;
        add-client)     [[ $# -ge 1 ]] || die "Usage: add-client NAME [--only udp|tcp]"
                        ovpn_settings_load || true
                        local only=both
                        if [[ "${2:-}" == "--only" ]]; then only="${3:-both}"; fi
                        ovpn_add_client "$1" "$only" ;;
        remove-client)  [[ $# -ge 1 ]] || die "Usage: remove-client NAME"
                        ovpn_del_client "$1" ;;
        list-clients)   ovpn_list_clients ;;
        show-client)    [[ $# -ge 1 ]] || die "Usage: show-client NAME"
                        ovpn_show_client "$1" ;;
        show-qr)        [[ $# -ge 1 ]] || die "Usage: show-qr NAME"
                        ovpn_show_qr "$1" ;;
        status)         ovpn_settings_load || true
                        ovpn_status ;;
        print-config)   ovpn_print_config "${1:-udp}" ;;
        renew-server-cert) ovpn_settings_load || true
                        ovpn_renew_server_cert ;;
        uninstall)      ovpn_uninstall ;;
        menu)           ovpn_menu ;;
        *)              die "Unknown OpenVPN subcommand: ${cmd} (see --help)" ;;
    esac
}

ovpn_menu() {
    local choice
    ovpn_settings_load || true
    while true; do
        clear_screen
        printf '%s\n' "${C_BOLD}OpenVPN${C_OFF}" >&2
        printf '%s\n' \
            "  1) status" \
            "  2) add client" \
            "  3) remove client (revoke)" \
            "  4) list clients" \
            "  5) show client config / QR" \
            "  6) renew server certificate" \
            "  7) uninstall" \
            "  0) back" >&2
        printf 'Choose: ' >&2
        read -r choice || return 0
        case "$choice" in
            1) ovpn_status ;;
            2) ovpn_prompt_add_client ;;
            3) ovpn_prompt_remove_client ;;
            4) ovpn_list_clients ;;
            5) ovpn_prompt_show_client ;;
            6) ovpn_renew_server_cert ;;
            7) ovpn_uninstall; return 0 ;;
            0|"") return 0 ;;
            *) warn "Invalid choice." ;;
        esac
        pause_for_enter
    done
}

ovpn_prompt_add_client() {
    local name
    [[ -t 0 ]] || die "In non-interactive mode pass the name: add-client NAME"
    name="$(ask "Client name" "")"
    [[ -n "$name" ]] || { warn "Empty name; nothing done."; return 0; }
    ovpn_add_client "$name" both
}

ovpn_prompt_remove_client() {
    local name
    [[ -t 0 ]] || die "In non-interactive mode pass the name: remove-client NAME"
    ovpn_list_clients
    name="$(ask "Client to revoke" "")"
    [[ -n "$name" ]] || { warn "Empty name; nothing done."; return 0; }
    [[ "$(ask_yes_no "Revoke client '${name}'?" n)" == "yes" ]] || return 0
    ovpn_del_client "$name"
}

ovpn_prompt_show_client() {
    local name
    ovpn_list_clients
    name="$(ask "Client to show" "")"
    [[ -n "$name" ]] || return 0
    ovpn_show_client "$name"
    if [[ -t 1 && "$(ask_yes_no "Show a QR code as well?" n)" == "yes" ]]; then
        ovpn_show_qr "$name"
    fi
}

module_register openvpn "OpenVPN" "TLS VPN with UDP + TCP fallback, EC PKI and tls-crypt" ovpn
