# shellcheck shell=bash
# WireGuard (native wireguard-tools): wg0, per-client keypair + PSK,
# optional IPv6 ULA, MTU 1420, PersistentKeepalive 25, live reload with
# wg syncconf (no dropped tunnels when adding a client).

wg_subnet() { printf '10.66.66.0/24\n'; }
wg_subnet6() { printf 'fd42:42:42::/64\n'; }
wg_port() { state_get wireguard port 51820; }
wg_ports() { printf 'udp %s\n' "$(wg_port)"; }
wg_status() {
  local wg_state="down"
  if is_sandbox; then wg_state="sandbox";
  elif wg show wg0 >/dev/null 2>&1; then wg_state="up"; fi
  printf '  interface : wg0 (%s)\n' "$wg_state"
  printf '  subnet    : %s%s\n' "$(wg_subnet)" \
    "$([ "$(state_get wireguard ipv6 0)" = "1" ] && printf ' + %s' "$(wg_subnet6)")"
}
wg_restart() { # live reload; fall back to wg-quick restart
  if is_sandbox; then log_info "[sandbox] wg syncconf wg0"; return 0; fi
  if wg show wg0 >/dev/null 2>&1; then
    wg syncconf wg0 <(wg-quick strip "$VPNBOX_WG_DIR/wg0.conf")
  else
    systemctl restart wg-quick@wg0
  fi
}

# Key generation: real wg when present; openssl X25519 fallback only for
# the sandboxed test suite on machines without wireguard-tools.
wg_genkey() {
  if command -v wg >/dev/null 2>&1; then wg genkey;
  elif is_sandbox; then gen_b64 32;
  else die "wg not found (wireguard-tools not installed)."; fi
}
wg_pubkey() { # private key on stdin
  if command -v wg >/dev/null 2>&1; then wg pubkey;
  elif is_sandbox; then local k; k="$(cat)"; printf '%s' "$k" | sha256sum | awk '{print $1}' | head -c 43; printf '=\n';
  else die "wg not found (wireguard-tools not installed)."; fi
}
wg_genpsk() {
  if command -v wg >/dev/null 2>&1; then wg genpsk; else gen_b64 32; fi
}

wg_install() {
  local port="${OPT_PORT:-$(wg_port)}" dns
  valid_port "$port" || die "Invalid port: $port"
  registry_claim udp "$port" wireguard
  subnet_claim "$(wg_subnet)" wireguard
  state_set wireguard port "$port"
  dns="${OPT_DNS:-$(state_get wireguard dns 1.1.1.1)}"
  valid_ipv4 "$dns" || die "Invalid --dns address: $dns"
  state_set wireguard dns "$dns"
  if [ "$OPT_AUTO" != "1" ] && [ -z "$(state_get wireguard ipv6 "")" ]; then
    if prompt_yes_no "Enable IPv6 inside the tunnel ($(wg_subnet6))?" "n"; then
      state_set wireguard ipv6 1
    else
      state_set wireguard ipv6 0
    fi
  fi
  [ -n "$(state_get wireguard ipv6 "")" ] || state_set wireguard ipv6 0
  apt_install wireguard-tools qrencode
  ensure_dir "$VPNBOX_WG_DIR" 0700
  if [ -z "$(state_get wireguard server_private "")" ]; then
    local priv
    priv="$(wg_genkey)"
    state_set wireguard server_private "$priv"
    state_set wireguard server_public "$(printf '%s' "$priv" | wg_pubkey)"
  fi
  wg_render
  fw_open udp "$port" wireguard
  nat_enable "$(wg_subnet)"
  if is_sandbox; then log_info "[sandbox] systemctl enable --now wg-quick@wg0";
  else systemctl enable --now wg-quick@wg0; fi
}

wg_next_ip() { # first free host number >=2
  local used=" " name n=2
  while read -r name; do
    [ -n "$name" ] && used="$used$(client_get wireguard "$name" host) "
  done <<EOF
$(list_client_names wireguard)
EOF
  while case "$used" in *" $n "*) true ;; *) false ;; esac; do n=$((n + 1)); done
  [ "$n" -le 254 ] || die "WireGuard subnet is full."
  printf '%s\n' "$n"
}

