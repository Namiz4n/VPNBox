# shellcheck shell=bash
# Unified user management for every protocol: username + traffic quota
# (1 GB = 1024^3 bytes) + expiry, delta-based traffic accounting, and
# the quota/expiry enforcement checker run by vpnbox-quota.timer.
#
# Records: $VPNBOX_USERS_DIR/<protocol>/<name>.conf (key=value, 0600)
#   name, protocol, created, quota_bytes (0=unlimited),
#   expires_epoch (0=never), used_bytes, last_counter / last_udp /
#   last_tcp (last cumulative counter seen; -1 = baseline on next poll),
#   baseline_conns (1 = snapshot connection counters without adding),
#   status (enabled|disabled), disabled_reason (quota|expired|manual|)
# Credentials stay in the existing per-module client store; disabling a
# user never deletes credentials or the client profile, so enable /
# extend / set-quota restores access with the same profile.

VPNBOX_USERS_DIR="${VPNBOX_USERS_DIR:-$VPNBOX_ETC_DIR/users}"
VPNBOX_RUN_DIR="${VPNBOX_RUN_DIR:-/run}"

now_epoch() { printf '%s\n' "${VPNBOX_NOW:-$(date +%s)}"; }

users_dir() { printf '%s/%s\n' "$VPNBOX_USERS_DIR" "$1"; }
user_file() { printf '%s/%s/%s.conf\n' "$VPNBOX_USERS_DIR" "$1" "$2"; }
user_record_exists() { [ -f "$(user_file "$1" "$2")" ]; }
user_get() { # protocol name key [default]
  local f; f="$(user_file "$1" "$2")"
  if [ -f "$f" ]; then
    local v; v="$(grep -E "^$3=" "$f" | tail -1 | cut -d= -f2- || true)"
    if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
  fi
  printf '%s\n' "${4:-}"
}
user_set() { # protocol name key value
  local f; f="$(user_file "$1" "$2")"
  ensure_dir "$(users_dir "$1")" 0700
  touch "$f"; chmod 0600 "$f"
  local tmp; tmp="$(mktemp)"
  grep -v -E "^$3=" "$f" >"$tmp" || true
  printf '%s=%s\n' "$3" "$4" >>"$tmp"
  chmod 0600 "$tmp"; mv -f -- "$tmp" "$f"
}

# Adopt a pre-2.1 client (credentials but no user record) with
# unlimited quota and no expiry. Called on every management action.
user_adopt() { # protocol name
  user_record_exists "$1" "$2" && return 0
  client_exists "$1" "$2" || return 0
  user_set "$1" "$2" name "$2"
  user_set "$1" "$2" protocol "$1"
  user_set "$1" "$2" created "$(now_epoch)"
  user_set "$1" "$2" quota_bytes 0
  user_set "$1" "$2" expires_epoch 0
  user_set "$1" "$2" used_bytes 0
  user_set "$1" "$2" last_counter -1
  user_set "$1" "$2" status enabled
  user_set "$1" "$2" disabled_reason ""
}
user_adopt_all() { # protocol
  local name
  while read -r name; do
    if [ -n "$name" ]; then user_adopt "$1" "$name"; fi
  done <<EOF
$(list_client_names "$1")
EOF
}
user_is_enabled() { # protocol name (no record = enabled, pre-2.1)
  [ "$(user_get "$1" "$2" status enabled)" = "enabled" ]
}

