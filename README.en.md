# VPNBox 2.1

Simple VPN installers/managers for a Debian/Ubuntu VPS, rewritten from
scratch. Seven modern protocols, one menu, no legacy protocols.

[README فارسی](README.md)

## Protocols

| Protocol | Default port | Good for |
|---|---|---|
| Hysteria2 | UDP 443 | Lossy/slow networks, high speed (QUIC) |
| TUIC v5 | UDP 10443 | Low latency over UDP (served by sing-box) |
| WireGuard | UDP 51820 | Full tunnel, low battery use |
| OpenVPN | UDP+TCP 1194 | Maximum compatibility, TCP fallback |
| Cisco (ocserv) | TCP+UDP 8443 | Cisco Secure Client and OpenConnect |
| VLESS + REALITY | TCP 443 | Restricted Wi-Fi where only TCP/443 passes |
| Shadowsocks 2022 | TCP+UDP 8388 | Lightweight, multi-user |

"Cisco" means the ocserv server speaking the AnyConnect protocol; it is
not proprietary Cisco software, but Cisco Secure Client connects to it.
TUIC, VLESS and Shadowsocks run on the pinned official sing-box binary;
Hysteria2 runs on the pinned official apernet/hysteria binary. Both are
SHA256-verified at install time.

## Requirements

