# shellcheck shell=bash
# Generic per-module CLI contract. Each module <prefix> provides:
#   <prefix>_install            install/repair (idempotent), claim ports
#   <prefix>_render             regenerate server config from state+clients
#   <prefix>_add_client NAME    create credentials for NAME (no output)
#   <prefix>_remove_client NAME revoke NAME
#   <prefix>_client_config NAME print the client profile/URI (stdout)
#   <prefix>_uninstall          remove module files/services (extra part)
#   <prefix>_status             extra status lines (stdout)
#   <prefix>_print_config       print server config, secrets redacted
#   <prefix>_ports              lines "proto port" the module uses
# Optional: <prefix>_extra_cmd CMD ... (e.g. renew-server-cert),
# <prefix>_collect_usage (traffic accounting), <prefix>_apply_users
# (enable/disable hook; default is render + restart).
# User management (quota/expiry) is generic: see 40-users.sh.

module_usage() { # name
  local name="$1"
  cat <<EOF
VPNBox $VPNBOX_VERSION - ${MODULE_TITLE[$name]}
${MODULE_DESC[$name]}

Usage: $0 [command] [flags]
  (no command)          guided install, or management menu if installed
  install               install / repair (keeps existing clients)
  add-client NAME [--quota GB] [--days N | --expires YYYY-MM-DD]
                        add a user (quota 0 = unlimited, days 0 = never)
  remove-client NAME    revoke a user
  list-clients          users with used/quota/remaining/expiry/status
  usage NAME            one user's quota/expiry detail
  set-quota NAME GB     set traffic quota (0 = unlimited)
  set-expiry NAME --days N | --expires YYYY-MM-DD | --never
  extend NAME DAYS      extend expiry by DAYS (from max(now, expiry))
  reset-usage NAME      zero the used-traffic counter
  enable NAME           enable a user (same profile works again)
  disable NAME          disable a user (profile/credentials kept)
  restart               restart this protocol's service
  show-client NAME      print a client's profile / URI
  show-qr NAME          print profile as a QR code (needs qrencode)
  status                service + module status
  print-config          server config (secrets redacted)
  uninstall             remove this module completely
  --help                this text
Flags: --auto --yes --public-ip IP --domain NAME --port N
       --obfs salamander --sni NAME --dns IP --email ADDR
       --quota GB --days N --expires YYYY-MM-DD --never
Quota GB means GiB (1 GB = 1024^3 bytes). Enforcement runs every
minute via vpnbox-quota.timer (disable at quota/expiry, Telegram
notification when the bot is configured).
EOF
}

# Run module install with rollback; on failure only this module is undone.
module_do_install() { # name
  local name="$1" prefix="${MODULE_PREFIX[$1]}"
  require_root; check_os
  resolve_public_ip "$name" >/dev/null
  if [ -n "$OPT_DOMAIN" ]; then
    valid_domain "$OPT_DOMAIN" || die "Invalid domain: $OPT_DOMAIN"
    state_set "$name" domain "$OPT_DOMAIN"
  fi
  if [ "${VPNBOX_TEST_STOP_BEFORE_CHANGES:-0}" = "1" ]; then
    log_info "[test] stopping before system changes for $name"
    return 0
  fi
  rollback_begin
  if ! ( set -euo pipefail; "${prefix}_install" ); then
    rollback_run
    die "Install of $name failed and was rolled back. See messages above."
  fi
  rollback_commit
  state_set "$name" installed 1
  quota_shared_install "$name"
  user_adopt_all "$name"
  # First client so the user leaves with something usable.
  if [ -z "$(list_client_names "$name")" ]; then
    local first="client1"
    if [ "$OPT_AUTO" != "1" ] && [ -t 0 ]; then
      first="$(prompt_value "Username for the first user" "client1")"
      valid_client_name "$first" || first="client1"
      prompt_user_limits
    fi
    valid_client_name "$first" || first="client1"
    module_do_add_client "$name" "$first" >/dev/null
    log_info "Created first user: $first"
  fi
  log_info "${MODULE_TITLE[$name]} is installed."
}

