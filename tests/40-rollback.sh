#!/bin/bash
# shellcheck disable=SC2015
# Rollback: a failed install undoes only its own module; tracked files
# are restored/deleted; port conflicts fail cleanly.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox
IP=203.0.113.9

bash dist/vless.sh install --auto --public-ip "$IP" >/dev/null 2>&1
ok "vless installed (tcp/443)"

# Cisco on tcp/443 must conflict with VLESS and roll back.
if bash dist/cisco.sh install --auto --public-ip "$IP" --port 443 >/dev/null 2>&1; then
  not_ok "cisco --port 443 should conflict with vless"
else
  ok "cisco --port 443 conflicts with vless"
fi
assert_contains "$(bash dist/cisco.sh status)" "not installed" "cisco not marked installed after failure"
assert_contains "$(bash dist/vless.sh status)" "installed" "vless untouched by cisco rollback"

# File-level rollback primitives.
export VPNBOX_TEST_NO_DISPATCH=1
# shellcheck disable=SC1091
source dist/vpnbox.sh
mkdir -p "$SANDBOX/rb"
printf 'original\n' >"$SANDBOX/rb/keep.conf"
rollback_begin
rollback_track_file "$SANDBOX/rb/keep.conf"
rollback_track_file "$SANDBOX/rb/new.conf"
printf 'modified\n' >"$SANDBOX/rb/keep.conf"
printf 'new\n' >"$SANDBOX/rb/new.conf"
rollback_run >/dev/null 2>&1
[ "$(cat "$SANDBOX/rb/keep.conf")" = "original" ] && ok "rollback restores modified file" || not_ok "rollback restore"
assert_no_file "$SANDBOX/rb/new.conf" "rollback deletes created file"

# safe_rm_rf guards.
if (safe_rm_rf / "$SANDBOX") 2>/dev/null; then not_ok "safe_rm_rf refuses /"; else ok "safe_rm_rf refuses /"; fi
if (safe_rm_rf /etc/passwd "$SANDBOX") 2>/dev/null; then not_ok "safe_rm_rf refuses outside prefix"; else ok "safe_rm_rf refuses outside prefix"; fi

finish
