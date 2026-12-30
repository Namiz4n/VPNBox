# shellcheck shell=bash
# Hysteria2 (QUIC/UDP) - official apernet/hysteria binary, pinned and
# SHA256-verified at install time. Per-client userpass auth, optional
# Salamander obfuscation, masquerade proxy, ACME with --domain else
# self-signed (client URI then carries insecure=1).

hy_dir() { printf '%s/hysteria2\n' "$VPNBOX_ETC_DIR"; }
hy_bin() { printf '%s/hysteria2/hysteria\n' "$VPNBOX_BIN_DIR"; }
hy_port() { state_get hysteria2 port 443; }

hy_ports() { printf 'udp %s\n' "$(hy_port)"; }
hy_status() {
  printf '  service   : %s (vpnbox-hysteria2)\n' "$(systemd_is_active vpnbox-hysteria2.service)"
  printf '  obfs      : %s\n' "$(state_get hysteria2 obfs none)"
  printf '  tls       : %s\n' "$(state_get hysteria2 tls_mode self-signed)"
}

hy_install() {
  local port="${OPT_PORT:-$(hy_port)}" domain obfs arch sha url
  valid_port "$port" || die "Invalid port: $port"
  registry_claim udp "$port" hysteria2
  state_set hysteria2 port "$port"
  domain="$(state_get hysteria2 domain "")"
  obfs="${OPT_OBFS:-$(state_get hysteria2 obfs "")}"
  if [ -n "$obfs" ]; then
    [ "$obfs" = "salamander" ] || die "Unsupported --obfs value: $obfs (only: salamander)"
    state_set hysteria2 obfs salamander
    [ -n "$(state_get hysteria2 obfs_password "")" ] \
      || state_set hysteria2 obfs_password "$(gen_password 16)"
  fi
  # Pinned official binary.
  arch="$(arch_name)"
  if [ "$arch" = "amd64" ]; then sha="$HYSTERIA_SHA256_AMD64"; else sha="$HYSTERIA_SHA256_ARM64"; fi
  url="https://github.com/apernet/hysteria/releases/download/app%2Fv${HYSTERIA_VERSION}/hysteria-linux-${arch}"
  if [ ! -x "$(hy_bin)" ] || ! "$(hy_bin)" version 2>/dev/null | grep -q "v$HYSTERIA_VERSION"; then
    rollback_track_file "$(hy_bin)"
    download_verified "$url" "$sha" "$(hy_bin)"
  fi
  ensure_system_user vpnbox
  ensure_dir "$(hy_dir)" 0750
  [ -n "$(state_get hysteria2 stats_secret "")" ] \
    || state_set hysteria2 stats_secret "$(gen_password 16)"
  if [ -n "$domain" ]; then
    state_set hysteria2 tls_mode acme
    fw_open tcp 80 hysteria2   # ACME HTTP-01 challenge
    log_info "ACME: $domain must resolve to this server and TCP/80 must be reachable."
  else
    state_set hysteria2 tls_mode self-signed
    tls_selfsigned "$(hy_dir)" "www.microsoft.com"
  fi
  hy_render
  systemd_write_unit "vpnbox-hysteria2.service" <<EOF
[Unit]
Description=VPNBox Hysteria2 server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=vpnbox
ExecStart=$(hy_bin) server -c $(hy_dir)/config.yaml
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$(hy_dir) $VPNBOX_STATE_DIR

[Install]
WantedBy=multi-user.target
EOF
  fw_open udp "$port" hysteria2
  systemd_enable_start vpnbox-hysteria2.service
}

hy_render() {
  local dir; dir="$(hy_dir)"
  ensure_dir "$dir" 0750
  local domain; domain="$(state_get hysteria2 domain "")"
  rollback_track_file "$dir/config.yaml"
  {
    printf 'listen: :%s\n' "$(hy_port)"
    if [ -n "$domain" ]; then
      printf 'acme:\n  domains:\n    - %s\n' "$domain"
      local email="${OPT_EMAIL:-$(state_get hysteria2 email "")}"
      if [ -n "$email" ]; then printf '  email: %s\n' "$email"; fi
      printf '  type: http\n  dir: %s/acme\n' "$dir"
    else
      printf 'tls:\n  cert: %s/cert.pem\n  key: %s/key.pem\n' "$dir" "$dir"
    fi
    if [ "$(state_get hysteria2 obfs "")" = "salamander" ]; then
      printf 'obfs:\n  type: salamander\n  salamander:\n    password: %s\n' \
        "$(state_get hysteria2 obfs_password "")"
    fi
    printf 'auth:\n  type: userpass\n  userpass:\n'
    local name
    while read -r name; do
      [ -n "$name" ] || continue
      user_is_enabled hysteria2 "$name" || continue
      printf '    %s: %s\n' "$name" "$(client_get hysteria2 "$name" password)"
    done <<EOF
$(list_client_names hysteria2)
EOF
    # Official Traffic Stats API on loopback only (quota accounting
    # + /kick on disable). Secret required via Authorization header.
    printf 'trafficStats:\n  listen: 127.0.0.1:19091\n  secret: %s\n' \
      "$(state_get hysteria2 stats_secret "")"
    if [ "$(state_get hysteria2 obfs "")" != "salamander" ]; then
      printf 'masquerade:\n  type: proxy\n  proxy:\n    url: https://www.microsoft.com/\n    rewriteHost: true\n'
    fi
  } | write_file "$dir/config.yaml" 0640
  if ! is_sandbox; then chown -R vpnbox:vpnbox "$dir" 2>/dev/null || true; fi
}