# Guided quota/duration prompts (interactive add-client / first user).
prompt_user_limits() {
  if [ -z "$OPT_QUOTA" ]; then
    OPT_QUOTA="$(prompt_value "Traffic quota in GB (0 = unlimited)" "0")"
  fi
  if [ -z "$OPT_DAYS" ] && [ -z "$OPT_EXPIRES" ]; then
    OPT_DAYS="$(prompt_value "Duration in days (0 = never expires)" "0")"
  fi
}
# Create the user record from --quota/--days/--expires (defaults:
# unlimited / never). Validates before any credential is created.
user_record_create() { # protocol client
  local quota_bytes=0 expires=0
  if [ -n "$OPT_QUOTA" ]; then quota_bytes="$(quota_gb_to_bytes "$OPT_QUOTA")"; fi
  if [ -n "$OPT_EXPIRES" ]; then
    expires="$(date_to_expiry "$OPT_EXPIRES")"
  elif [ -n "$OPT_DAYS" ]; then
    expires="$(days_to_expiry "$OPT_DAYS")"
  fi
  user_set "$1" "$2" name "$2"
  user_set "$1" "$2" protocol "$1"
  user_set "$1" "$2" created "$(now_epoch)"
  user_set "$1" "$2" quota_bytes "$quota_bytes"
  user_set "$1" "$2" expires_epoch "$expires"
  user_set "$1" "$2" used_bytes 0
  # New user: protocol counters start at 0, so count from the first
  # poll. (Adopted pre-2.1 users and reset-usage use -1 = baseline.)
  user_set "$1" "$2" last_counter 0
  user_set "$1" "$2" last_udp 0
  user_set "$1" "$2" last_tcp 0
  user_set "$1" "$2" status enabled
  user_set "$1" "$2" disabled_reason ""
}
module_do_add_client() { # name client
  local name="$1" client="$2" prefix="${MODULE_PREFIX[$1]}"
  valid_client_name "$client" || die "Invalid client name: $client (letters, digits, - and _, max 32 chars)"
  module_installed "$name" || die "${MODULE_TITLE[$name]} is not installed yet. Run: $0 install"
  client_exists "$name" "$client" && die "Client already exists: $client"
  # Validate quota/days first so a typo creates nothing.
  if [ -n "$OPT_QUOTA" ]; then quota_gb_to_bytes "$OPT_QUOTA" >/dev/null; fi
  if [ -n "$OPT_DAYS" ]; then days_to_expiry "$OPT_DAYS" >/dev/null; fi
  if [ -n "$OPT_EXPIRES" ]; then date_to_expiry "$OPT_EXPIRES" >/dev/null; fi
  "${prefix}_add_client" "$client"
  user_record_create "$name" "$client"
  "${prefix}_render"
  module_restart "$name"
  log_info "User $client: quota $(user_quota_text "$name" "$client"), expires $(user_expiry_text "$name" "$client")"
  "${prefix}_client_config" "$client"
}
module_restart() { # name: modules define <prefix>_restart if not systemd unit
  local prefix="${MODULE_PREFIX[$1]}"
  if declare -F "${prefix}_restart" >/dev/null; then
    "${prefix}_restart"
  else
    systemd_restart "vpnbox-$1.service"
  fi
}

module_do_uninstall() { # name
  local name="$1" prefix="${MODULE_PREFIX[$1]}"
  require_root
  if [ "$OPT_YES" != "1" ]; then
    prompt_yes_no "Remove ${MODULE_TITLE[$name]} and all its clients?" "n" \
      || { log_info "Cancelled."; return 0; }
  fi
  "${prefix}_uninstall"
  fw_close_module "$name"
  registry_release_module "$name"
  subnet_release_module "$name"
  rm -f -- "$VPNBOX_SYSTEMD_DIR/vpnbox-$name.service"
  if ! is_sandbox; then systemctl daemon-reload >/dev/null 2>&1 || true; fi
  safe_rm_rf "$VPNBOX_ETC_DIR/$name" "$VPNBOX_ETC_DIR" 2>/dev/null || true
  safe_rm_rf "$(users_dir "$name")" "$VPNBOX_USERS_DIR" 2>/dev/null || true
  rm -f -- "$(conn_state_file "$name")"
  quota_shared_release "$name"
  safe_rm_rf "$(clients_dir "$name")" "$VPNBOX_STATE_DIR" 2>/dev/null || true
  rm -f -- "$(state_file "$name")"
  log_info "${MODULE_TITLE[$name]} removed."
}

