# shellcheck shell=bash
# Cisco-compatible VPN via ocserv (OpenConnect server). This is NOT
# proprietary Cisco software: ocserv speaks the AnyConnect protocol, so
# Cisco Secure Client and OpenConnect clients can connect to it.
# Username/password auth (ocpasswd), TLS + DTLS on the same port.

cisco_dir() { printf '%s/cisco\n' "$VPNBOX_ETC_DIR"; }
cisco_port() { state_get cisco port 8443; }
cisco_ports() { printf 'tcp %s\nudp %s\n' "$(cisco_port)" "$(cisco_port)"; }
cisco_status() {
  printf '  service   : %s (ocserv)\n' "$(systemd_is_active ocserv.service)"
  printf '  subnet    : 10.9.0.0/24\n'
  printf '  tls       : %s\n' "$(state_get cisco tls_mode self-signed)"
}
cisco_restart() {
  if is_sandbox; then log_info "[sandbox] systemctl restart ocserv"; return 0; fi
  systemctl restart ocserv
}

cisco_install() {
  local port="${OPT_PORT:-$(cisco_port)}" domain dns
  valid_port "$port" || die "Invalid port: $port"
  registry_claim tcp "$port" cisco
  registry_claim udp "$port" cisco
  subnet_claim 10.9.0.0/24 cisco
  state_set cisco port "$port"
  dns="${OPT_DNS:-$(state_get cisco dns 1.1.1.1)}"
  valid_ipv4 "$dns" || die "Invalid --dns address: $dns"
  state_set cisco dns "$dns"
  domain="$(state_get cisco domain "")"
  apt_install ocserv openssl qrencode
  ensure_dir "$(cisco_dir)" 0750
  ensure_dir "$VPNBOX_OCSERV_DIR" 0755
  # TLS: use a real cert if the user placed one, try certbot with a
  # domain, otherwise self-signed (clients will warn; see README).
  if [ -f "$(cisco_dir)/fullchain.pem" ] && [ -f "$(cisco_dir)/privkey.pem" ]; then
    state_set cisco tls_mode provided
  elif [ -n "$domain" ] && command -v certbot >/dev/null 2>&1 && ! is_sandbox; then
    fw_open tcp 80 cisco
    if certbot certonly --standalone --non-interactive --agree-tos \
         --register-unsafely-without-email -d "$domain" >/dev/null 2>&1; then
      cp "/etc/letsencrypt/live/$domain/fullchain.pem" "$(cisco_dir)/fullchain.pem"
      cp "/etc/letsencrypt/live/$domain/privkey.pem" "$(cisco_dir)/privkey.pem"
      chmod 0600 "$(cisco_dir)/privkey.pem"
      state_set cisco tls_mode letsencrypt
    else
      log_warn "certbot failed for $domain; falling back to self-signed."
      tls_selfsigned "$(cisco_dir)" "$domain"
      state_set cisco tls_mode self-signed
    fi
  else
    tls_selfsigned "$(cisco_dir)" "${domain:-www.microsoft.com}"
    state_set cisco tls_mode self-signed
    [ -n "$domain" ] && log_warn "No certbot found; using self-signed cert for $domain. Install certbot or place fullchain.pem/privkey.pem in $(cisco_dir) and reinstall."
  fi
  [ -f "$(cisco_dir)/ocpasswd" ] || { : >"$(cisco_dir)/ocpasswd"; chmod 0600 "$(cisco_dir)/ocpasswd"; }
  cisco_render
  fw_open tcp "$port" cisco
  fw_open udp "$port" cisco
  nat_enable 10.9.0.0/24
  if is_sandbox; then log_info "[sandbox] systemctl enable --now ocserv";
  else systemctl enable --now ocserv; fi
}

cisco_cert() {
  if [ -f "$(cisco_dir)/fullchain.pem" ]; then printf '%s/fullchain.pem\n' "$(cisco_dir)";
  else printf '%s/cert.pem\n' "$(cisco_dir)"; fi
}
cisco_key() {
  if [ -f "$(cisco_dir)/privkey.pem" ]; then printf '%s/privkey.pem\n' "$(cisco_dir)";
  else printf '%s/key.pem\n' "$(cisco_dir)"; fi
}