# --- quota / expiry math -------------------------------------------------
# 1 GB = 1024^3 bytes exactly. Accepts decimals ("0.5", "50").
quota_gb_to_bytes() { # gb -> bytes
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "Invalid quota in GB: $1 (example: --quota 50, 0 = unlimited)"
  awk -v gb="$1" 'BEGIN { printf "%d\n", gb * 1073741824 }'
}
valid_days() { [[ "$1" =~ ^[0-9]+$ ]]; }
days_to_expiry() { # days (0 = never) -> epoch
  valid_days "$1" || die "Invalid days: $1 (0 = never expires)"
  if [ "$1" -eq 0 ]; then printf '0\n';
  else printf '%s\n' "$(( $(now_epoch) + $1 * 86400 ))"; fi
}
date_to_expiry() { # YYYY-MM-DD -> epoch at end of that day (server time)
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] \
    || die "Invalid date: $1 (expected YYYY-MM-DD)"
  local epoch
  epoch="$(date -d "$1 23:59:59" +%s 2>/dev/null)" \
    || die "Invalid date: $1"
  printf '%s\n' "$epoch"
}
human_bytes() { # bytes -> 1.50GiB (no spaces, table-safe)
  awk -v b="$1" 'BEGIN {
    split("B KiB MiB GiB TiB", u, " "); i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) printf "%d%s\n", b, u[i]; else printf "%.2f%s\n", b, u[i]
  }'
}
user_quota_text() { # protocol name
  local q; q="$(user_get "$1" "$2" quota_bytes 0)"
  if [ "$q" -eq 0 ] 2>/dev/null; then printf 'unlimited\n';
  else human_bytes "$q"; fi
}
user_remaining_text() { # protocol name
  local q used
  q="$(user_get "$1" "$2" quota_bytes 0)"
  used="$(user_get "$1" "$2" used_bytes 0)"
  if [ "$q" -eq 0 ] 2>/dev/null; then printf 'unlimited\n';
  elif [ "$used" -ge "$q" ]; then printf '0B\n';
  else human_bytes "$((q - used))"; fi
}
user_expiry_text() { # protocol name -> YYYY-MM-DD or never
  local e; e="$(user_get "$1" "$2" expires_epoch 0)"
  if [ "$e" -eq 0 ] 2>/dev/null; then printf 'never\n';
  else date -d "@$e" +%Y-%m-%d 2>/dev/null || printf '%s\n' "$e"; fi
}
user_days_left() { # protocol name -> integer days or -
  local e now
  e="$(user_get "$1" "$2" expires_epoch 0)"; now="$(now_epoch)"
  if [ "$e" -eq 0 ] 2>/dev/null; then printf -- '-\n';
  elif [ "$now" -ge "$e" ]; then printf '0\n';
  else printf '%s\n' "$(( (e - now + 86399) / 86400 ))"; fi
}
user_status_text() { # protocol name
  local status reason
  status="$(user_get "$1" "$2" status enabled)"
  reason="$(user_get "$1" "$2" disabled_reason "")"
  if [ "$status" = "enabled" ]; then printf 'enabled\n';
  elif [ -n "$reason" ]; then printf 'disabled(%s)\n' "$reason";
  else printf 'disabled\n'; fi
}
user_over_quota() { # protocol name
  local q used
  q="$(user_get "$1" "$2" quota_bytes 0)"
  used="$(user_get "$1" "$2" used_bytes 0)"
  [ "$q" -gt 0 ] 2>/dev/null && [ "$used" -ge "$q" ]
}
user_expired() { # protocol name
  local e; e="$(user_get "$1" "$2" expires_epoch 0)"
  [ "$e" -gt 0 ] 2>/dev/null && [ "$(now_epoch)" -ge "$e" ]
}

user_list_table() { # protocol
  local proto="$1" name
  user_adopt_all "$proto"
  printf '%-16s %-10s %-10s %-10s %-12s %-6s %s\n' \
    NAME USED QUOTA REMAINING EXPIRES DAYS STATUS
  while read -r name; do
    [ -n "$name" ] || continue
    printf '%-16s %-10s %-10s %-10s %-12s %-6s %s\n' "$name" \
      "$(human_bytes "$(user_get "$proto" "$name" used_bytes 0)")" \
      "$(user_quota_text "$proto" "$name")" \
      "$(user_remaining_text "$proto" "$name")" \
      "$(user_expiry_text "$proto" "$name")" \
      "$(user_days_left "$proto" "$name")" \
      "$(user_status_text "$proto" "$name")"
  done <<EOF
$(list_client_names "$proto")
EOF
}
user_usage_text() { # protocol name
  local proto="$1" name="$2"
  user_adopt "$proto" "$name"
  printf 'user: %s\nprotocol: %s\nstatus: %s\n' \
    "$name" "$proto" "$(user_status_text "$proto" "$name")"
  printf 'used: %s (%s bytes)\n' \
    "$(human_bytes "$(user_get "$proto" "$name" used_bytes 0)")" \
    "$(user_get "$proto" "$name" used_bytes 0)"
  printf 'quota: %s\nremaining: %s\n' \
    "$(user_quota_text "$proto" "$name")" \
    "$(user_remaining_text "$proto" "$name")"
  printf 'expires: %s\ndays_left: %s\n' \
    "$(user_expiry_text "$proto" "$name")" \
    "$(user_days_left "$proto" "$name")"
}

