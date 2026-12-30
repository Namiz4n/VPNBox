# VPNBox

Bash installers/managers for a Debian/Ubuntu VPS. One shared library plus
one module per protocol, bundled into single-file scripts. Version 2.0.0
was a complete rewrite: Hysteria2, TUIC v5, WireGuard, OpenVPN, Cisco
(ocserv), VLESS+REALITY, Shadowsocks 2022. Legacy protocols are gone.
Version 2.1.0 adds per-user quota/expiry management for all protocols
plus a Telegram management bot.

## Layout

- `src/lib/*.sh` — shared library, concatenated in filename order:
  `00-core` (logging, guards, flags, secrets, state/client stores,
  backup/rollback, safe_rm_rf, verified downloads, shared sing-box,
  TLS helper), `10-prompt`, `20-net` (public IP, port/subnet registry,
  firewall, NAT/MSS/ip_forward), `30-dispatch` (generic CLI contract),
  `40-users` (user registry quota/expiry, delta accounting, quota
  checker, Telegram notify, shared quota timer + canonical bundle).
- `bot/vpnbox_bot.py` — Telegram bot (Python 3 stdlib only); build.sh
  embeds it into the telegram module at @@BOT_PY@@. `src/modules/
  telegram.sh` is NOT module_registered (Install ALL skips it); menu
  entry + `telegram` command + dist/telegram.sh standalone.
- `src/modules/<name>.sh` — one file per protocol; ends with
  `module_register <name> "<title>" "<description>" <prefix>`, functions
  are `<prefix>_*` (install/render/add_client/remove_client/
  client_config/uninstall/status/print_config/ports).
- `src/dispatcher.sh` — entry point of `dist/<name>.sh`; `@@MODULE@@` is
  replaced by `build.sh`. `src/menu.sh` — entry of `dist/vpnbox.sh`.
- `build.sh` — generates `dist/<name>.sh`, `dist/vpnbox.sh`,
  `dist/SHA256SUMS`. **dist/ is committed; CI rebuilds and fails on diff.**
- `tests/*.sh` — plain bash, sandboxed, run from the repository root.
- `docs/SOURCES.md` — pinned upstream versions/checksums and sources.

## Architecture decisions

- TUIC/VLESS/Shadowsocks share ONE pinned sing-box binary
  (`/usr/local/lib/vpnbox/sing-box/`) with separate config + systemd unit
  per module and a marker file per user module; uninstalling one never
  removes the binary while another module needs it. Standalone bundles
  contain the same logic, so they work alone.
- Hysteria2 uses its own pinned official binary.
- Port plan (conflict-free with all 7 installed): Hysteria2 UDP 443,
  VLESS TCP 443, TUIC UDP 10443, WireGuard UDP 51820, OpenVPN UDP+TCP
  1194, Cisco TCP+UDP 8443, Shadowsocks TCP+UDP 8388. The registry in
  `/var/lib/vpnbox/registry.tsv` enforces it.
- Subnets: WireGuard 10.66.66.0/24 (+fd42:42:42::/64 optional),
  OpenVPN 10.8.0.0/24 + 10.8.1.0/24, Cisco 10.9.0.0/24.

## Rules

- Clean-room: official docs/man pages only. Pinned, checksum-verified
  third-party binaries (hysteria, sing-box) are stated plainly in README.
- Verify every package name, option and URL before using it; never
  invent options. Validators: `sing-box check`, hysteria boot test,
  `wg-quick strip`, `openvpn --config`, `ocserv --test-config`.
- NEVER run installers on the dev machine. Static + sandboxed checks.
- Every `rm -rf` on a variable path goes through `safe_rm_rf PATH PREFIX`.
- Style: `#!/bin/bash`, `set -euo pipefail`, root check, OS guard
  (Debian 12/13, Ubuntu 22.04/24.04/26.04), idempotent, backup before
  editing, rollback on install failure, full uninstall, secrets 0600 and
  never printed outside show-client/show-qr. LF only.
