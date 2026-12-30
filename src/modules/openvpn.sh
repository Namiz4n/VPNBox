# shellcheck shell=bash
# OpenVPN (native package): openssl EC P-256 PKI, CRL revocation,
# tls-crypt, AEAD data ciphers, dual UDP+TCP instances on 1194 in one
# .ovpn profile (UDP first, TCP fallback for networks that block UDP).

ovpn_pki() { printf '%s/pki\n' "$VPNBOX_ETC_DIR/openvpn"; }
ovpn_port() { state_get openvpn port 1194; }
ovpn_ports() { printf 'udp %s\ntcp %s\n' "$(ovpn_port)" "$(ovpn_port)"; }
ovpn_status() {
  printf '  service   : udp=%s tcp=%s\n' \
    "$(systemd_is_active vpnbox-openvpn-udp.service)" \
    "$(systemd_is_active vpnbox-openvpn-tcp.service)"
  printf '  subnets   : 10.8.0.0/24 (udp), 10.8.1.0/24 (tcp)\n'
}
ovpn_restart() {
  systemd_restart vpnbox-openvpn-udp.service
  systemd_restart vpnbox-openvpn-tcp.service
}

# openssl helpers -------------------------------------------------------
ovpn_ca_cnf() {
  cat <<EOF
[ ca ]
default_ca = vpnbox_ca
[ vpnbox_ca ]
database = $(ovpn_pki)/index.txt
serial = $(ovpn_pki)/serial
new_certs_dir = $(ovpn_pki)
certificate = $(ovpn_pki)/ca.crt
private_key = $(ovpn_pki)/ca.key
default_md = sha256
policy = vpnbox_policy
copy_extensions = none
[ vpnbox_policy ]
commonName = supplied
[ req ]
distinguished_name = dn
[ dn ]
[ server_ext ]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
[ client_ext ]
basicConstraints = CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = clientAuth
EOF
}
ovpn_issue() { # name ext days
  local name="$1" ext="$2" days="$3" pki; pki="$(ovpn_pki)"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$pki/$name.key" -out "$pki/$name.csr" -subj "/CN=$name" >/dev/null 2>&1
  chmod 0600 "$pki/$name.key"
  openssl ca -batch -config "$pki/ca.cnf" -in "$pki/$name.csr" \
    -out "$pki/$name.crt" -days "$days" -extensions "$ext" >/dev/null 2>&1
  rm -f -- "$pki/$name.csr"
}
ovpn_gen_crl() {
  local pki; pki="$(ovpn_pki)"
  openssl ca -batch -config "$pki/ca.cnf" -gencrl -out "$pki/crl.pem" \
    -crldays 3650 >/dev/null 2>&1
  chmod 0644 "$pki/crl.pem"
}
ovpn_pki_init() {
  local pki; pki="$(ovpn_pki)"
  ensure_dir "$pki" 0700
  if [ -f "$pki/ca.crt" ]; then return 0; fi
  ovpn_ca_cnf | write_file "$pki/ca.cnf" 0644
  : >"$pki/index.txt"; printf '1000\n' >"$pki/serial"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -days 3650 -keyout "$pki/ca.key" -out "$pki/ca.crt" \
    -subj "/CN=VPNBox OpenVPN CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
  chmod 0600 "$pki/ca.key"
  ovpn_issue server server_ext 825
  if command -v openvpn >/dev/null 2>&1; then
    openvpn --genkey secret "$pki/tls-crypt.key" >/dev/null 2>&1
  elif is_sandbox; then
    { printf -- '-----BEGIN OpenVPN Static key V1-----\n'
      gen_password 256 | fold -w 32
      printf -- '-----END OpenVPN Static key V1-----\n'; } >"$pki/tls-crypt.key"
  else
    die "openvpn binary not found after install."
  fi
  chmod 0600 "$pki/tls-crypt.key"
  ovpn_gen_crl
}

ovpn_install() {
  local port="${OPT_PORT:-$(ovpn_port)}" dns
  valid_port "$port" || die "Invalid port: $port"
  registry_claim udp "$port" openvpn
  registry_claim tcp "$port" openvpn
  subnet_claim 10.8.0.0/24 openvpn
  subnet_claim 10.8.1.0/24 openvpn
  state_set openvpn port "$port"
  dns="${OPT_DNS:-$(state_get openvpn dns 1.1.1.1)}"
  valid_ipv4 "$dns" || die "Invalid --dns address: $dns"
  state_set openvpn dns "$dns"
  apt_install openvpn openssl qrencode
  ensure_dir "$VPNBOX_ETC_DIR/openvpn" 0750
  ensure_dir "$VPNBOX_OVPN_DIR" 0750
  ovpn_pki_init
  ovpn_render
  local proto
  for proto in udp tcp; do
    systemd_write_unit "vpnbox-openvpn-$proto.service" <<EOF
[Unit]
Description=VPNBox OpenVPN ($proto)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/sbin/openvpn --config $VPNBOX_OVPN_DIR/vpnbox-$proto.conf
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  done
  fw_open udp "$port" openvpn
  fw_open tcp "$port" openvpn
  nat_enable 10.8.0.0/24
  nat_enable 10.8.1.0/24
  systemd_enable_start vpnbox-openvpn-udp.service
  systemd_enable_start vpnbox-openvpn-tcp.service
}