- Debian 12/13 or Ubuntu 22.04/24.04/26.04 server with root
- The ports above open in your cloud firewall (the script configures
  the server's own ufw/firewalld/iptables, not the cloud panel)
- Optional but recommended: a domain pointing at the server, for valid
  Hysteria2/TUIC/Cisco certificates. Without one, a self-signed cert is
  generated and clients warn once.

## Quick start

Download first, read it, then run it (never pipe straight into bash):

```bash
curl -fsSLO https://raw.githubusercontent.com/Namiz4n/VPNBox/main/dist/vpnbox.sh
less vpnbox.sh
sudo bash vpnbox.sh          # interactive menu
```

Install everything, or a chosen subset, unattended:

```bash
sudo bash vpnbox.sh all --auto --yes
sudo bash vpnbox.sh all --auto --protocols hysteria2,vless,wireguard \
  --public-ip 203.0.113.9 --domain vpn.example.com --yes
```

Each protocol also has a standalone bundle:

```bash
curl -fsSLO https://raw.githubusercontent.com/Namiz4n/VPNBox/main/dist/wireguard.sh
sudo bash wireguard.sh                 # guided install / management menu
sudo bash wireguard.sh add-client phone
sudo bash wireguard.sh show-qr phone
sudo bash wireguard.sh list-clients
sudo bash wireguard.sh remove-client phone
sudo bash wireguard.sh status
sudo bash wireguard.sh uninstall
```

Every module supports: `install, add-client, remove-client,
list-clients, usage, set-quota, set-expiry, extend, reset-usage,
enable, disable, show-client, show-qr, status, restart, print-config,
uninstall, --help` and flags `--auto --yes --public-ip --domain --port
--obfs --sni --dns --email --quota --days --expires --never`.

## Which protocol for restricted Wi-Fi?

- **Only TCP/443 passes** (hotel, university, strict public Wi-Fi):
  **VLESS + REALITY** on TCP 443 first; traffic looks like HTTPS.
  Then OpenVPN TCP or Cisco on 8443.
- **UDP passes but the link is lossy**: **Hysteria2** (UDP 443) or TUIC.
- **QUIC/HTTP3 is blocked/throttled but UDP is free**:
  Hysteria2 with `--obfs salamander`.
- **Full-system tunnel, low battery**: WireGuard.
- **Official Cisco client required**: Cisco (ocserv). Move it to 443
  with `--port 443` if VLESS is not installed.
- **Lightest option**: Shadowsocks 2022.

## Per-protocol notes

- **Hysteria2**: per-client userpass auth, HTTP/3 masquerade proxy,
  automatic ACME with `--domain` (TCP/80 must be reachable), otherwise
  self-signed with `insecure=1` in the client URI. Output:
  `hysteria2://` URI + YAML snippet.
- **TUIC v5**: per-client UUID+password, bbr congestion control, ALPN
  h3. Output: `tuic://` URI + sing-box outbound JSON.
- **WireGuard**: per-client keypair+PSK, MTU 1420,
  PersistentKeepalive 25, live reload via `wg syncconf`, optional IPv6
  `fd42:42:42::/64`, QR output.
- **OpenVPN**: openssl EC P-256 PKI, CRL revocation, tls-crypt, AEAD
  ciphers, TLS 1.2 floor, one `.ovpn` with UDP+TCP remotes. Renew the
  server cert with `openvpn.sh renew-server-cert`.
- **Cisco (ocserv)**: per-client username/password, DTLS on the same
  UDP port. With a domain and certbot it fetches a Let's Encrypt cert;
  or place `fullchain.pem`/`privkey.pem` in `/etc/vpnbox/cisco/` and
  reinstall.
- **VLESS + REALITY**: no domain/cert needed; default dest/SNI
  `www.microsoft.com`, change with `--sni`. Pick a TLS 1.3 + HTTP/2 site
  close to your server.
- **Shadowsocks 2022**: `2022-blake3-aes-256-gcm`, multi-user (client
  password is `serverPSK:userPSK`).

## User management: quota + expiry (all protocols)

Every user on every protocol has a name, a traffic quota and an expiry.
Install and guided add-client prompt for name/quota/duration; afterwards
use the protocol's management menu or the CLI:

```bash
sudo bash vpnbox.sh wireguard add-client ali --quota 50 --days 30
sudo bash vpnbox.sh vless add-client sara --quota 0.5 --expires 2027-01-01
sudo bash vpnbox.sh wireguard list-clients   # used/quota/left/expiry/status
sudo bash vpnbox.sh wireguard usage ali
sudo bash vpnbox.sh wireguard extend ali 30
sudo bash vpnbox.sh wireguard set-quota ali 100
sudo bash vpnbox.sh wireguard set-expiry ali --never
sudo bash vpnbox.sh wireguard disable ali    # manual; never auto-enabled
sudo bash vpnbox.sh wireguard enable ali     # same profile works again
sudo bash vpnbox.sh wireguard reset-usage ali
```

- Quota **0 = unlimited**, duration **0 = never expires**.
  **1 GB = exactly 1024³ bytes** (GiB); decimals are accepted.
- A systemd timer (`vpnbox-quota.timer`) collects usage **every
  minute** and auto-disables users who hit their quota or expiry
  (credentials/profiles are kept). Extending or raising the quota
  re-enables an auto-disabled user; a manual disable is never
  auto-re-enabled. With the Telegram bot installed, admins are
  notified of every auto-disable/re-enable.
- Accounting accuracy per protocol: WireGuard and Hysteria2 have exact
  cumulative counters; OpenVPN is read from its status file (10s);
  TUIC/VLESS/Shadowsocks (sing-box clash_api) and Cisco (occtl) only
  report live connections, so the checker samples for ~50s each minute,
  but a very short connection between samples can be missed and the
  last seconds of a connection may be lost. Keep that in mind for
  strict metered selling.
- Users created by v2.0 (no quota record) are adopted as
  unlimited/never on first management action.

## Telegram management bot

Manage everything from Telegram: status, add/remove/extend users, set
quota, enable/disable, fetch a user's config, restart services, and
install/uninstall protocols.

1. Create a bot with **@BotFather** (`/newbot`) and copy the token.
2. Get your numeric Telegram ID (e.g. via **@userinfobot**).
3. On the server, run the setup and paste the token at the hidden
   prompt only (never send the token in chat, GitHub or screenshots):

```bash
sudo bash vpnbox.sh telegram install
sudo bash vpnbox.sh telegram status
sudo bash vpnbox.sh telegram test-message
sudo bash vpnbox.sh telegram change-admins --admins 111,222
sudo bash vpnbox.sh telegram uninstall
```

4. Open the bot in Telegram and send `/start` for the button menu.
   Text commands work too, e.g. `/add wireguard ali 50 30`,
   `/users vless`, `/usage vless ali`, `/extend vless ali 30`,
   `/config vless ali` (full list: `/help`).

Bot security: only allowlisted admin IDs in private chats are
processed, everyone else is silently ignored; the token lives in
`/etc/vpnbox/bot.conf` (0600) and is never printed; the bot never runs
a shell and only calls the VPNBox bundle with validated inputs;
remove/disable/install/uninstall require a button confirmation. User
configs contain secrets and the bot warns when sending one. Installing
a protocol from the bot uses defaults (default port, first user
`client1` unlimited).

## Security

- Backups before editing system files, rollback of a failed module
  install, full per-module uninstall.
- Secrets stored 0600, printed only by `show-client`/`show-qr`;
  `print-config` redacts them.
- Downloaded binaries are pinned and SHA256-verified; a mismatch aborts.
- A port registry prevents two protocols claiming the same port.
- Harden SSH and keep security updates on; this tool is not a
  substitute for server hardening.

## Migrating from v1

Legacy protocols (L2TP/IPsec, MTProto, WARP, PPTP, GRE) were removed in
v2 and are no longer installed. Uninstall v1 leftovers with v1 first,
then install v2. Old WireGuard/OpenVPN client configs are not migrated;
create fresh clients.

## Status and limitations

- Tested: sandboxed automated tests (install all 7, config generation,
  user quota/expiry management with mocked stats, Telegram bot with a
  mocked API, rollback, uninstall), ShellCheck, `sing-box check` on
  generated configs, Hysteria2 booting with its generated config and
  traffic-stats API.
- Not yet tested on a real VPS: provider firewall/NAT behavior, ACME on
  a real domain, a real Cisco Secure Client connection, long-term
  stability. Try it on a throwaway server first.
- Client connections assume a public IPv4 (WireGuard tunnel IPv6 is
  optional).

## Development

`src/lib/` shared core, `src/modules/` one file per protocol,
`bot/vpnbox_bot.py` the bot program (embedded into the bundle),
`build.sh` generates the committed `dist/` bundles (CI checks they are
in sync), `tests/` plain-bash tests. See [CLAUDE.md](CLAUDE.md) and
[docs/SOURCES.md](docs/SOURCES.md).

License: MIT — [LICENSE](LICENSE)