cisco_render() {
  ensure_dir "$VPNBOX_OCSERV_DIR" 0755
  local conf="$VPNBOX_OCSERV_DIR/ocserv.conf" domain
  domain="$(state_get cisco domain "")"
  backup_file "$conf"
  rollback_track_file "$conf"
  {
    printf '# Managed by VPNBox %s (cisco module, ocserv)\n' "$VPNBOX_VERSION"
    printf 'auth = "plain[%s/ocpasswd]"\n' "$(cisco_dir)"
    printf 'tcp-port = %s\nudp-port = %s\n' "$(cisco_port)" "$(cisco_port)"
    printf 'run-as-user = nobody\nrun-as-group = nogroup\n'
    printf 'socket-file = /run/ocserv-socket\n'
    printf 'use-occtl = true\n'
    printf 'server-cert = %s\nserver-key = %s\n' "$(cisco_cert)" "$(cisco_key)"
    printf 'ca-cert = %s\n' "$(cisco_cert)"
    printf 'isolate-workers = true\nmax-clients = 64\nmax-same-clients = 4\n'
    printf 'keepalive = 32400\ndpd = 90\nmobile-dpd = 1800\n'
    printf 'switch-to-tcp-timeout = 25\ntry-mtu-discovery = true\n'
    printf 'cisco-client-compat = true\n'
    printf 'ipv4-network = 10.9.0.0\nipv4-netmask = 255.255.255.0\n'
    printf 'dns = %s\ntunnel-all-dns = true\n' "$(state_get cisco dns 1.1.1.1)"
    printf 'route = default\n'
    if [ -n "$domain" ]; then printf 'default-domain = %s\n' "$domain"; fi
  } | write_file "$conf" 0644
}

cisco_set_password() { # user password
  local file; file="$(cisco_dir)/ocpasswd"
  ensure_dir "$(cisco_dir)" 0750
  touch "$file"; chmod 0600 "$file"
  if command -v ocpasswd >/dev/null 2>&1 && ! is_sandbox; then
    printf '%s\n%s\n' "$2" "$2" | ocpasswd -c "$file" "$1" >/dev/null 2>&1 \
      || die "ocpasswd failed for user $1"
  else
    # Sandbox / no ocpasswd: same file format, sha512crypt hash.
    local hash tmp
    hash="$(openssl passwd -6 "$2")"
    tmp="$(mktemp)"
    grep -v "^$1:" "$file" >"$tmp" || true
    printf '%s:*:%s\n' "$1" "$hash" >>"$tmp"
    chmod 0600 "$tmp"; mv -f -- "$tmp" "$file"
  fi
}
# Lock/unlock via ocpasswd -l/-u (password kept; login refused).
# Sandbox fallback mirrors the lock by prefixing the hash with "!".
cisco_lock_user() { # name lock|unlock
  local file; file="$(cisco_dir)/ocpasswd"
  [ -f "$file" ] || return 0
  if command -v ocpasswd >/dev/null 2>&1 && ! is_sandbox; then
    if [ "$2" = "lock" ]; then
      ocpasswd -c "$file" -l "$1" >/dev/null 2>&1 || true
    else
      ocpasswd -c "$file" -u "$1" >/dev/null 2>&1 || true
    fi
  else
    local tmp; tmp="$(mktemp)"
    if [ "$2" = "lock" ]; then
      sed -E "s/^($1:[^:]*:)([^!].*)$/\1!\2/" "$file" >"$tmp"
    else
      sed -E "s/^($1:[^:]*:)!(.*)$/\1\2/" "$file" >"$tmp"
    fi
    chmod 0600 "$tmp"; mv -f -- "$tmp" "$file"
  fi
}
# Disable: lock the password and terminate live sessions (occtl
# terminate also invalidates session cookies). Enable: unlock.
cisco_apply_users() {
  local name
  while read -r name; do
    [ -n "$name" ] || continue
    if user_is_enabled cisco "$name"; then
      cisco_lock_user "$name" unlock
    else
      cisco_lock_user "$name" lock
      if ! is_sandbox && command -v occtl >/dev/null 2>&1; then
        occtl -s /run/ocserv-socket terminate user "$name" \
          >/dev/null 2>&1 || true
      fi
    fi
  done <<EOF
$(list_client_names cisco)
EOF
}
# Traffic accounting: `occtl show user NAME` prints one block per
# session with "ID: n" and "RX: n (n bytes)   TX: n (n bytes)".
# Per-session counters, delta-tracked like sing-box connections.
cisco_collect_usage() {
  local mock name out
  mock="$(mock_stats cisco.txt)"
  {
    while read -r name; do
      [ -n "$name" ] || continue
      if [ -n "$mock" ]; then
        out="$(cat "$mock")"
      elif is_sandbox || ! command -v occtl >/dev/null 2>&1; then
        continue
      else
        out="$(occtl -s /run/ocserv-socket show user "$name" 2>/dev/null || true)"
      fi
      [ -n "$out" ] || continue
      printf '%s\n' "$out" | python3 -c '
import re, sys
user = sys.argv[1]
text = sys.stdin.read()
for block in re.split(r"(?m)^ID:\s*", text)[1:]:
    m_id = re.match(r"(\d+)", block)
    m_rx = re.search(r"RX:\s*\d+\s*\((\d+) bytes\)", block)
    m_tx = re.search(r"TX:\s*\d+\s*\((\d+) bytes\)", block)
    m_user = re.search(r"Username:\s*(\S+)", block)
    if m_user and m_user.group(1) != user:
        continue
    if m_id and m_rx and m_tx:
        total = int(m_rx.group(1)) + int(m_tx.group(1))
        print("cisco-%s\t%s\t%d" % (m_id.group(1), user, total))
' "$name"
    done <<EOF
$(list_client_names cisco)
EOF
  } | account_connections cisco
}

