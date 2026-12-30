#!/bin/bash
# shellcheck disable=SC2015
# Uninstall: files/state/registry cleaned; shared sing-box binary
# survives until its last user module is removed.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox
IP=203.0.113.9

bash dist/vpnbox.sh all --auto --protocols tuic,vless,shadowsocks,wireguard \
  --public-ip "$IP" --yes >/dev/null 2>&1
ok "installed tuic+vless+shadowsocks+wireguard"
assert_file "$VPNBOX_BIN_DIR/sing-box/sing-box" "shared sing-box binary present"

bash dist/tuic.sh uninstall --yes >/dev/null 2>&1
assert_no_file "$VPNBOX_ETC_DIR/tuic" "tuic config dir removed"
assert_no_file "$VPNBOX_STATE_DIR/tuic.state" "tuic state removed"
assert_file "$VPNBOX_BIN_DIR/sing-box/sing-box" "sing-box survives tuic uninstall"
assert_contains "$(bash dist/vless.sh status)" "installed" "vless still installed"

bash dist/vless.sh uninstall --yes >/dev/null 2>&1
bash dist/shadowsocks.sh uninstall --yes >/dev/null 2>&1
assert_no_file "$VPNBOX_BIN_DIR/sing-box" "sing-box removed with last user module"

bash dist/wireguard.sh uninstall --yes >/dev/null 2>&1
assert_no_file "$VPNBOX_WG_DIR/wg0.conf" "wg0.conf removed"
if [ -s "$VPNBOX_STATE_DIR/registry.tsv" ]; then
  not_ok "registry not empty after uninstall-all modules: $(cat "$VPNBOX_STATE_DIR/registry.tsv")"
else
  ok "registry empty after uninstalls"
fi

# uninstall-all via menu bundle
bash dist/vpnbox.sh all --auto --protocols hysteria2,cisco --public-ip "$IP" --yes >/dev/null 2>&1
bash dist/vpnbox.sh uninstall-all --yes >/dev/null 2>&1
assert_contains "$(bash dist/hysteria2.sh status)" "not installed" "uninstall-all removes hysteria2"
assert_contains "$(bash dist/cisco.sh status)" "not installed" "uninstall-all removes cisco"

finish