# --- apply enable/disable to the running protocol ------------------------
# Modules may define <prefix>_apply_users (cisco, openvpn); the default
# re-renders the server config (enabled users only) and restarts.
module_apply_users() { # protocol
  local proto="$1" prefix="${MODULE_PREFIX[$1]}"
  module_installed "$proto" || return 0
  if declare -F "${prefix}_apply_users" >/dev/null; then
    "${prefix}_apply_users"
  else
    "${prefix}_render"
    module_restart "$proto"
  fi
}

# Evaluate one user against quota/expiry. Prints "disabled:quota",
# "disabled:expired", "enabled" or nothing when unchanged. The caller
# applies the module change (batched) and notifies.
user_evaluate() { # protocol name
  local proto="$1" name="$2" status reason
  status="$(user_get "$proto" "$name" status enabled)"
  reason="$(user_get "$proto" "$name" disabled_reason "")"
  if [ "$status" = "enabled" ]; then
    if user_expired "$proto" "$name"; then
      user_set "$proto" "$name" status disabled
      user_set "$proto" "$name" disabled_reason expired
      printf 'disabled:expired\n'
    elif user_over_quota "$proto" "$name"; then
      user_set "$proto" "$name" status disabled
      user_set "$proto" "$name" disabled_reason quota
      printf 'disabled:quota\n'
    fi
  elif [ "$reason" = "quota" ] || [ "$reason" = "expired" ]; then
    # Auto-disabled: re-enable once back within limits. A manual
    # disable is never auto-re-enabled.
    if ! user_expired "$proto" "$name" && ! user_over_quota "$proto" "$name"; then
      user_set "$proto" "$name" status enabled
      user_set "$proto" "$name" disabled_reason ""
      printf 'enabled\n'
    fi
  fi
}
# After a quota/expiry edit: evaluate + apply + report.
user_reevaluate() { # protocol name
  local change
  change="$(user_evaluate "$1" "$2")"
  if [ -n "$change" ]; then
    module_apply_users "$1"
    log_info "User $2 ($1): $change"
  fi
}

# --- traffic accounting --------------------------------------------------
# Cumulative counter for a user (WireGuard peer, Hysteria2 user,
# OpenVPN instance session). Delta-based; a counter that went down is
# a reset (service restart / reconnect) and counts from zero.
account_cumulative() { # protocol name key current_total
  local proto="$1" name="$2" key="$3" current="$4" last used delta
  [[ "$current" =~ ^[0-9]+$ ]] || return 0
  user_adopt "$proto" "$name"
  last="$(user_get "$proto" "$name" "$key" -1)"
  if [ "$last" -lt 0 ] 2>/dev/null; then
    user_set "$proto" "$name" "$key" "$current"
    return 0
  fi
  if [ "$current" -ge "$last" ]; then delta=$((current - last));
  else delta="$current"; fi
  if [ "$delta" -gt 0 ]; then
    used="$(user_get "$proto" "$name" used_bytes 0)"
    user_set "$proto" "$name" used_bytes "$((used + delta))"
  fi
  user_set "$proto" "$name" "$key" "$current"
}