cisco_add_client() {
  local pass; pass="$(gen_password 12)"
  client_set cisco "$1" password "$pass"
  cisco_set_password "$1" "$pass"
}
cisco_remove_client() {
  local file; file="$(cisco_dir)/ocpasswd"
  if command -v ocpasswd >/dev/null 2>&1 && ! is_sandbox; then
    ocpasswd -c "$file" -d "$1" >/dev/null 2>&1 || true
  elif [ -f "$file" ]; then
    local tmp; tmp="$(mktemp)"
    grep -v "^$1:" "$file" >"$tmp" || true
    chmod 0600 "$tmp"; mv -f -- "$tmp" "$file"
  fi
  rm -f -- "$(client_file cisco "$1")"
}

cisco_client_config() { # name
  local name="$1" host domain
  domain="$(state_get cisco domain "")"
  host="${domain:-$(state_get cisco public_ip "")}"
  cat <<EOF
# Cisco Secure Client / OpenConnect profile for $name
Server: https://$host:$(cisco_port)/
Username: $name
Password: $(client_get cisco "$name" password)
# OpenConnect CLI:  openconnect --user=$name $host:$(cisco_port)
# Cisco Secure Client: add a VPN connection with the Server address
# above, then sign in with the username and password.
EOF
  if [ "$(state_get cisco tls_mode self-signed)" = "self-signed" ]; then
    printf '# NOTE: self-signed certificate - the client will warn once;\n'
    printf '# verify the fingerprint on the server before accepting.\n'
  fi
}

cisco_print_config() {
  local f="$VPNBOX_OCSERV_DIR/ocserv.conf"
  [ -f "$f" ] || { printf 'not installed\n'; return 0; }
  cat "$f"
}
cisco_uninstall() {
  if is_sandbox; then log_info "[sandbox] systemctl disable --now ocserv";
  else systemctl disable --now ocserv >/dev/null 2>&1 || true; fi
  nat_disable 10.9.0.0/24
  log_info "ocserv package left installed; remove with: apt-get remove ocserv"
}

module_register cisco "Cisco (ocserv)" "AnyConnect-compatible, Cisco Secure Client (TCP+UDP 8443)" cisco
