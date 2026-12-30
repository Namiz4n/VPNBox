# shellcheck shell=bash
# Networking: public-IP detection, port/subnet registry with conflict
# checks, firewall (ufw / firewalld / iptables), NAT + MSS clamp +
# ip_forward for the tunnel protocols (WireGuard / OpenVPN / Cisco).

# --- public IP: --public-ip wins, then stored state, then detection ---
detect_public_ip() {
  local ip=""
  if [ -n "$OPT_PUBLIC_IP" ]; then ip="$OPT_PUBLIC_IP";
  elif [ -n "${VPNBOX_PUBLIC_IP:-}" ]; then ip="$VPNBOX_PUBLIC_IP";
  elif ! is_sandbox; then
    ip="$(curl -fsS4 --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    [ -n "$ip" ] || ip="$(curl -fsS4 --max-time 5 https://icanhazip.com 2>/dev/null | tr -d '[:space:]' || true)"
    if [ -z "$ip" ]; then
      ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' || true)"
    fi
  fi
  if [ -n "$ip" ] && ! valid_ipv4 "$ip"; then
    die "Invalid public IP address: $ip"
  fi
  printf '%s\n' "$ip"
}
# resolve_public_ip MODULE -> prints IP, stores it in module state
resolve_public_ip() {
  local mod="$1" ip
  ip="$(detect_public_ip)"
  if [ -z "$ip" ]; then ip="$(state_get "$mod" public_ip "")"; fi
  if [ -z "$ip" ] && [ "$OPT_AUTO" != "1" ]; then
    ip="$(prompt_value "Public IP of this server (clients connect to it)" "")"
  fi
  [ -n "$ip" ] || die "Could not detect the public IP. Re-run with --public-ip <IP>."
  valid_ipv4 "$ip" || die "Invalid public IP address: $ip"
  state_set "$mod" public_ip "$ip"
  printf '%s\n' "$ip"
}
default_iface() {
  if is_sandbox; then printf 'eth0\n'; return 0; fi
  ip -4 route show default 2>/dev/null | awk '{print $5; exit}'
}

# --- registry: $STATE/registry.tsv  proto<TAB>port<TAB>module ---
registry_file() { printf '%s/registry.tsv\n' "$VPNBOX_STATE_DIR"; }
registry_claim() { # proto port module
  local proto="$1" port="$2" mod="$3" f owner
  valid_port "$port" || die "Invalid port: $port"
  ensure_dir "$VPNBOX_STATE_DIR" 0700
  f="$(registry_file)"; touch "$f"; chmod 0600 "$f"
  owner="$(awk -F '\t' -v p="$proto" -v n="$port" '$1==p && $2==n {print $3}' "$f" | head -1)"
  if [ -n "$owner" ] && [ "$owner" != "$mod" ]; then
    die "Port conflict: $proto/$port is already used by VPNBox module '$owner'. Choose another port with --port."
  fi
  if [ -z "$owner" ]; then
    # Also refuse ports something else already listens on (real servers).
    if ! is_sandbox && command -v ss >/dev/null 2>&1; then
      if ss -H -lntu 2>/dev/null | awk -v p=":$port" -v pr="$proto" \
          'tolower($1)==pr && $5 ~ p"$" {found=1} END {exit !found}'; then
        die "Port conflict: $proto/$port is already listening on this server (not VPNBox). Choose another port with --port."
      fi
    fi
    printf '%s\t%s\t%s\n' "$proto" "$port" "$mod" >>"$f"
  fi
}
registry_release_module() { # module
  local f; f="$(registry_file)"
  [ -f "$f" ] || return 0
  local tmp; tmp="$(mktemp)"
  awk -F '\t' -v m="$1" '$3!=m' "$f" >"$tmp" || true
  chmod 0600 "$tmp"; mv -f -- "$tmp" "$f"
}
# Subnets: $STATE/subnets.tsv  cidr<TAB>module
subnet_claim() { # cidr module
  local cidr="$1" mod="$2" f owner
  ensure_dir "$VPNBOX_STATE_DIR" 0700
  f="$VPNBOX_STATE_DIR/subnets.tsv"; touch "$f"; chmod 0600 "$f"
  owner="$(awk -F '\t' -v c="$cidr" '$1==c {print $2}' "$f" | head -1)"
  if [ -n "$owner" ] && [ "$owner" != "$mod" ]; then
    die "Subnet conflict: $cidr is already used by VPNBox module '$owner'."
  fi
  [ -n "$owner" ] || printf '%s\t%s\n' "$cidr" "$mod" >>"$f"
}
subnet_release_module() {
  local f="$VPNBOX_STATE_DIR/subnets.tsv"
  [ -f "$f" ] || return 0
  local tmp; tmp="$(mktemp)"
  awk -F '\t' -v m="$1" '$2!=m' "$f" >"$tmp" || true
  chmod 0600 "$tmp"; mv -f -- "$tmp" "$f"
}

# --- firewall ---
fw_backend() {
  if is_sandbox; then printf 'sandbox\n'; return 0; fi
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    printf 'ufw\n'
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    printf 'firewalld\n'
  elif command -v iptables >/dev/null 2>&1; then
    printf 'iptables\n'
  else
    printf 'none\n'
  fi
}
fw_open() { # proto port module
  local proto="$1" port="$2" mod="$3"
  case "$(fw_backend)" in
    sandbox) log_info "[sandbox] firewall open $proto/$port ($mod)" ;;
    ufw) ufw allow "$port/$proto" comment "vpnbox-$mod" >/dev/null ;;
    firewalld) firewall-cmd --permanent --add-port="$port/$proto" >/dev/null; firewall-cmd --reload >/dev/null ;;
    iptables)
      iptables -N VPNBOX 2>/dev/null || true
      iptables -C INPUT -j VPNBOX 2>/dev/null || iptables -I INPUT -j VPNBOX
      iptables -C VPNBOX -p "$proto" --dport "$port" -m comment --comment "vpnbox-$mod" -j ACCEPT 2>/dev/null \
        || iptables -A VPNBOX -p "$proto" --dport "$port" -m comment --comment "vpnbox-$mod" -j ACCEPT
      fw_persist_iptables ;;
    none) log_warn "No firewall tool found; open $proto/$port manually (also in your cloud panel)." ;;
  esac
}
fw_close_module() { # module
  local mod="$1"
  case "$(fw_backend)" in
    sandbox) log_info "[sandbox] firewall close rules for $mod" ;;
    ufw)
      local rule
      while read -r rule; do
        [ -n "$rule" ] && ufw --force delete "$rule" >/dev/null 2>&1 || true
      done <<EOF