module_status() { # name
  local name="$1" prefix="${MODULE_PREFIX[$1]}"
  printf '%s: %s\n' "${MODULE_TITLE[$name]}" \
    "$(module_installed "$name" && printf 'installed' || printf 'not installed')"
  if module_installed "$name"; then
    printf '  public IP : %s\n' "$(state_get "$name" public_ip -)"
    printf '  ports     : %s\n' "$("${prefix}_ports" | tr '\n' ' ')"
    printf '  clients   : %s\n' "$(list_client_names "$name" | tr '\n' ' ')"
    "${prefix}_status"
  fi
}

module_management_menu() { # name
  local name="$1" prefix="${MODULE_PREFIX[$1]}" choice client value
  while true; do
    printf '\n=== %s ===\n' "${MODULE_TITLE[$name]}" >&2
    choice="$(prompt_choice "Choose:" \
      "Show status" "Add user (name + quota + duration)" \
      "List users (quota/expiry)" "User usage" "Extend user (days)" \
      "Set user quota (GB)" "Enable user" "Disable user" \
      "Show user profile" "Show user QR" "Remove user" \
      "Restart service" "Reinstall / repair" "Uninstall" "Quit")"
    case "$choice" in
      1) module_status "$name" ;;
      2) client="$(prompt_value "Username" "")"
         if [ -n "$client" ]; then
           OPT_QUOTA=""; OPT_DAYS=""; OPT_EXPIRES=""
           prompt_user_limits
           module_do_add_client "$name" "$client"
         fi ;;
      3) user_list_table "$name" ;;
      4) client="$(prompt_value "Username" "")"
         [ -n "$client" ] && user_usage_text "$name" "$client" ;;
      5) client="$(prompt_value "Username" "")"
         value="$(prompt_value "Extend by days" "30")"
         [ -n "$client" ] && module_do_extend "$name" "$client" "$value" ;;
      6) client="$(prompt_value "Username" "")"
         value="$(prompt_value "Quota in GB (0 = unlimited)" "0")"
         [ -n "$client" ] && module_do_set_quota "$name" "$client" "$value" ;;
      7) client="$(prompt_value "Username to enable" "")"
         [ -n "$client" ] && module_do_enable "$name" "$client" ;;
      8) client="$(prompt_value "Username to disable" "")"
         [ -n "$client" ] && module_do_disable "$name" "$client" ;;
      9) client="$(prompt_value "Username" "")"
         [ -n "$client" ] && "${prefix}_client_config" "$client" ;;
      10) client="$(prompt_value "Username" "")"
         [ -n "$client" ] && module_show_qr "$name" "$client" ;;
      11) client="$(prompt_value "Username to remove" "")"
         if [ -n "$client" ]; then
           module_do_remove_client "$name" "$client"
         fi ;;
      12) module_restart "$name"; log_info "Restarted ${MODULE_TITLE[$name]}" ;;
      13) module_do_install "$name" ;;
      14) module_do_uninstall "$name"; return 0 ;;
      15) return 0 ;;
    esac
    [ -t 0 ] || return 0
  done
}

