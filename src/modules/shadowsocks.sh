# shellcheck shell=bash
# Shadowsocks 2022 (2022-blake3-aes-256-gcm, TCP+UDP) via the pinned
# sing-box binary. Multi-user: one server PSK plus a per-client PSK
# (SIP022); the client password is "serverPSK:userPSK".

ss_dir() { printf '%s/shadowsocks\n' "$VPNBOX_ETC_DIR"; }
ss_port() { state_get shadowsocks port 8388; }
ss_method() { printf '2022-blake3-aes-256-gcm\n'; }
ss_ports() { printf 'tcp %s\nudp %s\n' "$(ss_port)" "$(ss_port)"; }
ss_status() {
  printf '  service   : %s (vpnbox-shadowsocks, sing-box %s)\n' \
    "$(systemd_is_active vpnbox-shadowsocks.service)" "$SINGBOX_VERSION"
  printf '  method    : %s (multi-user)\n' "$(ss_method)"
}

ss_install() {
  local port="${OPT_PORT:-$(ss_port)}"
  valid_port "$port" || die "Invalid port: $port"
  registry_claim tcp "$port" shadowsocks
  registry_claim udp "$port" shadowsocks
  state_set shadowsocks port "$port"
  singbox_ensure shadowsocks
  singbox_ensure_clash_secret shadowsocks
  ensure_dir "$(ss_dir)" 0750
  [ -n "$(state_get shadowsocks server_psk "")" ] \
    || state_set shadowsocks server_psk "$(gen_b64 32)"
  ss_render
  singbox_unit shadowsocks "Shadowsocks 2022" "$(ss_dir)/config.json"
  fw_open tcp "$port" shadowsocks
  fw_open udp "$port" shadowsocks
  systemd_enable_start vpnbox-shadowsocks.service
}

ss_render() {
  local dir; dir="$(ss_dir)"
  ensure_dir "$dir" 0750
  local users="" name first=1
  while read -r name; do
    [ -n "$name" ] || continue
    user_is_enabled shadowsocks "$name" || continue
    [ "$first" = "1" ] || users="$users,"
    first=0
    users="$users{\"name\":\"$(json_escape "$name")\",\"password\":\"$(json_escape "$(client_get shadowsocks "$name" psk)")\"}"
  done <<EOF
$(list_client_names shadowsocks)
EOF
  rollback_track_file "$dir/config.json"
  cat >"$dir/.config.tmp" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [{
    "type": "shadowsocks",
    "tag": "ss-in",
    "listen": "::",
    "listen_port": $(ss_port),
    "network": "tcp",
    "method": "$(ss_method)",
    "password": "$(json_escape "$(state_get shadowsocks server_psk "")")",
    "users": [$users]
  }, {
    "type": "shadowsocks",
    "tag": "ss-in-udp",
    "listen": "::",
    "listen_port": $(ss_port),
    "network": "udp",
    "method": "$(ss_method)",
    "password": "$(json_escape "$(state_get shadowsocks server_psk "")")",
    "users": [$users]
  }],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {"rules": [$(singbox_route_rules_json shadowsocks)], "final": "direct"},
  "experimental": $(singbox_experimental_json shadowsocks)
}
EOF
  write_file "$dir/config.json" 0640 <"$dir/.config.tmp"
  rm -f -- "$dir/.config.tmp"
  if ! is_sandbox; then chown -R vpnbox:vpnbox "$dir" 2>/dev/null || true; fi
}

# Traffic accounting via clash_api /connections (see 40-users.sh).
ss_collect_usage() { singbox_collect_usage shadowsocks; }

ss_add_client() { client_set shadowsocks "$1" psk "$(gen_b64 32)"; }
ss_remove_client() { rm -f -- "$(client_file shadowsocks "$1")"; }

ss_client_config() { # name
  local name="$1" combined userinfo host
  combined="$(state_get shadowsocks server_psk ""):$(client_get shadowsocks "$name" psk)"
  userinfo="$(b64url "$(ss_method):$combined")"
  host="$(state_get shadowsocks public_ip "")"
  printf 'ss://%s@%s:%s#vpnbox-%s\n' "$userinfo" "$host" "$(ss_port)" "$name"
  cat <<EOF
# Shadowsocks 2022 for $name (multi-user: password is serverPSK:userPSK)
server: $host
port: $(ss_port)
method: $(ss_method)
password: $combined
EOF
}

ss_print_config() {
  local f; f="$(ss_dir)/config.json"
  [ -f "$f" ] || { printf 'not installed\n'; return 0; }
  sed -E 's/"(password|secret)": *"[^"]*"/"\1": "<redacted>"/g' "$f"
}
ss_uninstall() {
  systemd_stop_disable vpnbox-shadowsocks.service
  singbox_release shadowsocks
}

module_register shadowsocks "Shadowsocks 2022" "Lightweight TCP+UDP proxy (8388)" ss
