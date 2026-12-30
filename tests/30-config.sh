#!/bin/bash
# shellcheck disable=SC2015
# Full sandboxed install-all with a non-local public IP: configs are
# generated for every module, client URIs are well-formed, the public IP
# never appears as a bind/listen address, secrets are redacted in
# print-config, and add/remove-client work everywhere.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox
IP=203.0.113.9

out="$(bash dist/vpnbox.sh all --auto --public-ip "$IP" --yes 2>/dev/null)"
assert_contains "$out" "hysteria2://client1:" "hysteria2 URI"
assert_contains "$out" "@$IP:443/?insecure=1" "hysteria2 self-signed insecure=1"
assert_contains "$out" "tuic://" "tuic URI"
assert_contains "$out" "@$IP:10443?congestion_control=bbr&alpn=h3" "tuic params"
assert_contains "$out" "Endpoint = $IP:51820" "wireguard endpoint"
assert_contains "$out" "PersistentKeepalive = 25" "wireguard keepalive"
assert_contains "$out" "remote $IP 1194 udp" "openvpn udp remote"
assert_contains "$out" "remote $IP 1194 tcp" "openvpn tcp remote"
assert_contains "$out" "Server: https://$IP:8443/" "cisco server URL"
assert_contains "$out" "vless://" "vless URI"
assert_contains "$out" "@$IP:443?encryption=none&flow=xtls-rprx-vision&security=reality" "vless reality params"
assert_contains "$out" "ss://" "shadowsocks URI"
assert_contains "$out" "@$IP:8388#" "shadowsocks host/port"

# Server configs must bind wildcard, never the public IP.
if grep -rq "$IP" "$VPNBOX_ETC_DIR" "$VPNBOX_WG_DIR" "$VPNBOX_OVPN_DIR" "$VPNBOX_OCSERV_DIR" 2>/dev/null; then
  not_ok "public IP leaked into a server config (bind address)"
else
  ok "public IP absent from server configs"
fi

# Key config contents.
assert_contains "$(cat "$VPNBOX_ETC_DIR/hysteria2/config.yaml")" "type: userpass" "hy userpass auth"
assert_contains "$(cat "$VPNBOX_ETC_DIR/hysteria2/config.yaml")" "masquerade:" "hy masquerade"
assert_contains "$(cat "$VPNBOX_ETC_DIR/tuic/config.json")" '"congestion_control": "bbr"' "tuic bbr"
assert_contains "$(cat "$VPNBOX_ETC_DIR/vless/config.json")" '"flow":"xtls-rprx-vision"' "vless vision flow"
assert_contains "$(cat "$VPNBOX_ETC_DIR/shadowsocks/config.json")" '2022-blake3-aes-256-gcm' "ss2022 method"
assert_contains "$(cat "$VPNBOX_WG_DIR/wg0.conf")" "MTU = 1420" "wg MTU"
assert_contains "$(cat "$VPNBOX_OVPN_DIR/vpnbox-udp.conf")" "tls-crypt" "ovpn tls-crypt"
assert_contains "$(cat "$VPNBOX_OVPN_DIR/vpnbox-udp.conf")" "tls-version-min 1.2" "ovpn tls floor"
assert_contains "$(cat "$VPNBOX_OCSERV_DIR/ocserv.conf")" "udp-port = 8443" "ocserv DTLS port"
assert_contains "$(cat "$VPNBOX_OCSERV_DIR/ocserv.conf")" "cisco-client-compat = true" "ocserv cisco compat"
assert_contains "$(cat "$VPNBOX_ETC_DIR/hysteria2/config.yaml")" "trafficStats:" "hy trafficStats API"
assert_contains "$(cat "$VPNBOX_ETC_DIR/hysteria2/config.yaml")" "listen: 127.0.0.1:19091" "hy stats loopback only"
assert_contains "$(cat "$VPNBOX_ETC_DIR/tuic/config.json")" '"clash_api"' "tuic clash_api for accounting"
assert_contains "$(cat "$VPNBOX_ETC_DIR/tuic/config.json")" 'auth_user' "tuic auth_user route rule"
assert_contains "$(cat "$VPNBOX_ETC_DIR/vless/config.json")" '"external_controller":"127.0.0.1:19093"' "vless clash_api loopback"
assert_contains "$(cat "$VPNBOX_OVPN_DIR/vpnbox-udp.conf")" "status-version 2" "openvpn status v2"
assert_contains "$(cat "$VPNBOX_OVPN_DIR/vpnbox-udp.conf")" "client-config-dir" "openvpn ccd"
assert_contains "$(cat "$VPNBOX_OCSERV_DIR/ocserv.conf")" "use-occtl = true" "ocserv occtl enabled"
assert_file "$VPNBOX_SYSTEMD_DIR/vpnbox-quota.timer" "quota timer installed"
# Stats secrets are redacted in print-config.
for mod in hysteria2 tuic vless shadowsocks; do
  pc="$(bash "dist/$mod.sh" print-config)"
  assert_not_contains "$pc" "$(grep -hE '^(stats_secret|clash_secret)=' "$VPNBOX_STATE_DIR/$mod.state" | cut -d= -f2-)" "$mod print-config redacts stats secret"