module_do_remove_client() { # name client
  local name="$1" client="$2" prefix="${MODULE_PREFIX[$1]}"
  client_exists "$name" "$client" || die "No such client: $client"
  # Final accounting before the credentials/counters disappear.
  collect_usage_module "$name"
  "${prefix}_remove_client" "$client"
  rm -f -- "$(user_file "$name" "$client")"
  "${prefix}_render"
  module_restart "$name"
  log_info "Removed user $client"
}
require_user() { # name client
  valid_client_name "$2" || die "Invalid client name: $2"
  client_exists "$1" "$2" || die "No such client: $2"
  user_adopt "$1" "$2"
}
module_do_set_quota() { # name client gb
  require_user "$1" "$2"
  user_set "$1" "$2" quota_bytes "$(quota_gb_to_bytes "$3")"
  log_info "User $2 ($1): quota $(user_quota_text "$1" "$2")"
  user_reevaluate "$1" "$2"
  user_usage_text "$1" "$2"
}
module_do_set_expiry() { # name client (flags in OPT_*)
  require_user "$1" "$2"
  if [ "$OPT_NEVER" = "1" ]; then
    user_set "$1" "$2" expires_epoch 0
  elif [ -n "$OPT_EXPIRES" ]; then
    user_set "$1" "$2" expires_epoch "$(date_to_expiry "$OPT_EXPIRES")"
  elif [ -n "$OPT_DAYS" ]; then
    user_set "$1" "$2" expires_epoch "$(days_to_expiry "$OPT_DAYS")"
  else
    die "Usage: $0 set-expiry NAME --days N | --expires YYYY-MM-DD | --never"
  fi
  log_info "User $2 ($1): expires $(user_expiry_text "$1" "$2")"
  user_reevaluate "$1" "$2"
  user_usage_text "$1" "$2"
}
module_do_extend() { # name client days
  require_user "$1" "$2"
  valid_days "$3" && [ "$3" -gt 0 ] || die "Invalid days: $3 (positive integer)"
  local current base
  current="$(user_get "$1" "$2" expires_epoch 0)"
  base="$(now_epoch)"
  [ "$current" -gt "$base" ] 2>/dev/null && base="$current"
  user_set "$1" "$2" expires_epoch "$((base + $3 * 86400))"
  log_info "User $2 ($1): extended $3 days, expires $(user_expiry_text "$1" "$2")"
  user_reevaluate "$1" "$2"
  user_usage_text "$1" "$2"
}
module_do_reset_usage() { # name client
  require_user "$1" "$2"
  user_set "$1" "$2" used_bytes 0
  # -1 = baseline on next poll (do not recount past traffic).
  user_set "$1" "$2" last_counter -1
  user_set "$1" "$2" last_udp -1
  user_set "$1" "$2" last_tcp -1
  user_set "$1" "$2" baseline_conns 1
  log_info "User $2 ($1): usage reset to 0"
  user_reevaluate "$1" "$2"
  user_usage_text "$1" "$2"
}
module_do_enable() { # name client
  require_user "$1" "$2"
  user_set "$1" "$2" status enabled
  user_set "$1" "$2" disabled_reason ""
  module_apply_users "$1"
  log_info "User $2 ($1) enabled."
  if user_expired "$1" "$2" || user_over_quota "$1" "$2"; then
    log_warn "User $2 is still over quota/expired; the quota checker will disable it again. Extend or raise the quota."
  fi
}
module_do_disable() { # name client (manual: never auto-re-enabled)
  require_user "$1" "$2"
  collect_usage_module "$1"
  user_set "$1" "$2" status disabled
  user_set "$1" "$2" disabled_reason manual
  module_apply_users "$1"
  log_info "User $2 ($1) disabled (manual)."
}

module_show_qr() { # name client
  local prefix="${MODULE_PREFIX[$1]}" profile
  profile="$("${prefix}_client_config" "$2")"
  if command -v qrencode >/dev/null 2>&1; then
    printf '%s\n' "$profile" | qrencode -t ANSIUTF8
  else
    log_warn "qrencode is not installed (apt-get install qrencode). Profile instead:"
    printf '%s\n' "$profile"
  fi
}

