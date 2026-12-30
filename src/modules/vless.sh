# shellcheck shell=bash
# VLESS + REALITY (TCP 443) via the pinned sing-box binary. This is the
# main option for restricted Wi-Fi where only TCP 443 gets through:
# traffic looks like TLS to the chosen dest/SNI site. No domain or
# certificate of your own is needed.

vless_dir() { printf '%s/vless\n' "$VPNBOX_ETC_DIR"; }
vless_port() { state_get vless port 443; }
vless_ports() { printf 'tcp %s\n' "$(vless_port)"; }
vless_status() {
  printf '  service   : %s (vpnbox-vless, sing-box %s)\n' \
    "$(systemd_is_active vpnbox-vless.service)" "$SINGBOX_VERSION"
  printf '  reality   : dest/SNI %s\n' "$(state_get vless sni www.microsoft.com)"
}

vless_install() {
  local port="${OPT_PORT:-$(vless_port)}" sni
  valid_port "$port" || die "Invalid port: $port"
  registry_claim tcp "$port" vless
  state_set vless port "$port"
  sni="${OPT_SNI:-$(state_get vless sni www.microsoft.com)}"
  valid_domain "$sni" || die "Invalid --sni/dest domain: $sni"
  state_set vless sni "$sni"
  singbox_ensure vless
  singbox_ensure_clash_secret vless
  ensure_dir "$(vless_dir)" 0750
  # REALITY keypair + shortId, generated once and kept across reinstalls.
  if [ -z "$(state_get vless reality_private "")" ]; then
    local kp priv pub
    if is_sandbox && [ "${VPNBOX_TEST_ALLOW_STUB:-0}" = "1" ] && [ -z "${VPNBOX_BIN_CACHE:-}" ]; then
      priv="$(gen_b64 32 | tr '+/' '-_' | tr -d '=')"
      pub="$(gen_b64 32 | tr '+/' '-_' | tr -d '=')"
    else
      kp="$("$(singbox_bin)" generate reality-keypair)"
      priv="$(printf '%s\n' "$kp" | awk -F': ' '/PrivateKey/{print $2}')"
      pub="$(printf '%s\n' "$kp" | awk -F': ' '/PublicKey/{print $2}')"
    fi
    [ -n "$priv" ] && [ -n "$pub" ] || die "Failed to generate REALITY keypair."
    state_set vless reality_private "$priv"
    state_set vless reality_public "$pub"
    state_set vless short_id "$(gen_password 4)"
  fi
  vless_render
  singbox_unit vless "VLESS + REALITY" "$(vless_dir)/config.json"
  fw_open tcp "$port" vless
  systemd_enable_start vpnbox-vless.service
}

vless_render() {
  local dir; dir="$(vless_dir)"
  ensure_dir "$dir" 0750
  local users="" name first=1 sni
  sni="$(state_get vless sni www.microsoft.com)"
  while read -r name; do
    [ -n "$name" ] || continue
    user_is_enabled vless "$name" || continue
    [ "$first" = "1" ] || users="$users,"
    first=0
    users="$users{\"name\":\"$(json_escape "$name")\",\"uuid\":\"$(client_get vless "$name" uuid)\",\"flow\":\"xtls-rprx-vision\"}"
  done <<EOF
$(list_client_names vless)
EOF
  rollback_track_file "$dir/config.json"
  cat >"$dir/.config.tmp" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [{
    "type": "vless",
    "tag": "vless-in",
    "listen": "::",
    "listen_port": $(vless_port),
    "users": [$users],
    "tls": {
      "enabled": true,
      "server_name": "$(json_escape "$sni")",
      "reality": {
        "enabled": true,
        "handshake": {"server": "$(json_escape "$sni")", "server_port": 443},
        "private_key": "$(state_get vless reality_private "")",
        "short_id": ["$(state_get vless short_id "")"]
      }
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {"rules": [$(singbox_route_rules_json vless)], "final": "direct"},
  "experimental": $(singbox_experimental_json vless)
}
EOF
  write_file "$dir/config.json" 0640 <"$dir/.config.tmp"
  rm -f -- "$dir/.config.tmp"
  if ! is_sandbox; then chown -R vpnbox:vpnbox "$dir" 2>/dev/null || true; fi
}

# Traffic accounting via clash_api /connections (see 40-users.sh).
vless_collect_usage() { singbox_collect_usage vless; }

vless_add_client() { client_set vless "$1" uuid "$(gen_uuid)"; }
vless_remove_client() { rm -f -- "$(client_file vless "$1")"; }

vless_client_config() { # name
  local name="$1" uuid host sni
  uuid="$(client_get vless "$name" uuid)"
  host="$(state_get vless public_ip "")"
  sni="$(state_get vless sni www.microsoft.com)"
  printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#vpnbox-%s\n' \
    "$uuid" "$host" "$(vless_port)" "$sni" \
    "$(state_get vless reality_public "")" "$(state_get vless short_id "")" "$name"
}

vless_print_config() {
  local f; f="$(vless_dir)/config.json"
  [ -f "$f" ] || { printf 'not installed\n'; return 0; }
  sed -E 's/"(uuid|private_key|secret)": *"[^"]*"/"\1": "<redacted>"/g' "$f"
}
vless_uninstall() {
  systemd_stop_disable vpnbox-vless.service
  singbox_release vless
}

module_register vless "VLESS + REALITY" "TCP 443, looks like HTTPS - best for restricted Wi-Fi" vless