ovpn_render() {
  ensure_dir "$VPNBOX_OVPN_DIR" 0750
  local pki; pki="$(ovpn_pki)"
  local proto subnet
  for proto in udp tcp; do
    if [ "$proto" = "udp" ]; then subnet="10.8.0.0"; else subnet="10.8.1.0"; fi
    rollback_track_file "$VPNBOX_OVPN_DIR/vpnbox-$proto.conf"
    {
      printf 'port %s\nproto %s\ndev tun\n' "$(ovpn_port)" "$proto"
      printf 'ca %s/ca.crt\ncert %s/server.crt\nkey %s/server.key\n' "$pki" "$pki" "$pki"
      printf 'dh none\ntls-crypt %s/tls-crypt.key\ncrl-verify %s/crl.pem\n' "$pki" "$pki"
      printf 'server %s 255.255.255.0\n' "$subnet"
      printf 'push "redirect-gateway def1 bypass-dhcp"\n'
      printf 'push "dhcp-option DNS %s"\n' "$(state_get openvpn dns 1.1.1.1)"
      printf 'data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305\n'
      printf 'auth SHA256\ntls-version-min 1.2\n'
      printf 'keepalive 10 120\npersist-key\npersist-tun\n'
      printf 'status %s/openvpn/status-%s.log 10\n' "$VPNBOX_ETC_DIR" "$proto"
      printf 'status-version 2\n'
      printf 'client-config-dir %s/openvpn/ccd\n' "$VPNBOX_ETC_DIR"
      printf 'management %s/vpnbox-openvpn-%s.sock unix\n' "$VPNBOX_RUN_DIR" "$proto"
      printf 'user nobody\ngroup nogroup\nverb 3\n'
      if [ "$proto" = "udp" ]; then printf 'explicit-exit-notify 1\n'; fi
    } | write_file "$VPNBOX_OVPN_DIR/vpnbox-$proto.conf" 0644
  done
  # The daemon drops to nobody; it must still read certs + CRL.
  chmod 0755 "$VPNBOX_ETC_DIR/openvpn" "$pki" 2>/dev/null || true
  chmod 0644 "$pki/ca.crt" "$pki/server.crt" "$pki/crl.pem" 2>/dev/null || true
  chmod 0640 "$pki/server.key" "$pki/tls-crypt.key" 2>/dev/null || true
  if ! is_sandbox; then
    chgrp nogroup "$pki/server.key" "$pki/tls-crypt.key" 2>/dev/null || true
  fi
  ovpn_sync_ccd
  # The daemon (nobody) rewrites the status files every 10s.
  local proto
  for proto in udp tcp; do
    touch "$VPNBOX_ETC_DIR/openvpn/status-$proto.log"
    chmod 0660 "$VPNBOX_ETC_DIR/openvpn/status-$proto.log"
    if ! is_sandbox; then
      chgrp nogroup "$VPNBOX_ETC_DIR/openvpn/status-$proto.log" 2>/dev/null || true
    fi
  done
}

