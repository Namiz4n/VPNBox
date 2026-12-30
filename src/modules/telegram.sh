# shellcheck shell=bash
# Telegram management bot module (not a protocol; no module_register,
# so Install ALL never tries to install it). The bot program is
# Python 3 standard library only, embedded below by build.sh from
# bot/vpnbox_bot.py so the single-file bundle stays self-contained.
#
# Setup: create a bot with @BotFather, get your numeric Telegram ID
# (e.g. via @userinfobot), then run:  vpnbox.sh telegram install
# The token is read with hidden input, stored 0600 in
# /etc/vpnbox/bot.conf, and never printed or logged.

tg_bot_py() { printf '%s/vpnbox_bot.py\n' "$VPNBOX_BIN_DIR"; }
tg_installed() { [ -f "$(bot_conf_file)" ] && [ -f "$(tg_bot_py)" ]; }

tg_write_bot() {
  ensure_dir "$VPNBOX_BIN_DIR" 0755
  rollback_track_file "$(tg_bot_py)"
  cat >"$(tg_bot_py).tmp" <<'VPNBOX_BOT_PY_EOF'
@@BOT_PY@@
VPNBOX_BOT_PY_EOF
  chmod 0755 "$(tg_bot_py).tmp"
  mv -f -- "$(tg_bot_py).tmp" "$(tg_bot_py)"
}

tg_usage() {
  cat <<EOF
VPNBox $VPNBOX_VERSION - Telegram management bot
Usage: $0 telegram [command] [flags]
  (no command)     guided setup, or status if installed
  install          set up the bot (token + admin IDs, hidden input)
  status           bot service + config status (token never shown)
  change-admins    replace admin Telegram IDs (--admins 111,222)
  test-message     send a test message to every admin
  uninstall        remove bot service, program and config
Flags: --auto --yes --admins ID,ID
Automation: VPNBOX_BOT_TOKEN=... $0 telegram install --auto --admins 111
(token via environment only, never as a flag: flags leak into ps/history)
EOF
}

