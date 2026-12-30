# shellcheck shell=bash
# TUIC v5 (QUIC/UDP) served by the pinned sing-box binary (stated plainly
# in the README; the standalone TUIC server is not used). Per-client
# UUID+password, BBR congestion control, ALPN h3.

tuic_dir() { printf '%s/tuic\n' "$VPNBOX_ETC_DIR"; }
tuic_port() { state_get tuic port 10443; }
tuic_ports() { printf 'udp %s\n' "$(tuic_port)"; }
tuic_status() {
  printf '  service   : %s (vpnbox-tuic, sing-box %s)\n' \
    "$(systemd_is_active vpnbox-tuic.service)" "$SINGBOX_VERSION"
  printf '  tls       : %s\n' "$(state_get tuic tls_mode self-signed)"
}

tuic_install() {
  local port="${OPT_PORT:-$(tuic_port)}" domain
  valid_port "$port" || die "Invalid port: $port"
  registry_claim udp "$port" tuic
  state_set tuic port "$port"
  domain="$(state_get tuic domain "")"
  singbox_ensure tuic
  singbox_ensure_clash_secret tuic
  ensure_dir "$(tuic_dir)" 0750
  if [ -n "$domain" ]; then
    state_set tuic tls_mode acme
    fw_open tcp 80 tuic
    log_info "ACME: $domain must resolve to this server and TCP/80 must be reachable."
  else
    state_set tuic tls_mode self-signed
    tls_selfsigned "$(tuic_dir)" "www.microsoft.com"
  fi
  tuic_render
  singbox_unit tuic "TUIC v5" "$(tuic_dir)/config.json"
  fw_open udp "$port" tuic
  systemd_enable_start vpnbox-tuic.service
}

tuic_render() {
  local dir; dir="$(tuic_dir)"
  ensure_dir "$dir" 0750
  local domain; domain="$(state_get tuic domain "")"
  local users="" name first=1
  while read -r name; do
    [ -n "$name" ] || continue
    user_is_enabled tuic "$name" || continue
    [ "$first" = "1" ] || users="$users,"
    first=0
    users="$users{\"name\":\"$(json_escape "$name")\",\"uuid\":\"$(client_get tuic "$name" uuid)\",\"password\":\"$(json_escape "$(client_get tuic "$name" password)")\"}"
  done <<EOF
$(list_client_names tuic)
EOF
  rollback_track_file "$dir/config.json"
  cat >"$dir/.config.tmp" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [{
    "type": "tuic",
    "tag": "tuic-in",
    "listen": "::",
    "listen_port": $(tuic_port),
    "users": [$users],
    "congestion_control": "bbr",
    "auth_timeout": "3s",
    "zero_rtt_handshake": false,
    "heartbeat": "10s",
    "tls": $(singbox_tls_json tuic "$domain" "www.microsoft.com" '["h3"]')
  }],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {"rules": [$(singbox_route_rules_json tuic)], "final": "direct"},
  "experimental": $(singbox_experimental_json tuic)
}
EOF
  write_file "$dir/config.json" 0640 <"$dir/.config.tmp"
  rm -f -- "$dir/.config.tmp"
  if ! is_sandbox; then chown -R vpnbox:vpnbox "$dir" 2>/dev/null || true; fi
}

# Traffic accounting via clash_api /connections (see 40-users.sh).
tuic_collect_usage() { singbox_collect_usage tuic; }

tuic_add_client() {
  client_set tuic "$1" uuid "$(gen_uuid)"
  client_set tuic "$1" password "$(gen_password 16)"
}
tuic_remove_client() { rm -f -- "$(client_file tuic "$1")"; }

tuic_client_config() { # name
  local name="$1" uuid pass host domain insecure=0
  uuid="$(client_get tuic "$name" uuid)"
  pass="$(client_get tuic "$name" password)"
  domain="$(state_get tuic domain "")"
  host="${domain:-$(state_get tuic public_ip "")}"
  [ -n "$domain" ] || insecure=1
  printf 'tuic://%s:%s@%s:%s?congestion_control=bbr&alpn=h3&sni=%s&allow_insecure=%s#vpnbox-%s\n' \
    "$uuid" "$(urlencode "$pass")" "$host" "$(tuic_port)" \
    "${domain:-www.microsoft.com}" "$insecure" "$name"
  cat <<EOF
# sing-box outbound for $name:
{"type":"tuic","tag":"vpnbox-tuic","server":"$host","server_port":$(tuic_port),"uuid":"$uuid","password":"$pass","congestion_control":"bbr","tls":{"enabled":true,"server_name":"${domain:-www.microsoft.com}","insecure":$([ "$insecure" = "1" ] && printf 'true' || printf 'false'),"alpn":["h3"]}}
EOF
}

tuic_print_config() {
  local f; f="$(tuic_dir)/config.json"
  [ -f "$f" ] || { printf 'not installed\n'; return 0; }
  sed -E 's/"(password|uuid|secret)":"[^"]*"/"\1":"<redacted>"/g' "$f"
}
tuic_uninstall() {
  systemd_stop_disable vpnbox-tuic.service
  singbox_release tuic
}

module_register tuic "TUIC v5" "QUIC/UDP proxy via sing-box, low latency (UDP 10443)" tuic
