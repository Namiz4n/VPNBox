# Upstream sources (verified 2026-12-29)

Every pinned version, asset name, checksum and config option below was
checked against the official source before use. Checksums were computed
from the official release assets downloaded from GitHub.

## Hysteria2 — apernet/hysteria

- Latest stable at verification time: **app/v2.14.1** (2026-12-16).
- Release assets: `hysteria-linux-amd64`, `hysteria-linux-arm64`
  (raw binaries). Download URL pattern:
  `https://github.com/apernet/hysteria/releases/download/app%2Fv2.14.1/hysteria-linux-<arch>`
- SHA256 (computed from the official assets):
  - amd64 `365d2ad2c8c3c5318930ed85f9ed2c204154af4159da327d44253f66fc200115`
  - arm64 `01dc94b66fbe0b59e8ccfcc9884bf86436f705aa85d5ad91b41e4392edc2ac18`
- Server config reference (listen, tls/acme, obfs salamander,
  auth userpass, masquerade proxy):
  https://www.hy2.io/docs/advanced/Full-Server-Config/
- The downloaded binary reports `Version: v2.14.1` and boots with the
  generated config (self-signed and Salamander variants tested).

## sing-box — SagerNet/sing-box (TUIC, VLESS+REALITY, Shadowsocks 2022)

- Latest stable at verification time: **v1.14.11** (2026-12-23;
  v1.15 was still beta).
- Release assets: `sing-box-1.14.11-linux-amd64.tar.gz`,
  `sing-box-1.14.11-linux-arm64.tar.gz`, each containing
  `sing-box-1.14.11-linux-<arch>/sing-box`.
- SHA256 (computed from the official assets):
  - amd64 `4ee312005becc6cdb9315508f42238d2908eac62cde895d2000aa278ec7feeec`
  - arm64 `ec4d676f4f92b6f75065eb9b8e5ea9a3f4181d0624ba1517b5bebd4409bf4182`
- Config docs: https://sing-box.sagernet.org/configuration/
  (inbounds: tuic, vless, shadowsocks; TLS + REALITY; route rules).
- Generated TUIC/VLESS/Shadowsocks configs pass `sing-box check` with
  the pinned binary, including the TUIC ACME variant. Note: sing-box
  1.14 warns that inline ACME options in TLS are deprecated and will be
  removed in 1.16 (migrate to certificate provider then).
- `sing-box generate reality-keypair|uuid|rand` used for key material.

## Native packages (Debian/Ubuntu apt)

- `wireguard-tools` (wg, wg-quick, wg-quick@wg0 unit, syncconf/strip)
- `openvpn` + `openssl` (EC P-256 PKI, CRL, tls-crypt via
  `openvpn --genkey secret`, AEAD data-ciphers, tls-version-min)
- `ocserv` (ocserv.conf options: auth plain[ocpasswd], tcp-port,
  udp-port/DTLS, cisco-client-compat, ipv4-network/netmask, dns,
  route=default; ocpasswd for user management)
- `qrencode` (optional, for show-qr)

Package names are the standard Debian/Ubuntu archive names; they could
not be re-verified with apt-cache on the dev machine (empty apt lists,
no installs allowed there), so first real-VPS run should confirm them —
they are long-standing archive packages on all five supported releases.

## Client URI formats

- `hysteria2://user:pass@host:port/?sni=&insecure=&obfs=salamander&obfs-password=`
- `tuic://uuid:pass@host:port?congestion_control=bbr&alpn=h3&sni=&allow_insecure=`
- `vless://uuid@host:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=&fp=chrome&pbk=&sid=&type=tcp`
- `ss://base64url(method:serverPSK:userPSK)@host:port` (SIP002/SIP022
  multi-user form for Shadowsocks 2022)

## User quota/expiry accounting (v2.1, verified 2026-12-29)

- **WireGuard**: `wg show wg0 transfer` prints
  `<peer-public-key>\t<received>\t<sent>` cumulative since the peer was
  added (wg(8)); mapped to users via stored peer public keys.
- **Hysteria2 Traffic Stats API** (official docs,
  https://v2.hysteria.network/docs/advanced/Traffic-Stats-API/):
  `trafficStats.listen` + `secret`; `GET /traffic` returns cumulative
  `{user: {tx, rx}}`, `POST /kick` takes a JSON list of user IDs,
  `Authorization: <secret>` header. Verified live with the pinned
  v2.14.1 binary: booted with the generated config, `/traffic`
  returned `{}`, `/kick` returned 200.
- **sing-box TUIC/VLESS/Shadowsocks**: the pinned official binary's
  build tags are `with_clash_api` but **not** `with_v2ray_api`
  (checked with `sing-box version`), so per-user v2ray stats are
  unavailable. Instead: `experimental.clash_api` on loopback with a
  secret (official Clash API docs), one `auth_user` route rule per
  enabled user (official route-rule docs), and per-connection
  `upload`/`download` from `GET /connections`, attributed by the
  matched rule string `auth_user=<name> => route(direct)`. Verified
  live with sing-box 1.14.11 (Shadowsocks server+client, slow
  download): the connection appeared with that rule string and byte
  counters; after close only `uploadTotal`/`downloadTotal` remain,
  which is why the checker samples connections during each minute.
- **OpenVPN**: `--status file 10` + `--status-version 2` CLIENT_LIST
  lines carry per-CN Bytes Received/Sent for the session (OpenVPN
  reference manual); `--client-config-dir` per-CN file containing
  `disable` refuses that client (manual, client-config-dir options);
  management interface over a unix socket accepts `kill <cn>`
  (official management-interface docs).
- **Cisco/ocserv**: `occtl show user NAME` prints per-session blocks
  with `ID:`, `Username:` and `RX: n (n bytes)  TX: n (n bytes)`
  (occtl(8)); `occtl terminate user NAME` disconnects and invalidates
  session cookies (occtl(8)); `ocpasswd -l/-u` locks/unlocks a user
  without deleting the password (ocpasswd(8), Debian manpages);
  `use-occtl = true` enables the control socket in ocserv.conf.
- **Telegram Bot API** (https://core.telegram.org/bots/api):
  long-polling `getUpdates` with offset, `sendMessage` with
  `inline_keyboard` reply markup, `answerCallbackQuery`,
  `sendDocument` multipart upload, `getMe` for token validation.
  Bot is Python 3 standard library only; `python3` and `curl` are
  added to the apt dependencies (standard Debian/Ubuntu packages).
- **systemd timer**: `vpnbox-quota.timer` with `OnUnitActiveSec=1min`
  driving a oneshot service (systemd.timer(5)).
