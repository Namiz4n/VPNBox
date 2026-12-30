#!/bin/bash
# shellcheck disable=SC2015
# User management: quota/expiry records for every protocol, delta
# accounting with mocked stats sources (incl. counter resets),
# auto-disable/re-enable, manual disable stickiness, guided prompts.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox
IP=203.0.113.9
export VPNBOX_MOCK_STATS_DIR="$SANDBOX/mock-stats"
mkdir -p "$VPNBOX_MOCK_STATS_DIR"

bash dist/vpnbox.sh all --auto --public-ip "$IP" --yes >/dev/null 2>&1
ok "install all (quota timer + canonical bundle)"
assert_file "$VPNBOX_SYSTEMD_DIR/vpnbox-quota.timer" "quota timer unit"
assert_file "$VPNBOX_SYSTEMD_DIR/vpnbox-quota.service" "quota service unit"
assert_file "$VPNBOX_BIN_DIR/vpnbox.sh" "canonical management bundle"

# add-client with quota/days on every protocol; table shows limits.
for mod in hysteria2 tuic wireguard openvpn cisco vless shadowsocks; do
  bash "dist/$mod.sh" add-client ali --quota 50 --days 30 >/dev/null 2>&1 \
    && ok "$mod add-client --quota 50 --days 30" \
    || not_ok "$mod add-client with limits"
  out="$(bash "dist/$mod.sh" list-clients)"
  assert_contains "$out" "50.00GiB" "$mod list shows quota"
  assert_contains "$out" "enabled" "$mod list shows status"
  assert_file "$VPNBOX_ETC_DIR/users/$mod/ali.conf" "$mod user record"
done
mode="$(stat -c %a "$VPNBOX_ETC_DIR/users/wireguard/ali.conf")"
[ "$mode" = "600" ] && ok "user record mode 600" || not_ok "user record mode $mode"

# Quota math: 1 GB = 1024^3 bytes; decimals allowed.
bash dist/wireguard.sh set-quota ali 0.5 >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage ali)" "512.00MiB" \
  "0.5 GB = 512 MiB"
bash dist/wireguard.sh set-quota ali 50 >/dev/null 2>&1

# Extend from max(now, expiry): +10 days on a 30-day user = 40 left.
bash dist/wireguard.sh extend ali 10 >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage ali)" "days_left: 40" \
  "extend adds to existing expiry"

# --- delta accounting with mocked stats ---
# WireGuard: cumulative transfer, then counter reset (restart).
pub="$(grep '^public=' "$VPNBOX_STATE_DIR/wireguard.clients/ali" | cut -d= -f2-)"
printf '%s\t1000000\t2000000\n' "$pub" >"$VPNBOX_MOCK_STATS_DIR/wireguard.txt"
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage ali)" "(3000000 bytes)" \
  "wg first poll counts cumulative from creation"
printf '%s\t1500000\t2500000\n' "$pub" >"$VPNBOX_MOCK_STATS_DIR/wireguard.txt"
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage ali)" "(4000000 bytes)" \
  "wg delta added"
printf '%s\t100\t200\n' "$pub" >"$VPNBOX_MOCK_STATS_DIR/wireguard.txt"
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage ali)" "(4000300 bytes)" \
  "wg counter reset counts from zero"

# Hysteria2 trafficStats JSON.
printf '{"ali":{"tx":5000,"rx":7000}}' >"$VPNBOX_MOCK_STATS_DIR/hysteria2.json"
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/hysteria2.sh usage ali)" "(12000 bytes)" \
  "hysteria2 trafficStats accounting"

# sing-box clash_api connections with auth_user rule attribution.
cat >"$VPNBOX_MOCK_STATS_DIR/vless.json" <<'EOF'
{"connections":[{"id":"c1","upload":1000,"download":9000,
 "rule":"auth_user=ali => route(direct)"},
 {"id":"c2","upload":5,"download":5,"rule":"ip_is_private=true => reject"}],
 "uploadTotal":1005,"downloadTotal":9005}
EOF
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/vless.sh usage ali)" "(10000 bytes)" \
  "sing-box clash_api per-user accounting"
# Same connection grows: only the delta is added.
sed -i 's/"download":9000/"download":19000/' "$VPNBOX_MOCK_STATS_DIR/vless.json"
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/vless.sh usage ali)" "(20000 bytes)" \
  "sing-box connection delta"

# OpenVPN status-version 2 CLIENT_LIST.
cat >"$VPNBOX_MOCK_STATS_DIR/openvpn-udp.status" <<'EOF'
TITLE,OpenVPN 2.6
HEADER,CLIENT_LIST,Common Name,Real Address,Virtual Address,Virtual IPv6 Address,Bytes Received,Bytes Sent,Connected Since,Connected Since (time_t),Username,Client ID,Peer ID,Data Channel Cipher
CLIENT_LIST,ali,198.51.100.7:51234,10.8.0.2,,3000,4000,2026-12-29 10:00:00,1797674531,UNDEF,0,0,AES-256-GCM
END
EOF
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/openvpn.sh usage ali)" "(7000 bytes)" \
  "openvpn status accounting"

