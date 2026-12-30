# shellcheck shell=bash
# VPNBox main menu + "all" automation. Concatenated after lib + modules
# by build.sh into dist/vpnbox.sh.

menu_banner() {
  printf '==============================================================\n'
  printf ' VPNBox %s - Hysteria2 / TUIC / WireGuard / OpenVPN / Cisco\n' "$VPNBOX_VERSION"
  printf '            + VLESS+REALITY / Shadowsocks 2022 (Wi-Fi extras)\n'
  printf '            Users: quota + expiry per protocol, Telegram bot\n'
  printf '==============================================================\n'
}

# menu_install_all: interactive multi-select, or --protocols list.
menu_install_all() {
  require_root; check_os
  local -a chosen=()
  if [ -n "$OPT_PROTOCOLS" ]; then
    local IFS=,
    # shellcheck disable=SC2206
    chosen=($OPT_PROTOCOLS)
    unset IFS
  elif [ "$OPT_AUTO" = "1" ]; then
    chosen=("${MODULE_NAMES[@]}")
  else
    printf 'Install which protocols? (comma list, or "all")\n' >&2
    local i=1 name
    for name in "${MODULE_NAMES[@]}"; do
      printf '  %-12s %s\n' "$name" "${MODULE_TITLE[$name]}" >&2; i=$((i + 1))
    done
    local answer
    answer="$(prompt_value "Protocols" "all")"
    if [ "$answer" = "all" ]; then
      chosen=("${MODULE_NAMES[@]}")
    else
      local IFS=,
      # shellcheck disable=SC2206
      chosen=($answer)
      unset IFS
    fi
  fi
  local name
  for name in "${chosen[@]}"; do
    module_known "$name" || die "Unknown protocol: $name (known: ${MODULE_NAMES[*]})"
  done
  # Stop at the first failure; that module rolls itself back, earlier
  # modules stay installed.
  for name in "${chosen[@]}"; do
    log_info "=== Installing ${MODULE_TITLE[$name]} ==="
    module_do_install "$name"
  done
  log_info "Done. Installed: ${chosen[*]}"
  menu_show_all_clients
}

menu_status_all() {
  local name
  for name in "${MODULE_NAMES[@]}"; do module_status "$name"; printf '\n'; done
  tg_status
  printf 'Quota checker: %s (vpnbox-quota.timer, every minute)\n' \
    "$(systemd_is_active vpnbox-quota.timer)"
}
menu_show_all_clients() {
  local name client prefix
  for name in "${MODULE_NAMES[@]}"; do
    module_installed "$name" || continue
    prefix="${MODULE_PREFIX[$name]}"
    while read -r client; do
      [ -n "$client" ] || continue
      printf '\n--- %s / %s ---\n' "${MODULE_TITLE[$name]}" "$client"
      "${prefix}_client_config" "$client"
    done <<EOF
$(list_client_names "$name")
EOF
  done
}
menu_uninstall_all() {
  require_root
  if [ "$OPT_YES" != "1" ]; then
    prompt_yes_no "Remove ALL VPNBox protocols and clients?" "n" \
      || { log_info "Cancelled."; return 0; }
  fi
  local name saved_yes="$OPT_YES"
  OPT_YES=1
  for name in "${MODULE_NAMES[@]}"; do
    if module_installed "$name"; then module_do_uninstall "$name"; fi
  done
  if tg_installed; then tg_uninstall; fi
  OPT_YES="$saved_yes"
}

menu_main() {
  parse_flags "$@"
  local cmd="${ARGS[0]:-}"
  case "$cmd" in
    all) menu_install_all; return 0 ;;
    status) menu_status_all; return 0 ;;
    telegram) tg_dispatch "${ARGS[@]:1}"; return 0 ;;
    quota-check) quota_check_all; return 0 ;;
    uninstall-all) menu_uninstall_all; return 0 ;;
    show-all) menu_show_all_clients; return 0 ;;
    --help|help)
      cat <<EOF
VPNBox $VPNBOX_VERSION
Usage: $0 [command] [flags]
  (no command)     interactive menu
  all              install protocols: --protocols a,b (default: all)
                   e.g. $0 all --auto --protocols hysteria2,vless \\
                          --public-ip 203.0.113.9 --domain vpn.example.com --yes
  status           status of every protocol
  show-all         every client profile
  uninstall-all    remove everything
  <protocol> ...   run one module, e.g. $0 wireguard add-client phone
                   add-client NAME --quota GB --days N (0 = unlimited/never)
  telegram ...     Telegram management bot: install/status/uninstall
Protocols: ${MODULE_NAMES[*]}
EOF
      return 0 ;;
    "")
      ;;
    *)
      if module_known "$cmd"; then
        module_dispatch "$cmd" "${ARGS[@]:1}"
        return 0
      fi
      die "Unknown command: $cmd (see --help)" ;;
  esac

  require_root; check_os
  menu_banner >&2
  local -a labels=()
  local name
  for name in "${MODULE_NAMES[@]}"; do
    local mark="[ ]"
    if module_installed "$name"; then mark="[x]"; fi
    labels+=("$mark ${MODULE_TITLE[$name]} - ${MODULE_DESC[$name]}")
  done
  labels+=("Telegram management bot" "Install ALL (choose which)" \
           "Status of all" "Show all client configs" \
           "Uninstall ALL" "Quit")
  local total=${#labels[@]}
  while true; do
    local choice
    choice="$(prompt_choice "Choose a protocol or action:" "${labels[@]}")"
    if [ "$choice" -le "${#MODULE_NAMES[@]}" ]; then
      module_dispatch "${MODULE_NAMES[$((choice - 1))]}"
    elif [ "$choice" -eq $((total - 5)) ]; then tg_dispatch
    elif [ "$choice" -eq $((total - 4)) ]; then menu_install_all
    elif [ "$choice" -eq $((total - 3)) ]; then menu_status_all
    elif [ "$choice" -eq $((total - 2)) ]; then menu_show_all_clients
    elif [ "$choice" -eq $((total - 1)) ]; then menu_uninstall_all
    else return 0; fi
    [ -t 0 ] || return 0
    # refresh installed marks
    labels=()
    for name in "${MODULE_NAMES[@]}"; do
      local mark="[ ]"
      if module_installed "$name"; then mark="[x]"; fi
      labels+=("$mark ${MODULE_TITLE[$name]} - ${MODULE_DESC[$name]}")
    done
    labels+=("Telegram management bot" "Install ALL (choose which)" \
             "Status of all" "Show all client configs" \
             "Uninstall ALL" "Quit")
  done
}

if [ "${VPNBOX_TEST_NO_DISPATCH:-0}" != "1" ]; then
  menu_main "$@"
fi