ovpn_ccd_dir() { printf '%s/openvpn/ccd\n' "$VPNBOX_ETC_DIR"; }
# Sync client-config-dir: a file containing "disable" refuses that
# CN at connect time (official OpenVPN mechanism); removing it
# re-enables. Certificates are untouched.
ovpn_sync_ccd() {
  ensure_dir "$(ovpn_ccd_dir)" 0755
  local name
  while read -r name; do
    [ -n "$name" ] || continue
    if user_is_enabled openvpn "$name"; then
      rm -f -- "$(ovpn_ccd_dir)/$name"
    else
      printf 'disable\n' | write_file "$(ovpn_ccd_dir)/$name" 0644
    fi
  done <<EOF
$(list_client_names openvpn)
EOF
}
# Kill a live session via the management unix socket (best effort;
# the ccd disable already blocks reconnects).
ovpn_kill_client() { # name
  is_sandbox && return 0
  local proto
  for proto in udp tcp; do
    python3 - "$VPNBOX_RUN_DIR/vpnbox-openvpn-$proto.sock" "$1" <<'PYEOF' 2>/dev/null || true
import socket, sys
try:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(3)
    sock.connect(sys.argv[1])
    sock.recv(4096)
    sock.sendall(("kill %s\n" % sys.argv[2]).encode())
    sock.recv(4096)
    sock.close()
except OSError:
    pass
PYEOF
  done
}
ovpn_apply_users() {
  ovpn_sync_ccd
  local name
  while read -r name; do
    [ -n "$name" ] || continue
    user_is_enabled openvpn "$name" || ovpn_kill_client "$name"
  done <<EOF
$(list_client_names openvpn)
EOF
}
# Traffic accounting: status-version 2 CLIENT_LIST lines carry
# per-CN cumulative bytes_received/bytes_sent for the session.
# Tracked per instance (udp/tcp); a lower counter is a new session.
ovpn_collect_usage() {
  local proto file mock line cn rx tx
  for proto in udp tcp; do
    mock="$(mock_stats "openvpn-$proto.status")"
    if [ -n "$mock" ]; then file="$mock";
    else file="$VPNBOX_ETC_DIR/openvpn/status-$proto.log"; fi
    [ -f "$file" ] || continue
    while IFS=, read -r tag cn _real _virt _virt6 rx tx _rest; do
      [ "$tag" = "CLIENT_LIST" ] || continue
      client_exists openvpn "$cn" || continue
      [[ "$rx" =~ ^[0-9]+$ ]] && [[ "$tx" =~ ^[0-9]+$ ]] || continue
      account_cumulative openvpn "$cn" "last_$proto" "$((rx + tx))"
    done <"$file"
  done
}

ovpn_add_client() {
  local pki; pki="$(ovpn_pki)"
  ovpn_issue "$1" client_ext 825
  client_set openvpn "$1" created "$(date +%Y-%m-%d)"
}
ovpn_remove_client() {
  local pki; pki="$(ovpn_pki)"
  if [ -f "$pki/$1.crt" ]; then
    openssl ca -batch -config "$pki/ca.cnf" -revoke "$pki/$1.crt" >/dev/null 2>&1 || true
    ovpn_gen_crl
  fi
  rm -f -- "$pki/$1.crt" "$pki/$1.key" "$(client_file openvpn "$1")" \
           "$(ovpn_ccd_dir)/$1"
}

ovpn_client_config() { # name
  local name="$1" pki host; pki="$(ovpn_pki)"
  host="$(state_get openvpn public_ip "")"
  cat <<EOF
client
dev tun
proto udp
remote $host $(ovpn_port) udp
remote $host $(ovpn_port) tcp
connect-retry 5
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
auth SHA256
tls-version-min 1.2
verb 3
<ca>
$(cat "$pki/ca.crt")
</ca>
<cert>
$(openssl x509 -in "$pki/$name.crt" 2>/dev/null || cat "$pki/$name.crt")
</cert>
<key>
$(cat "$pki/$name.key")
</key>
<tls-crypt>
$(cat "$pki/tls-crypt.key")
</tls-crypt>
EOF
}

ovpn_print_config() {
  local f="$VPNBOX_OVPN_DIR/vpnbox-udp.conf"
  [ -f "$f" ] || { printf 'not installed\n'; return 0; }
  cat "$f"
  printf '# (tcp instance is identical except proto/subnet)\n'
}
ovpn_uninstall() {
  systemd_stop_disable vpnbox-openvpn-udp.service
  systemd_stop_disable vpnbox-openvpn-tcp.service
  rm -f -- "$VPNBOX_SYSTEMD_DIR/vpnbox-openvpn-udp.service" \
           "$VPNBOX_SYSTEMD_DIR/vpnbox-openvpn-tcp.service" \
           "$VPNBOX_OVPN_DIR/vpnbox-udp.conf" "$VPNBOX_OVPN_DIR/vpnbox-tcp.conf"
  nat_disable 10.8.0.0/24
  nat_disable 10.8.1.0/24
}
ovpn_extra_cmd() {
  case "${1:-}" in
    renew-server-cert)
      require_root
      local pki; pki="$(ovpn_pki)"
      [ -f "$pki/ca.crt" ] || die "OpenVPN is not installed."
      ovpn_issue server server_ext 825
      ovpn_render
      ovpn_restart
      log_info "Server certificate renewed (825 days)."
      return 0 ;;
    *) return 1 ;;
  esac
}

module_register openvpn "OpenVPN" "Classic tunnel, UDP+TCP 1194 fallback profile" ovpn