# module_dispatch NAME [args...]  -- the CLI contract for every bundle
module_dispatch() {
  local name="$1"; shift
  local prefix="${MODULE_PREFIX[$name]}"
  parse_flags "$@"
  local cmd="${ARGS[0]:-}"
  case "$cmd" in
    "" )
      require_root; check_os
      if module_installed "$name"; then
        if [ "$OPT_AUTO" = "1" ]; then module_status "$name";
        else module_management_menu "$name"; fi
      else
        if [ "$OPT_AUTO" != "1" ] && [ -z "$OPT_PORT" ]; then
          local p; p="$(prompt_value "Port for ${MODULE_TITLE[$name]} (empty = default)" "")"
          [ -n "$p" ] && OPT_PORT="$p"
        fi
        if [ "$OPT_AUTO" != "1" ] && [ -z "$OPT_DOMAIN" ]; then
          OPT_DOMAIN="$(prompt_value "Domain pointing at this server (empty = self-signed / IP)" "")"
        fi
        module_do_install "$name"
        local first; first="$(list_client_names "$name" | head -1)"
        [ -n "$first" ] && "${prefix}_client_config" "$first"
      fi
      ;;
    install)
      module_do_install "$name"
      local first_client; first_client="$(list_client_names "$name" | head -1)"
      if [ -n "$first_client" ]; then "${prefix}_client_config" "$first_client"; fi
      ;;
    add-client)
      require_root; [ -n "${ARGS[1]:-}" ] || die "Usage: $0 add-client NAME [--quota GB] [--days N]"
      if [ "$OPT_AUTO" != "1" ] && [ -t 0 ] && [ -z "$OPT_QUOTA" ] \
          && [ -z "$OPT_DAYS" ] && [ -z "$OPT_EXPIRES" ]; then
        prompt_user_limits
      fi
      module_do_add_client "$name" "${ARGS[1]}" ;;
    remove-client)
      require_root; [ -n "${ARGS[1]:-}" ] || die "Usage: $0 remove-client NAME"
      module_do_remove_client "$name" "${ARGS[1]}" ;;
    list-clients|list-users) user_list_table "$name" ;;
    usage)
      [ -n "${ARGS[1]:-}" ] || die "Usage: $0 usage NAME"
      require_user "$name" "${ARGS[1]}"
      collect_usage_module "$name"
      user_usage_text "$name" "${ARGS[1]}" ;;
    set-quota)
      require_root
      [ -n "${ARGS[1]:-}" ] && [ -n "${ARGS[2]:-}" ] \
        || die "Usage: $0 set-quota NAME GB"
      module_do_set_quota "$name" "${ARGS[1]}" "${ARGS[2]}" ;;
    set-expiry)
      require_root; [ -n "${ARGS[1]:-}" ] || die "Usage: $0 set-expiry NAME --days N"
      module_do_set_expiry "$name" "${ARGS[1]}" ;;
    extend)
      require_root
      [ -n "${ARGS[1]:-}" ] && [ -n "${ARGS[2]:-}" ] \
        || die "Usage: $0 extend NAME DAYS"
      module_do_extend "$name" "${ARGS[1]}" "${ARGS[2]}" ;;
    reset-usage)
      require_root; [ -n "${ARGS[1]:-}" ] || die "Usage: $0 reset-usage NAME"
      module_do_reset_usage "$name" "${ARGS[1]}" ;;
    enable)
      require_root; [ -n "${ARGS[1]:-}" ] || die "Usage: $0 enable NAME"
      module_do_enable "$name" "${ARGS[1]}" ;;
    disable)
      require_root; [ -n "${ARGS[1]:-}" ] || die "Usage: $0 disable NAME"
      module_do_disable "$name" "${ARGS[1]}" ;;
    restart)
      require_root; module_installed "$name" || die "${MODULE_TITLE[$name]} is not installed."
      module_restart "$name"; log_info "Restarted ${MODULE_TITLE[$name]}" ;;
    quota-check) quota_check_all ;;
    show-client)
      [ -n "${ARGS[1]:-}" ] || die "Usage: $0 show-client NAME"
      client_exists "$name" "${ARGS[1]}" || die "No such client: ${ARGS[1]}"
      "${prefix}_client_config" "${ARGS[1]}" ;;
    show-qr)
      [ -n "${ARGS[1]:-}" ] || die "Usage: $0 show-qr NAME"
      client_exists "$name" "${ARGS[1]}" || die "No such client: ${ARGS[1]}"
      module_show_qr "$name" "${ARGS[1]}" ;;
    status) module_status "$name" ;;
    print-config) "${prefix}_print_config" ;;
    uninstall) module_do_uninstall "$name" ;;
    --help|help) module_usage "$name" ;;
    *)
      if declare -F "${prefix}_extra_cmd" >/dev/null && "${prefix}_extra_cmd" "${ARGS[@]}"; then
        return 0
      fi
      module_usage "$name" >&2
      die "Unknown command: $cmd" ;;
  esac
}