# Per-connection counters (sing-box clash_api, ocserv sessions): the
# source lists only live connections, so we keep last-seen totals per
# connection id and add deltas. Input TSV lines: id<TAB>user<TAB>total.
conn_state_file() { printf '%s/quota-conns-%s.tsv\n' "$VPNBOX_STATE_DIR" "$1"; }
account_connections() { # protocol ; TSV on stdin
  local proto="$1" state tmp id user total last used delta
  ensure_dir "$VPNBOX_STATE_DIR" 0700
  state="$(conn_state_file "$proto")"
  touch "$state"; chmod 0600 "$state"
  tmp="$(mktemp)"
  while IFS="$(printf '\t')" read -r id user total; do
    [ -n "$id" ] && [ -n "$user" ] || continue
    [[ "$total" =~ ^[0-9]+$ ]] || continue
    client_exists "$proto" "$user" || continue
    user_adopt "$proto" "$user"
    printf '%s\t%s\t%s\n' "$id" "$user" "$total" >>"$tmp"
    if [ "$(user_get "$proto" "$user" baseline_conns 0)" = "1" ]; then
      continue
    fi
    last="$(awk -F '\t' -v i="$id" '$1==i {print $3}' "$state" | tail -1)"
    if [ -z "$last" ]; then delta="$total";
    elif [ "$total" -ge "$last" ]; then delta=$((total - last));
    else delta="$total"; fi
    if [ "$delta" -gt 0 ]; then
      used="$(user_get "$proto" "$user" used_bytes 0)"
      user_set "$proto" "$user" used_bytes "$((used + delta))"
    fi
  done
  # Keep only connections seen in this poll (closed ones are done;
  # their final bytes since the last poll are the documented loss).
  chmod 0600 "$tmp"; mv -f -- "$tmp" "$state"
  # A reset-usage baseline applies to one poll only.
  local name
  while read -r name; do
    [ -n "$name" ] || continue
    if [ "$(user_get "$proto" "$name" baseline_conns 0)" = "1" ]; then
      user_set "$proto" "$name" baseline_conns 0
    fi
  done <<EOF
$(list_client_names "$proto")
EOF
}

# Mock stats source for the test suite: $VPNBOX_MOCK_STATS_DIR/<file>.
mock_stats() { # filename -> path or empty
  if [ -n "${VPNBOX_MOCK_STATS_DIR:-}" ] && [ -f "$VPNBOX_MOCK_STATS_DIR/$1" ]; then
    printf '%s/%s\n' "$VPNBOX_MOCK_STATS_DIR" "$1"
  fi
}

# sing-box clash_api per-connection accounting. The official sing-box
# binary has with_clash_api but NOT with_v2ray_api (verified against
# the pinned binary), and /connections metadata carries no username;
# attribution uses one auth_user route rule per enabled user, whose
# matched rule string ("auth_user=<name> => route(direct)") the API
# reports per connection. Verified live with sing-box 1.14.11.
singbox_clash_port() { # protocol
  case "$1" in
    tuic) printf '19092\n' ;;
    vless) printf '19093\n' ;;
    shadowsocks) printf '19094\n' ;;
    *) printf '19095\n' ;;
  esac
}
singbox_collect_usage() { # protocol
  local proto="$1" json mock
  mock="$(mock_stats "$proto.json")"
  if [ -n "$mock" ]; then
    json="$(cat "$mock")"
  elif is_sandbox; then
    return 0
  else
    # Secret via curl config on stdin, never in argv/logs.
    json="$(printf 'header = "Authorization: Bearer %s"\n' \
      "$(state_get "$proto" clash_secret "")" \
      | curl -fsS --max-time 5 -K - \
        "http://127.0.0.1:$(singbox_clash_port "$proto")/connections" \
        2>/dev/null || true)"
  fi
  [ -n "$json" ] || return 0
  printf '%s' "$json" | python3 -c '
import json, re, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for conn in data.get("connections") or []:
    m = re.search(r"auth_user=([A-Za-z0-9][A-Za-z0-9_-]{0,31})", conn.get("rule") or "")
    if not m:
        continue
    total = int(conn.get("upload") or 0) + int(conn.get("download") or 0)
    print("%s\t%s\t%d" % (conn.get("id") or "", m.group(1), total))