wg_render() {
  ensure_dir "$VPNBOX_WG_DIR" 0700
  local conf="$VPNBOX_WG_DIR/wg0.conf" name
  rollback_track_file "$conf"
  {
    printf '[Interface]\n'
    printf 'PrivateKey = %s\n' "$(state_get wireguard server_private "")"
    if [ "$(state_get wireguard ipv6 0)" = "1" ]; then
      printf 'Address = 10.66.66.1/24, fd42:42:42::1/64\n'
    else
      printf 'Address = 10.66.66.1/24\n'
    fi
    printf 'ListenPort = %s\nMTU = 1420\n' "$(wg_port)"
    while read -r name; do
      [ -n "$name" ] || continue
      # Disabled users (quota/expired/manual) lose their peer; keys
      # and profile are kept, so enabling restores the same config.
      user_is_enabled wireguard "$name" || continue
      printf '\n[Peer]\n# %s\n' "$name"
      printf 'PublicKey = %s\n' "$(client_get wireguard "$name" public)"
      printf 'PresharedKey = %s\n' "$(client_get wireguard "$name" psk)"
      if [ "$(state_get wireguard ipv6 0)" = "1" ]; then
        printf 'AllowedIPs = 10.66.66.%s/32, fd42:42:42::%s/128\n' \
          "$(client_get wireguard "$name" host)" "$(client_get wireguard "$name" host)"
      else
        printf 'AllowedIPs = 10.66.66.%s/32\n' "$(client_get wireguard "$name" host)"
      fi
    done <<EOF
$(list_client_names wireguard)
EOF
  } | write_file "$conf" 0600
}

# Traffic accounting: `wg show wg0 transfer` prints
# "<peer-public-key><TAB><received><TAB><sent>" cumulative since the
# peer was added to the interface; mapped via stored public keys.
wg_collect_usage() {
  local mock out pub rx tx name
  mock="$(mock_stats wireguard.txt)"
  if [ -n "$mock" ]; then out="$(cat "$mock")";
  elif is_sandbox; then return 0;
  else out="$(wg show wg0 transfer 2>/dev/null || true)"; fi
  [ -n "$out" ] || return 0
  while IFS="$(printf '\t')" read -r pub rx tx; do
    [ -n "$pub" ] || continue
    while read -r name; do
      [ -n "$name" ] || continue
      if [ "$(client_get wireguard "$name" public)" = "$pub" ]; then
        account_cumulative wireguard "$name" last_counter "$((rx + tx))"
      fi
    done <<EOF
$(list_client_names wireguard)
EOF
  done <<EOF
$out
EOF
}

wg_add_client() {
  local priv
  priv="$(wg_genkey)"
  client_set wireguard "$1" private "$priv"
  client_set wireguard "$1" public "$(printf '%s' "$priv" | wg_pubkey)"
  client_set wireguard "$1" psk "$(wg_genpsk)"
  client_set wireguard "$1" host "$(wg_next_ip)"
}
wg_remove_client() { rm -f -- "$(client_file wireguard "$1")"; }

wg_client_config() { # name
  local name="$1" host
  host="$(state_get wireguard public_ip "")"
  printf '[Interface]\n'
  printf 'PrivateKey = %s\n' "$(client_get wireguard "$name" private)"
  if [ "$(state_get wireguard ipv6 0)" = "1" ]; then
    printf 'Address = 10.66.66.%s/32, fd42:42:42::%s/128\n' \
      "$(client_get wireguard "$name" host)" "$(client_get wireguard "$name" host)"
  else
    printf 'Address = 10.66.66.%s/32\n' "$(client_get wireguard "$name" host)"
  fi
  printf 'DNS = %s\nMTU = 1420\n\n[Peer]\n' "$(state_get wireguard dns 1.1.1.1)"
  printf 'PublicKey = %s\n' "$(state_get wireguard server_public "")"
  printf 'PresharedKey = %s\n' "$(client_get wireguard "$name" psk)"
  if [ "$(state_get wireguard ipv6 0)" = "1" ]; then
    printf 'AllowedIPs = 0.0.0.0/0, ::/0\n'
  else
    printf 'AllowedIPs = 0.0.0.0/0\n'
  fi
  printf 'Endpoint = %s:%s\nPersistentKeepalive = 25\n' "$host" "$(wg_port)"
}

wg_print_config() {
  local f="$VPNBOX_WG_DIR/wg0.conf"
  [ -f "$f" ] || { printf 'not installed\n'; return 0; }
  sed -E 's/^((Private|Preshared)Key = ).*/\1<redacted>/' "$f"
}
wg_uninstall() {
  if is_sandbox; then log_info "[sandbox] systemctl disable --now wg-quick@wg0";
  else systemctl disable --now wg-quick@wg0 >/dev/null 2>&1 || true; fi
  nat_disable "$(wg_subnet)"
  rm -f -- "$VPNBOX_WG_DIR/wg0.conf"
}

module_register wireguard "WireGuard" "Fast native tunnel, best battery life (UDP 51820)" wg