# Traffic accounting: GET /traffic returns cumulative tx+rx per
# user since server start; delta logic handles restarts.
hy_collect_usage() {
  local mock json
  mock="$(mock_stats hysteria2.json)"
  if [ -n "$mock" ]; then json="$(cat "$mock")";
  elif is_sandbox; then return 0;
  else
    json="$(printf 'header = "Authorization: %s"\n' \
      "$(state_get hysteria2 stats_secret "")" \
      | curl -fsS --max-time 5 -K - http://127.0.0.1:19091/traffic \
        2>/dev/null || true)"
  fi
  [ -n "$json" ] || return 0
  local name total
  while IFS="$(printf '\t')" read -r name total; do
    if [ -z "$name" ] || ! client_exists hysteria2 "$name"; then continue; fi
    account_cumulative hysteria2 "$name" last_counter "$total"
  done <<EOF
$(printf '%s' "$json" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for user, stats in (data or {}).items():
    print("%s\t%d" % (user, int(stats.get("tx") or 0) + int(stats.get("rx") or 0)))
')
EOF
}
# Disable/enable: render excludes disabled users; kick live sessions
# of disabled users first (official POST /kick), then restart so the
# auth list takes effect. Other users reconnect briefly.
hy_apply_users() {
  local name disabled=""
  while read -r name; do
    [ -n "$name" ] || continue
    user_is_enabled hysteria2 "$name" || disabled="$disabled $name"
  done <<EOF
$(list_client_names hysteria2)
EOF
  if [ -n "$disabled" ] && ! is_sandbox; then
    local body
    # shellcheck disable=SC2086
    body="$(printf '%s\n' $disabled | python3 -c 'import json,sys; print(json.dumps([l.strip() for l in sys.stdin if l.strip()]))')"
    printf 'header = "Authorization: %s"\nheader = "Content-Type: application/json"\ndata = "%s"\n' \
      "$(state_get hysteria2 stats_secret "")" \
      "$(printf '%s' "$body" | sed 's/"/\\"/g')" \
      | curl -fsS --max-time 5 -K - http://127.0.0.1:19091/kick \
        >/dev/null 2>&1 || true
  fi
  hy_render
  module_restart hysteria2
}

hy_add_client() { client_set hysteria2 "$1" password "$(gen_password 16)"; }
hy_remove_client() { rm -f -- "$(client_file hysteria2 "$1")"; }

hy_client_config() { # name
  local name="$1" pass host port domain q=""
  pass="$(client_get hysteria2 "$name" password)"
  domain="$(state_get hysteria2 domain "")"
  host="${domain:-$(state_get hysteria2 public_ip "")}"
  port="$(hy_port)"
  if [ -z "$domain" ]; then q="insecure=1&sni=www.microsoft.com"; else q="sni=$domain"; fi
  if [ "$(state_get hysteria2 obfs "")" = "salamander" ]; then
    q="$q&obfs=salamander&obfs-password=$(urlencode "$(state_get hysteria2 obfs_password "")")"
  fi
  printf 'hysteria2://%s:%s@%s:%s/?%s#vpnbox-%s\n' \
    "$(urlencode "$name")" "$(urlencode "$pass")" "$host" "$port" "$q" "$name"
  cat <<EOF
# Hysteria2 client YAML for $name:
server: $host:$port
auth: $name:$pass
tls:
  sni: ${domain:-www.microsoft.com}
  insecure: $([ -n "$domain" ] && printf 'false' || printf 'true')
EOF
  if [ "$(state_get hysteria2 obfs "")" = "salamander" ]; then
    printf 'obfs:\n  type: salamander\n  salamander:\n    password: %s\n' \
      "$(state_get hysteria2 obfs_password "")"
  fi
}

hy_print_config() {
  local f; f="$(hy_dir)/config.yaml"
  [ -f "$f" ] || { printf 'not installed\n'; return 0; }
  sed -E 's/^([[:space:]]*[A-Za-z0-9_-]+: )[0-9a-f]{16,}$/\1<redacted>/; s/(password: ).*/\1<redacted>/; s/(secret: ).*/\1<redacted>/' "$f"
}
hy_uninstall() {
  systemd_stop_disable vpnbox-hysteria2.service
  safe_rm_rf "$VPNBOX_BIN_DIR/hysteria2" "$VPNBOX_BIN_DIR" 2>/dev/null || true
}

module_register hysteria2 "Hysteria2" "QUIC/UDP proxy, fast on lossy networks (UDP 443)" hy