' | account_connections "$proto"
}
# Route rules JSON fragment: private-IP reject first, then one
# auth_user rule per enabled user (for clash_api attribution).
singbox_route_rules_json() { # protocol
  local proto="$1" name rules='{"ip_is_private":true,"action":"reject"}'
  while read -r name; do
    [ -n "$name" ] || continue
    user_is_enabled "$proto" "$name" || continue
    rules="$rules,{\"auth_user\":[\"$(json_escape "$name")\"],\"action\":\"route\",\"outbound\":\"direct\"}"
  done <<EOF
$(list_client_names "$proto")
EOF
  printf '%s\n' "$rules"
}
singbox_experimental_json() { # protocol
  printf '{"clash_api":{"external_controller":"127.0.0.1:%s","secret":"%s"}}' \
    "$(singbox_clash_port "$1")" \
    "$(json_escape "$(state_get "$1" clash_secret "")")"
}
singbox_ensure_clash_secret() { # protocol
  [ -n "$(state_get "$1" clash_secret "")" ] \
    || state_set "$1" clash_secret "$(gen_password 16)"
}

collect_usage_module() { # protocol
  local proto="$1" prefix="${MODULE_PREFIX[$1]}"
  module_installed "$proto" || return 0
  user_adopt_all "$proto"
  if declare -F "${prefix}_collect_usage" >/dev/null; then
    "${prefix}_collect_usage" || log_warn "Usage collection failed for $proto (service down?)"
  fi
}
# Connection-based sources only list live connections; the timer runs
# the checker with a sampling window so short connections between
# one-minute ticks are still seen (default: sample 50s every 5s when
# invoked from the systemd unit; 0 = single poll, used by tests/CLI).
quota_sample_seconds() { printf '%s\n' "${VPNBOX_QUOTA_SAMPLE_SECONDS:-0}"; }

# --- Telegram notifications (quota/expiry events) ------------------------
bot_conf_file() { printf '%s/bot.conf\n' "$VPNBOX_ETC_DIR"; }
bot_conf_get() { # key [default]
  local f; f="$(bot_conf_file)"
  if [ -f "$f" ]; then
    local v; v="$(grep -E "^$1=" "$f" | tail -1 | cut -d= -f2- || true)"
    if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
  fi
  printf '%s\n' "${2:-}"
}
tg_api_base() { printf '%s\n' "${VPNBOX_TG_API_BASE:-https://api.telegram.org}"; }
# Send a message to every bot admin. Token travels in the curl config
# on stdin, never in argv or logs. No bot configured = no-op.
tg_notify_admins() { # message
  local token admins admin
  token="$(bot_conf_get token "")"
  admins="$(bot_conf_get admins "")"
  [ -n "$token" ] && [ -n "$admins" ] || return 0
  if is_sandbox && [ -z "${VPNBOX_TG_API_BASE:-}" ]; then
    log_info "[sandbox] telegram notify admins: $1"
    return 0
  fi
  local IFS=,
  # shellcheck disable=SC2206
  local -a list=($admins)
  unset IFS
  for admin in "${list[@]}"; do
    printf 'url = "%s/bot%s/sendMessage"\ndata-urlencode = "chat_id=%s"\ndata-urlencode = "text=%s"\n' \
      "$(tg_api_base)" "$token" "$admin" "$1" \
      | curl -fsS --max-time 10 -K - >/dev/null 2>&1 \
      || log_warn "Telegram notification failed for admin $admin"
  done
}

# --- enforcement checker (vpnbox-quota.timer, every minute) --------------
quota_check_all() {
  require_root
  ensure_dir "$VPNBOX_STATE_DIR" 0700
  # One checker at a time.
  exec 9>"$VPNBOX_STATE_DIR/.quota.lock"
  if command -v flock >/dev/null 2>&1; then
    flock -n 9 || { log_info "Quota check already running; skipping."; return 0; }
  fi
  local proto name change
  local -a changed_modules=()
  # Collect: cumulative sources once; connection sources sampled.
  for proto in "${MODULE_NAMES[@]}"; do
    case "$proto" in
      tuic|vless|shadowsocks|cisco) ;;
      *) collect_usage_module "$proto" ;;
    esac
  done
  local sample elapsed=0
  sample="$(quota_sample_seconds)"
  while true; do
    for proto in tuic vless shadowsocks cisco; do
      module_known "$proto" && collect_usage_module "$proto"
    done
    [ "$elapsed" -ge "$sample" ] && break
    sleep 5
    elapsed=$((elapsed + 5))
  done
  # Evaluate every user; apply each changed module once; notify.
  for proto in "${MODULE_NAMES[@]}"; do
    module_installed "$proto" || continue
    user_adopt_all "$proto"
    local module_changed=0
    while read -r name; do
      [ -n "$name" ] || continue
      change="$(user_evaluate "$proto" "$name")"
      [ -n "$change" ] || continue
      module_changed=1
      log_info "Quota check: $proto/$name -> $change"
      case "$change" in
        disabled:quota)
          tg_notify_admins "⛔ کاربر $name در پروتکل $proto به سقف حجم رسید و غیرفعال شد. مصرف: $(human_bytes "$(user_get "$proto" "$name" used_bytes 0)") از $(user_quota_text "$proto" "$name")" ;;
        disabled:expired)
          tg_notify_admins "⛔ اشتراک کاربر $name در پروتکل $proto منقضی شد و غیرفعال شد." ;;
        enabled)
          tg_notify_admins "✅ کاربر $name در پروتکل $proto دوباره فعال شد." ;;
      esac
    done <<EOF
