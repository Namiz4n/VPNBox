#!/bin/bash
# shellcheck disable=SC2015
# Telegram bot: python unit tests (mocked API/runner), embedded bot
# matches bot/vpnbox_bot.py, sandboxed install/status/test-message/
# change-admins/uninstall against a local mock Bot API server.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox
IP=203.0.113.9

if command -v python3 >/dev/null 2>&1; then
  if python3 -m unittest tests/test_bot.py >/dev/null 2>&1; then
    ok "bot python unit tests (allowlist, flow, confirmations)"
  else
    not_ok "bot python unit tests"
    python3 -m unittest tests/test_bot.py 2>&1 | tail -20 >&2 || true
  fi
  python3 -m py_compile bot/vpnbox_bot.py \
    && ok "bot py_compile" || not_ok "bot py_compile"
else
  printf '::warning::python3 missing; bot tests skipped\n' >&2
  finish
  exit 0
fi

# Embedded copy in the bundle is byte-identical to the source.
awk '/^VPNBOX_BOT_PY_EOF$/{flag=0} flag{print} /cat >.*VPNBOX_BOT_PY_EOF/{flag=1}' \
  dist/telegram.sh >"$SANDBOX/embedded_bot.py"
if diff -q bot/vpnbox_bot.py "$SANDBOX/embedded_bot.py" >/dev/null; then
  ok "embedded bot matches bot/vpnbox_bot.py"
else
  not_ok "embedded bot differs from bot/vpnbox_bot.py"
fi

# Mock Bot API server (records requests, answers getMe/sendMessage).
cat >"$SANDBOX/mock_tg.py" <<'PY'
import http.server, json, sys
log_path, port = sys.argv[1], int(sys.argv[2])
class Handler(http.server.BaseHTTPRequestHandler):
    def _reply(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode(errors="replace")
        with open(log_path, "a") as fh:
            fh.write(self.path + " " + body + "\n")
        if self.path.endswith("/getMe"):
            result = {"id": 1, "is_bot": True, "username": "vpnbox_test_bot"}
        else:
            result = {"message_id": 1}
        data = json.dumps({"ok": True, "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    do_GET = _reply
    do_POST = _reply
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY
: >"$SANDBOX/tg-requests.log"
python3 "$SANDBOX/mock_tg.py" "$SANDBOX/tg-requests.log" 19191 &
MOCK_PID=$!
trap 'kill $MOCK_PID 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT
sleep 1
export VPNBOX_TG_API_BASE="http://127.0.0.1:19191"
export VPNBOX_BOT_TOKEN="123456:TEST-TOKEN-not-real"

bash dist/vpnbox.sh wireguard install --auto --public-ip "$IP" >/dev/null 2>&1
out="$(bash dist/vpnbox.sh telegram install --auto --admins 111222333 2>&1)"
assert_contains "$out" "@vpnbox_test_bot" "bot install validates via getMe"
assert_not_contains "$out" "TEST-TOKEN" "token never printed"
assert_file "$VPNBOX_ETC_DIR/bot.conf" "bot.conf written"
mode="$(stat -c %a "$VPNBOX_ETC_DIR/bot.conf")"
[ "$mode" = "600" ] && ok "bot.conf mode 600" || not_ok "bot.conf mode $mode"
assert_file "$VPNBOX_BIN_DIR/vpnbox_bot.py" "bot program installed"
assert_file "$VPNBOX_SYSTEMD_DIR/vpnbox-bot.service" "bot systemd unit"
assert_contains "$(bash dist/vpnbox.sh telegram status)" "111222333" \
  "bot status shows admins"
assert_not_contains "$(bash dist/vpnbox.sh telegram status)" "TEST-TOKEN" \
  "bot status hides token"

bash dist/vpnbox.sh telegram test-message >/dev/null 2>&1
assert_contains "$(cat "$SANDBOX/tg-requests.log")" "sendMessage" \
  "test-message hits Bot API"
assert_contains "$(cat "$SANDBOX/tg-requests.log")" "111222333" \
  "test-message addressed to admin"

bash dist/vpnbox.sh telegram change-admins --admins 444555666 >/dev/null 2>&1
assert_contains "$(bash dist/vpnbox.sh telegram status)" "444555666" \
  "change-admins updates allowlist"

# Quota-expiry notification goes through the same bot config.
bash dist/wireguard.sh add-client expiring --quota 0 --days 1 >/dev/null 2>&1
future=$(( $(date +%s) + 2 * 86400 ))
VPNBOX_NOW="$future" bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage expiring)" "disabled(expired)" \
  "expiry enforcement with bot configured"
# sendMessage count grew (notification to the new admin).
assert_contains "$(cat "$SANDBOX/tg-requests.log")" "444555666" \
  "quota/expiry notification sent to admin"

bash dist/vpnbox.sh telegram uninstall --yes >/dev/null 2>&1
assert_no_file "$VPNBOX_ETC_DIR/bot.conf" "bot.conf removed on uninstall"
assert_no_file "$VPNBOX_BIN_DIR/vpnbox_bot.py" "bot program removed"
assert_no_file "$VPNBOX_SYSTEMD_DIR/vpnbox-bot.service" "bot unit removed"
assert_contains "$(bash dist/vpnbox.sh telegram status)" "not installed" \
  "bot status after uninstall"

kill $MOCK_PID 2>/dev/null || true
wait $MOCK_PID 2>/dev/null || true
finish