# Cisco occtl show user blocks.
cat >"$VPNBOX_MOCK_STATS_DIR/cisco.txt" <<'EOF'
ID: 94
Username: ali   Groupname: (none)
RX: 48 (4800 bytes)   TX: 52 (5200 bytes)
EOF
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/cisco.sh usage ali)" "(10000 bytes)" \
  "cisco occtl accounting"

# --- enforcement: quota ---
bash dist/vless.sh set-quota ali 0.00001 >/dev/null 2>&1
assert_contains "$(bash dist/vless.sh usage ali)" "disabled(quota)" \
  "set-quota below used auto-disables"
assert_not_contains "$(cat "$VPNBOX_ETC_DIR/vless/config.json")" \
  '"name":"ali"' "disabled user removed from vless config"
bash dist/vless.sh set-quota ali 50 >/dev/null 2>&1
assert_contains "$(bash dist/vless.sh usage ali)" "status: enabled" \
  "raising quota re-enables auto-disabled user"
assert_contains "$(cat "$VPNBOX_ETC_DIR/vless/config.json")" \
  '"name":"ali"' "re-enabled user back in vless config"

# --- enforcement: expiry via checker + VPNBOX_NOW ---
bash dist/tuic.sh set-expiry ali --days 1 >/dev/null 2>&1
future=$(( $(date +%s) + 2 * 86400 ))
VPNBOX_NOW="$future" bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/tuic.sh usage ali)" "disabled(expired)" \
  "checker disables expired user"
bash dist/tuic.sh extend ali 30 >/dev/null 2>&1
assert_contains "$(bash dist/tuic.sh usage ali)" "status: enabled" \
  "extend re-enables expired user"

# --- manual disable is sticky ---
bash dist/wireguard.sh disable ali >/dev/null 2>&1
bash dist/wireguard.sh extend ali 30 >/dev/null 2>&1
bash dist/wireguard.sh set-quota ali 100 >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage ali)" "disabled(manual)" \
  "manual disable not auto-re-enabled by extend/set-quota"
assert_not_contains "$(cat "$VPNBOX_WG_DIR/wg0.conf")" "# ali" \
  "disabled wg peer removed from wg0.conf"
bash dist/wireguard.sh enable ali >/dev/null 2>&1
assert_contains "$(cat "$VPNBOX_WG_DIR/wg0.conf")" "# ali" \
  "enabled wg peer restored (same keys/profile)"

# Cisco lock/unlock + OpenVPN ccd disable file.
bash dist/cisco.sh disable ali >/dev/null 2>&1
assert_contains "$(grep '^ali:' "$VPNBOX_ETC_DIR/cisco/ocpasswd")" "ali:*:!" \
  "cisco user locked in ocpasswd"
bash dist/cisco.sh enable ali >/dev/null 2>&1
assert_not_contains "$(grep '^ali:' "$VPNBOX_ETC_DIR/cisco/ocpasswd")" "ali:*:!" \
  "cisco user unlocked"
bash dist/openvpn.sh disable ali >/dev/null 2>&1
assert_contains "$(cat "$VPNBOX_ETC_DIR/openvpn/ccd/ali")" "disable" \
  "openvpn ccd disable file"
bash dist/openvpn.sh enable ali >/dev/null 2>&1
assert_no_file "$VPNBOX_ETC_DIR/openvpn/ccd/ali" "openvpn ccd removed on enable"

# reset-usage zeroes and baselines counters.
bash dist/wireguard.sh reset-usage ali >/dev/null 2>&1
bash dist/vpnbox.sh quota-check >/dev/null 2>&1
assert_contains "$(bash dist/wireguard.sh usage ali)" "(0 bytes)" \
  "reset-usage zeroes (next poll is baseline)"

# Adoption: delete a record, list-clients recreates unlimited/never.
rm -f "$VPNBOX_ETC_DIR/users/shadowsocks/ali.conf"
out="$(bash dist/shadowsocks.sh list-clients)"
assert_contains "$out" "unlimited" "pre-2.1 client adopted unlimited"
assert_file "$VPNBOX_ETC_DIR/users/shadowsocks/ali.conf" "adopted record written"

# Guided add-client prompts (pty): username arg, quota + days prompts.
if command -v python3 >/dev/null 2>&1; then
  out="$(python3 - <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "dist/wireguard.sh", "add-client", "guided"])
os.write(fd, b"25\n15\n")
data = b""
try:
    while True:
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        data += chunk
except OSError:
    pass
os.waitpid(pid, 0)
sys.stdout.write(data.decode(errors="replace"))
PY
)"
  assert_contains "$out" "Traffic quota in GB" "guided quota prompt"
  assert_contains "$(bash dist/wireguard.sh usage guided)" "25.00GiB" \
    "guided quota saved"
  assert_contains "$(bash dist/wireguard.sh usage guided)" "days_left: 15" \
    "guided duration saved"
else
  printf '::warning::python3 missing; guided prompt test skipped\n' >&2
fi

# Uninstall removes user records; quota timer removed with last module.
bash dist/vpnbox.sh uninstall-all --yes >/dev/null 2>&1
assert_no_file "$VPNBOX_ETC_DIR/users/wireguard" "user records removed on uninstall"
assert_no_file "$VPNBOX_SYSTEMD_DIR/vpnbox-quota.timer" \
  "quota timer removed with last protocol"

finish