# Validate a token with getMe. Sandbox without a mock API base skips
# the network. Prints the bot username on success.
tg_validate_token() { # token
  local token="$1" response
  [[ "$token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] \
    || die "Invalid bot token format (expected 123456:ABC-...)."
  if is_sandbox && [ -z "${VPNBOX_TG_API_BASE:-}" ]; then
    printf 'sandbox-bot\n'
    return 0
  fi
  response="$(printf 'url = "%s/bot%s/getMe"\n' "$(tg_api_base)" "$token" \
    | curl -fsS --max-time 15 -K - 2>/dev/null || true)"
  [ -n "$response" ] \
    || die "Could not reach the Telegram API to validate the token."
  local username
  username="$(printf '%s' "$response" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    print(data["result"]["username"] if data.get("ok") else "")
except Exception:
    print("")
')"
  [ -n "$username" ] || die "Telegram rejected this bot token (getMe failed)."
  printf '%s\n' "$username"
}

tg_valid_admins() { [[ "$1" =~ ^[0-9]+(,[0-9]+)*$ ]]; }

tg_install() {
  require_root; check_os
  # The bot drives every protocol through the canonical all-in-one
  # bundle; refuse a standalone-only setup that could not work.
  if ! bundle_is_all_in_one "$0" && ! bundle_is_all_in_one "$(canonical_bundle)"; then
    die "Install the bot from the all-in-one bundle: sudo bash vpnbox.sh telegram install"
  fi
  local token="${VPNBOX_BOT_TOKEN:-}" admins="${OPT_ADMINS:-}"
  if [ -z "$token" ]; then
    if [ "$OPT_AUTO" = "1" ] || [ ! -t 0 ]; then
      die "No bot token: set VPNBOX_BOT_TOKEN or run interactively."
    fi
    printf 'Bot token from @BotFather (input hidden): ' >&2
    IFS= read -rs token || token=""
    printf '\n' >&2
  fi
  if [ -z "$admins" ]; then
    admins="$(prompt_value \
      "Admin Telegram user ID(s), comma-separated (get yours via @userinfobot)" \
      "$(bot_conf_get admins "")")"
  fi
  tg_valid_admins "$admins" \
    || die "Invalid admin IDs: $admins (numeric IDs, comma-separated)"
  local username
  username="$(tg_validate_token "$token")"
  apt_install python3 curl
  rollback_begin
  if ! ( set -euo pipefail
    canonical_bundle_refresh
    ensure_dir "$VPNBOX_ETC_DIR" 0700
    rollback_track_file "$(bot_conf_file)"
    printf 'token=%s\nadmins=%s\n' "$token" "$admins" \
      | write_file "$(bot_conf_file)" 0600
    tg_write_bot
    systemd_write_unit "vpnbox-bot.service" <<EOF
[Unit]
Description=VPNBox Telegram management bot
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 $(tg_bot_py)
Environment=VPNBOX_BOT_CONF=$(bot_conf_file)
Environment=VPNBOX_BUNDLE=$(canonical_bundle)
Restart=on-failure
RestartSec=5
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    systemd_enable_start vpnbox-bot.service
  ); then
    rollback_run
    die "Telegram bot setup failed and was rolled back."
  fi
  rollback_commit
  log_info "Telegram bot @$username installed for admin(s): $admins"
  log_info "Open the bot in Telegram and send /start."
}

tg_status() {
  if tg_installed; then
    printf 'Telegram bot: installed\n'
    printf '  service   : %s (vpnbox-bot)\n' \
      "$(systemd_is_active vpnbox-bot.service)"
    printf '  admins    : %s\n' "$(bot_conf_get admins -)"
    printf '  quota timer: %s (vpnbox-quota.timer)\n' \
      "$(systemd_is_active vpnbox-quota.timer)"
  else
    printf 'Telegram bot: not installed\n'
  fi
}

tg_change_admins() {
  require_root
  tg_installed || die "Telegram bot is not installed."
  local admins="${OPT_ADMINS:-}"
  if [ -z "$admins" ]; then
    admins="$(prompt_value "Admin Telegram user ID(s), comma-separated" \
      "$(bot_conf_get admins "")")"
  fi
  tg_valid_admins "$admins" \
    || die "Invalid admin IDs: $admins (numeric IDs, comma-separated)"
  local token; token="$(bot_conf_get token "")"
  printf 'token=%s\nadmins=%s\n' "$token" "$admins" \
    | write_file "$(bot_conf_file)" 0600
  systemd_restart vpnbox-bot.service
  log_info "Bot admins updated: $admins"
}

tg_test_message() {
  tg_installed || die "Telegram bot is not installed."
  tg_notify_admins "✅ ربات مدیریت VPNBox فعال است."
  log_info "Test message sent to bot admin(s)."
}

tg_uninstall() {
  require_root
  if [ "$OPT_YES" != "1" ]; then
    prompt_yes_no "Remove the Telegram bot (service, program, config)?" "n" \
      || { log_info "Cancelled."; return 0; }
  fi
  systemd_stop_disable vpnbox-bot.service
  rm -f -- "$VPNBOX_SYSTEMD_DIR/vpnbox-bot.service" \
           "$(tg_bot_py)" "$(bot_conf_file)" \
           "$VPNBOX_STATE_DIR/bot-offset"
  if ! is_sandbox; then systemctl daemon-reload >/dev/null 2>&1 || true; fi
  log_info "Telegram bot removed."
}

tg_dispatch() {
  parse_flags "$@"
  local cmd="${ARGS[0]:-}"
  case "$cmd" in
    "") if tg_installed; then tg_status; else tg_install; fi ;;
    install|setup) tg_install ;;
    status) tg_status ;;
    change-admins) tg_change_admins ;;
    test-message) tg_test_message ;;
    uninstall) tg_uninstall ;;
    --help|help) tg_usage ;;
    *) tg_usage >&2; die "Unknown telegram command: $cmd" ;;
  esac
}