$(ufw status numbered 2>/dev/null | grep "vpnbox-$mod" | sed -E 's/^\[[[:space:]]*([0-9]+)\].*/\1/' | sort -rn)
EOF
      ;;
    firewalld) log_warn "firewalld: remove this module's ports manually if no longer needed (see README port table)." ;;
    iptables)
      local line
      while read -r line; do
        [ -n "$line" ] || continue
        # shellcheck disable=SC2086
        iptables -D VPNBOX $line 2>/dev/null || true
      done <<EOF
$(iptables -S VPNBOX 2>/dev/null | grep "vpnbox-$mod" | sed 's/^-A VPNBOX //')
EOF
      fw_persist_iptables ;;
    none) ;;
  esac
}
fw_persist_iptables() {
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null 2>&1 || true
  elif [ -d /etc/iptables ]; then
    iptables-save >/etc/iptables/rules.v4 2>/dev/null || true
  fi
}

# --- NAT for tunnel subnets (own chains, idempotent) ---
nat_enable() { # subnet
  local subnet="$1" iface
  iface="$(default_iface)"
  if is_sandbox; then log_info "[sandbox] NAT $subnet via $iface + ip_forward"; return 0; fi
  ensure_dir "$(dirname -- "$VPNBOX_SYSCTL_FILE")"
  if [ ! -f "$VPNBOX_SYSCTL_FILE" ]; then
    rollback_track_file "$VPNBOX_SYSCTL_FILE"
    printf 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.forwarding=1\n' | write_file "$VPNBOX_SYSCTL_FILE" 0644
  fi
  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
  iptables -t nat -N VPNBOX-NAT 2>/dev/null || true
  iptables -t nat -C POSTROUTING -j VPNBOX-NAT 2>/dev/null || iptables -t nat -A POSTROUTING -j VPNBOX-NAT
  iptables -t nat -C VPNBOX-NAT -s "$subnet" -o "$iface" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A VPNBOX-NAT -s "$subnet" -o "$iface" -j MASQUERADE
  iptables -N VPNBOX-FWD 2>/dev/null || true
  iptables -C FORWARD -j VPNBOX-FWD 2>/dev/null || iptables -I FORWARD -j VPNBOX-FWD
  iptables -C VPNBOX-FWD -s "$subnet" -j ACCEPT 2>/dev/null || iptables -A VPNBOX-FWD -s "$subnet" -j ACCEPT
  iptables -C VPNBOX-FWD -d "$subnet" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || iptables -A VPNBOX-FWD -d "$subnet" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -t mangle -N VPNBOX-MSS 2>/dev/null || true
  iptables -t mangle -C FORWARD -j VPNBOX-MSS 2>/dev/null || iptables -t mangle -A FORWARD -j VPNBOX-MSS
  iptables -t mangle -C VPNBOX-MSS -s "$subnet" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
    || iptables -t mangle -A VPNBOX-MSS -s "$subnet" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  fw_persist_iptables
}
nat_disable() { # subnet
  local subnet="$1" iface
  iface="$(default_iface)"
  if is_sandbox; then log_info "[sandbox] NAT remove $subnet"; return 0; fi
  iptables -t nat -D VPNBOX-NAT -s "$subnet" -o "$iface" -j MASQUERADE 2>/dev/null || true
  iptables -D VPNBOX-FWD -s "$subnet" -j ACCEPT 2>/dev/null || true
  iptables -D VPNBOX-FWD -d "$subnet" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
  iptables -t mangle -D VPNBOX-MSS -s "$subnet" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
  fw_persist_iptables
}