$(list_client_names "$proto")
EOF
    if [ "$module_changed" = "1" ]; then changed_modules+=("$proto"); fi
  done
  for proto in "${changed_modules[@]}"; do
    module_apply_users "$proto"
  done
}

# --- shared quota service + canonical management bundle ------------------
# /usr/local/lib/vpnbox/vpnbox.sh is the copy the quota timer and the
# Telegram bot call. Refreshed whenever the all-in-one bundle installs
# a protocol; a standalone bundle only seeds it when absent (it then
# manages only its own protocol until the all-in-one bundle runs).
canonical_bundle() { printf '%s/vpnbox.sh\n' "$VPNBOX_BIN_DIR"; }
bundle_is_all_in_one() { # path
  [ -f "$1" ] && [ "$(grep -c '^module_register ' "$1" 2>/dev/null || printf '0')" -ge 7 ]
}
canonical_bundle_refresh() {
  ensure_dir "$VPNBOX_BIN_DIR" 0755
  if bundle_is_all_in_one "$0"; then
    cp -- "$0" "$(canonical_bundle)"
    chmod 0755 "$(canonical_bundle)"
  elif [ ! -f "$(canonical_bundle)" ] && [ -f "$0" ]; then
    cp -- "$0" "$(canonical_bundle)"
    chmod 0755 "$(canonical_bundle)"
    log_warn "Standalone bundle: quota/bot management covers this protocol only until you run the all-in-one vpnbox.sh once."
  fi
}
quota_shared_install() { # protocol
  local proto="$1"
  ensure_dir "$VPNBOX_BIN_DIR/.users" 0755
  local first=1 marker
  for marker in "$VPNBOX_BIN_DIR/.users"/quota-*; do
    [ -e "$marker" ] && first=0
  done
  : >"$VPNBOX_BIN_DIR/.users/quota-$proto"
  canonical_bundle_refresh
  if [ "$first" = "1" ]; then
    apt_install python3 curl
  fi
  systemd_write_unit "vpnbox-quota.service" <<EOF
[Unit]
Description=VPNBox quota/expiry checker
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $(canonical_bundle) quota-check
Environment=VPNBOX_QUOTA_SAMPLE_SECONDS=50
EOF
  systemd_write_unit "vpnbox-quota.timer" <<EOF
[Unit]
Description=VPNBox quota/expiry checker (every minute)

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
Unit=vpnbox-quota.service

[Install]
WantedBy=timers.target
EOF
  systemd_enable_start vpnbox-quota.timer
}
quota_shared_release() { # protocol
  rm -f -- "$VPNBOX_BIN_DIR/.users/quota-$1"
  local remaining=0 marker
  for marker in "$VPNBOX_BIN_DIR/.users"/quota-*; do
    [ -e "$marker" ] && remaining=1
  done
  if [ "$remaining" = "0" ]; then
    systemd_stop_disable vpnbox-quota.timer
    rm -f -- "$VPNBOX_SYSTEMD_DIR/vpnbox-quota.timer" \
             "$VPNBOX_SYSTEMD_DIR/vpnbox-quota.service"
    if ! is_sandbox; then systemctl daemon-reload >/dev/null 2>&1 || true; fi
  fi
}