done

# Real validator when the real sing-box binary was used.
if [ -n "${VPNBOX_BIN_CACHE:-}" ] && [ -x "$VPNBOX_BIN_DIR/sing-box/sing-box" ]; then
  for m in tuic vless shadowsocks; do
    if "$VPNBOX_BIN_DIR/sing-box/sing-box" check -c "$VPNBOX_ETC_DIR/$m/config.json" 2>/dev/null; then
      ok "sing-box check: $m"
    else
      not_ok "sing-box check: $m"
    fi
  done
else
  printf '::warning::VPNBOX_BIN_CACHE unset; sing-box check skipped (stub binaries)\n' >&2
fi

# print-config redacts secrets.
for mod in hysteria2 tuic vless shadowsocks wireguard; do
  pc="$(bash "dist/$mod.sh" print-config)"
  pass="$(grep -hE '^(password|psk|private|uuid)=' "$VPNBOX_STATE_DIR/$mod.clients/client1" 2>/dev/null | head -1 | cut -d= -f2- || true)"
  if [ -n "$pass" ]; then
    assert_not_contains "$pc" "$pass" "$mod print-config redacts client secret"
  fi
done

# add / list / show / remove a second client on every module.
for mod in hysteria2 tuic wireguard openvpn cisco vless shadowsocks; do
  bash "dist/$mod.sh" add-client phone >/dev/null 2>&1 \
    && ok "$mod add-client" || not_ok "$mod add-client"
  assert_contains "$(bash "dist/$mod.sh" list-clients)" "phone" "$mod list-clients"
  bash "dist/$mod.sh" show-client phone >/dev/null 2>&1 \
    && ok "$mod show-client" || not_ok "$mod show-client"
  bash "dist/$mod.sh" show-qr phone >/dev/null 2>&1 \
    && ok "$mod show-qr (graceful without qrencode)" || not_ok "$mod show-qr"
  bash "dist/$mod.sh" remove-client phone >/dev/null 2>&1 \
    && ok "$mod remove-client" || not_ok "$mod remove-client"
  assert_not_contains "$(bash "dist/$mod.sh" list-clients)" "phone" "$mod client gone"
done

# Idempotent reinstall keeps clients.
bash dist/wireguard.sh install --auto --public-ip "$IP" >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh list-clients)" "client1" "reinstall keeps clients"

# Guided flow stops before changes with the test hook.
setup_sandbox
out="$(VPNBOX_TEST_STOP_BEFORE_CHANGES=1 bash dist/tuic.sh install --auto --public-ip "$IP" 2>&1)"
assert_contains "$out" "stopping before system changes" "stop-before-changes hook"

finish