- CLI: no args = guided install or management menu; commands install,
  add-client [--quota GB] [--days N|--expires DATE], remove-client,
  list-clients (quota table), usage, set-quota, set-expiry, extend,
  reset-usage, enable, disable, show-client, show-qr, status, restart,
  print-config, uninstall, --help; flags --auto --yes --public-ip
  --domain --port --obfs --sni --dns --email --quota --days --expires
  --never --admins. Menu bundle adds `all --auto --protocols a,b`,
  `status`, `show-all`, `uninstall-all`, `telegram ...`, `quota-check`.
- Users (v2.1): records /etc/vpnbox/users/<proto>/<name>.conf (0600),
  1 GB = 1024^3 bytes, quota 0 = unlimited, expiry 0 = never.
  vpnbox-quota.timer runs the checker every minute (samples
  connection-based sources ~50s); auto-disable preserves credentials,
  manual disable is never auto-re-enabled. Accounting: wg transfer,
  hysteria trafficStats /traffic+/kick (127.0.0.1:19091), sing-box
  clash_api /connections + auth_user route rules (19092-19094; the
  pinned binary has NO with_v2ray_api), openvpn status v2 + ccd
  disable + management kill, occtl show user + ocpasswd -l/-u +
  occtl terminate. Canonical bundle /usr/local/lib/vpnbox/vpnbox.sh
  is what the timer and bot call; refreshed by all-in-one installs.
- Bot: allowlisted admin IDs, private chats only, argv-only bundle
  calls, confirmation buttons for destructive actions, token 0600 in
  /etc/vpnbox/bot.conf, never logged. Install/uninstall from bot uses
  --auto defaults.

## Test hooks (tests only)

- `VPNBOX_TEST_ROOT=1` skip root check; `VPNBOX_TEST_OS=ubuntu:24.04`
  pretend os-release; `VPNBOX_TEST_SANDBOX=1` apt/systemd/firewall/NAT
  become logged no-ops; `VPNBOX_TEST_STOP_BEFORE_CHANGES=1` guided flow
  exits before first system change; `VPNBOX_TEST_NO_DISPATCH=1` source a
  bundle without running it; `VPNBOX_BIN_CACHE=dir` use pre-downloaded
  pinned binaries (checksum still verified); `VPNBOX_TEST_ALLOW_STUB=1`
  stub binaries when no cache (CI default).
- Path redirects: `VPNBOX_ETC_DIR`, `VPNBOX_STATE_DIR`, `VPNBOX_BIN_DIR`,
  `VPNBOX_SYSTEMD_DIR`, `VPNBOX_WG_DIR`, `VPNBOX_OVPN_DIR`,
  `VPNBOX_OCSERV_DIR`, `VPNBOX_SYSCTL_FILE`, `VPNBOX_USERS_DIR`,
  `VPNBOX_RUN_DIR`.
- `VPNBOX_MOCK_STATS_DIR` — mocked accounting sources for tests
  (wireguard.txt, hysteria2.json, tuic/vless/shadowsocks.json clash
  format, openvpn-{udp,tcp}.status, cisco.txt occtl format).
  `VPNBOX_NOW` — pretend epoch for expiry tests.
  `VPNBOX_QUOTA_SAMPLE_SECONDS` — checker sampling window (timer: 50).
  `VPNBOX_TG_API_BASE` — mock Bot API base; `VPNBOX_BOT_TOKEN` —
  bot install automation (env only, never a flag).

## Checks before every commit

```
bash build.sh
shellcheck dist/*.sh build.sh tests/*.sh
for t in tests/0*.sh; do bash "$t"; done
```

## Status (2026-12-29)

- v2 rewrite + v2.1 user management/Telegram bot complete locally;
  NOT yet pushed (GitHub App lacks VPNBox repo access), NOT yet run
  on a real VPS.
- Sandboxed tests pass (incl. mocked accounting + mocked Bot API);
  sing-box check, hysteria boot + trafficStats/kick, and sing-box
  clash_api auth_user attribution validated with real pinned
  binaries. Still needs: throwaway-VPS run (all 7, ACME with real
  domain, Cisco Secure Client, provider NAT/firewall, real Telegram
  bot, quota enforcement against live traffic).
