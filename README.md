# 📦 VPNBox

**Modular VPN installers for a Debian/Ubuntu VPS — bash-only, clean-room, tested against the real software.**

| | |
|---|---|
| **CI** | [![CI](https://github.com/Namiz4n/VPNBox/actions/workflows/ci.yml/badge.svg)](https://github.com/Namiz4n/VPNBox/actions/workflows/ci.yml) |
| **Language** | Bash |
| **License** | MIT |
| **ShellCheck** | strict (`set -euo pipefail`) |
| **Target** | Debian 12/13, Ubuntu 22.04/24.04/26.04 |

VPNBox installs, configures and removes a VPN server on a fresh VPS with one
command per protocol. Everything is a plain Bash script: no control panel, no
database, no daemon of our own. Each module is written from official
documentation (man pages and the upstream reference manuals), reserves its
ports and subnets in a shared registry, and can be uninstalled completely.

---

## Quick start

**As root**, run the menu directly:

```bash
bash <(curl -Ls --max-time 60 --retry 3 https://raw.githubusercontent.com/Namiz4n/VPNBox/refs/heads/main/dist/vpnbox.sh)
```

**With `sudo`**, download first and then run the file (process substitution does
not get a terminal, so prompts and the menu would not work):

```bash
curl -fsSL -o /tmp/vpnbox.sh https://raw.githubusercontent.com/Namiz4n/VPNBox/refs/heads/main/dist/vpnbox.sh
sudo bash /tmp/vpnbox.sh
```

> Never pipe a script into `bash` on a server (`curl … | bash`): prompts read
> the script itself instead of your keyboard. Never run `sudo bash <(…)`: the
> process substitution has no terminal.

`dist/vpnbox.sh` is a single generated file — the shared library plus every
module plus the menu. Each bundle is also available on its own (see below).

---

## The menu

Running `bash vpnbox.sh` with no arguments shows a numbered menu:

```
+------------------------------------------------------------+
| VPNBox 1.0.0 -- ubuntu 24.04                               |
+------------------------------------------------------------+
| 1) OpenVPN                                                 |
| 2) WireGuard                                               |
| ---- Install ALL (choose which) ----                       |
| 3) Install ALL (choose which)                              |
| 4) Status of everything                                    |
| 5) Uninstall everything                                    |
| 6) Show all client configs                                 |
+------------------------------------------------------------+
| Legacy tools (not yet migrated)                            |
| L1) OpenConnect VPN (ocserv)                               |
| L2) L2TP/IPsec VPN                                         |
| L3) MTProto proxy (Telegram)                               |
| L4) Cloudflare WARP                                        |
+------------------------------------------------------------+
| q) Quit                                                    |
+------------------------------------------------------------+
```

- **A protocol** installs it (guided), or opens its management menu when it is
  already installed: status, add client, remove client, list clients, show a
  client config or QR code, uninstall.
- **Install ALL** asks which modules to install (all are offered by default),
  optionally a domain name, prints the port/subnet plan, asks for one
  confirmation and installs them in sequence. It stops cleanly at the first
  failure and rolls only that module back; earlier modules stay installed.
- **Legacy tools** are the older standalone scripts, still downloaded and run
  exactly as before. They are kept for compatibility and are not managed by the
  new menu.

Every bundle follows the same command-line contract:

```
bash wireguard.sh                      guided install, or the management menu
bash wireguard.sh install              install
bash wireguard.sh add-client NAME      create a client profile
bash wireguard.sh remove-client NAME   remove / revoke a client
bash wireguard.sh list-clients         list clients
bash wireguard.sh show-client NAME     print the client profile (contains secrets)
bash wireguard.sh show-qr NAME         terminal QR code of the profile
bash wireguard.sh status               service status
bash wireguard.sh print-config         print the generated server config
bash wireguard.sh uninstall            remove everything
bash wireguard.sh --help               usage
```

Add `--auto` for unattended runs and `--yes` to confirm destructive actions
without a prompt. `--public-ip IPv4` sets the address clients connect to
(skipping detection), useful behind 1:1 NAT such as AWS Lightsail.

---

## Standalone scripts

Each protocol is also published as a single file, `dist/<name>.sh`. Use the
generic form with the script you need:

```bash
curl -fsSL -o /tmp/vpnbox-<name>.sh https://raw.githubusercontent.com/Namiz4n/VPNBox/refs/heads/main/dist/<name>.sh
sudo bash /tmp/vpnbox-<name>.sh
```

Example (WireGuard):

```bash
curl -fsSL -o /tmp/vpnbox-wireguard.sh https://raw.githubusercontent.com/Namiz4n/VPNBox/refs/heads/main/dist/wireguard.sh
sudo bash /tmp/vpnbox-wireguard.sh
```

| Script | Protocol | Managed by the menu |
|---|---|---|
| `dist/wireguard.sh` | WireGuard (UDP) | ✅ |
| `dist/openvpn.sh` | OpenVPN (UDP + TCP fallback) | ✅ |
| `tools/ocserv.sh` | OpenConnect (ocserv) | legacy (L1) |
| `tools/l2tp.sh` | L2TP/IPsec | legacy (L2) |
| `tools/mtproto.sh` | MTProto proxy | legacy (L3) |
| `tools/warp.sh` | Cloudflare WARP | legacy (L4) |

The legacy tools are downloaded and executed by the menu from the same repository
(`tools/*.sh`), exactly as they ran before this menu existed.

---

## Install ALL, non-interactively

```bash
bash dist/vpnbox.sh all --auto --protocols wireguard,openvpn \
    --public-ip 203.0.113.9 --domain vpn.example.com
```

- `--protocols a,b` — the modules to install, in this order.
- `--domain NAME` — written into the client profiles instead of the public IP
  (use it once you have a DNS record pointing at the server).
- `--public-ip IPv4` — skip detection.
- `--yes` — answer yes to any confirmation.

The run installs each module in turn, stops at the first failure (rolling back
only that module) and prints a summary with every service, port and the client
file locations.

---

## WireGuard

- Own implementation on top of `wireguard-tools`; server config in
  `/etc/wireguard/wg0.conf`, started by `wg-quick@wg0.service`.
- Server keys, a key pair and a preshared key per client, optional IPv6 tunnel
  subnet (`fd42:42:42::/64`), selectable client DNS, MTU 1420 (override with
  `--mtu`), `PersistentKeepalive = 25` in client profiles.
- Adding or removing a client rewrites `wg0.conf` and reloads it with
  `wg syncconf wg0 <(wg-quick strip wg0)`, so existing peers are not
  disconnected.
- Client profiles: `/etc/vpnbox/wireguard/clients/NAME.conf` (mode 0600).
- The public address is only ever the `Endpoint` in client profiles; the
  server never binds to it, so servers behind 1:1 NAT work.
- WireGuard has no native TCP mode; there is no TCP transport in the protocol.

## OpenVPN

- Own implementation on top of the distro `openvpn` package (2.6); PKI created
  with `openssl` (EC P-256 keys, private CA, CRL, `tls-crypt`).
- Two server instances run at the same time:
  - UDP on port 1194, iface `vpnbox-udp`, subnet `10.8.0.0/24`
  - TCP on port 8443, iface `vpnbox-tcp`, subnet `10.8.1.0/24`
  - started by `openvpn-server@vpnbox-udp.service` / `@vpnbox-tcp.service`.
- One client profile (`.ovpn`, inline CA/cert/key/`tls-crypt`) lists both
  remotes: UDP first, TCP as the fallback when UDP is blocked.
  `add-client NAME --only udp` or `--only tcp` limits it to one instance.
- `data-ciphers AES-256-GCM:AES-128-GCM:?CHACHA20-POLY1305`,
  `tls-version-min 1.2`, `crl-verify` — revocation takes effect at the next
  handshake.
- Client profiles: `/etc/vpnbox/openvpn/clients/NAME.ovpn` (mode 0600).
- `renew-server-cert` issues a new server certificate from the same CA; clients
  need no change.

---

## Ports and subnets

Every module reserves its port and subnet in `/etc/vpnbox/ports.list` and
`/etc/vpnbox/subnets.list`, checks them against anything already listening
(`ss -H -ltnu`) and the host's routes, and proposes the next free alternative on
a conflict. The same registry keeps the standalone scripts from colliding.

| Service | Protocol(s) | Default port | Client subnet |
|---|---|---|---|
| WireGuard | UDP | 51820 | `10.66.66.0/24` (+ optional `fd42:42:42::/64`) |
| OpenVPN | UDP | 1194 | `10.8.0.0/24` |
| OpenVPN | TCP | 8443 | `10.8.1.0/24` |
| OpenConnect (legacy) | TCP | 443 | — |
| L2TP/IPsec (legacy) | UDP | 500, 4500 | — |
| MTProto (legacy) | TCP | 443 | — |

---

## NAT and routing

VPN clients need to reach the internet through the server. All modules share
one mechanism:

- `/etc/vpnbox/nat.rules` lists the subnets, `/etc/vpnbox/nat-apply.sh` applies
  them, and `vpnbox-nat.service` (oneshot) re-applies them at boot.
- MASQUERADE is applied on the real default-route interface (chosen with
  `ip route get 1.1.1.1`), not on a guess; TCP MSS is clamped so TCP works over
  the lower-MTU tunnel.
- `net.ipv4.ip_forward = 1` is persisted in `/etc/sysctl.d/90-vpnbox.conf` with
  our own file, so it is removed again on uninstall.
- Everything lives in our own iptables chains (`VPNBOX-NAT`, `VPNBOX-MSS`,
  `VPNBOX-FWD`); uninstall removes exactly those.

If another firewall manager (a cloud security group, a NAT appliance) sits in
front of the VM, open the ports there too — the installer names them at the end
of the run.

## Cloud-provider firewalls

Most providers (AWS, GCP, Azure, Hetzner, OVH, DigitalOcean, …) run their own
firewall in front of the VM. Opening the port on the server is not enough:

- **WireGuard**: UDP 51820 (or the port you chose).
- **OpenVPN**: UDP 1194 **and** TCP 8443.

VPNBox configures the server firewall (`ufw` when active, `firewalld`, else
iptables) and prints the ports to open at the provider.

---

## Security notes

- Generated secrets (WireGuard keys, preshared keys, the OpenVPN CA/server keys,
  `tls-crypt`) are written with mode 0600 and are never printed to the log —
  only in the client profile you ask for with `show-client` / `show-qr`.
- The server public address is never used as a bind address; services listen on
  all local addresses, so 1:1-NAT hosts work.
- OpenVPN uses EC keys, `tls-crypt`, AEAD ciphers and refuses TLS 1.0/1.1.
- Uninstall removes the keys, the certificate authority and every client
  profile, and revokes stopped rules.
- Never commit a client profile or a server key. The repository holds only
  scripts.

---

## Supported releases

Verified by the CI OS matrix (`ubuntu:22.04`, `ubuntu:24.04`, `ubuntu:26.04`,
`debian:12`, `debian:13`). The installer refuses any other release with a clear
message. Package availability is checked with `apt-cache policy` before anything
is installed.

## Status

What the automated tests prove (every job in `.github/workflows/ci.yml`):

- ShellCheck strict on `src/`, `dist/`, `build.sh` and the tests; `bash -n` on
  every script; no CR bytes; `dist/` is byte-for-byte reproducible from `src/`
  (`build.sh` + `git diff --exit-code dist/`).
- The menu rows all have the same visible width; the prompt helpers keep
  prompts on stderr and answers on stdout through a real pseudo-terminal.
- The registry detects port/subnet conflicts; a public address that is not
  local (`203.0.113.9`) never ends up in a server config.
- WireGuard configs are accepted by the real `wg-quick strip`; OpenVPN server
  configs reach `Initialization Sequence Completed` in privileged containers on
  every supported release.
- WireGuard comes up with `wg-quick` in two network namespaces from the
  module's own configs, completes a handshake and pings in both directions.
- The generated `.ovpn` connects to the running UDP instance and reaches
  `Initialization Sequence Completed`; the TCP instance is started and
  initializes, but the profile's TCP fallback is not yet driven end-to-end.

What still needs a real VPS: long-running stability, NAT traversal through a
provider's network, and the OpenVPN TCP fallback behind a proxy that blocks
UDP. Run everything on a throwaway VPS, never on a production server first.

---

## Development

```
src/lib/*.sh        shared library (addresses, registry, firewall, NAT, …)
src/modules/*.sh    one file per protocol, registers itself
src/dispatcher.sh   standalone bundle entry point
src/menu.sh         the menu bundle entry point
build.sh            produces dist/<name>.sh and dist/vpnbox.sh
dist/               generated bundles (committed; CI fails if stale)
tests/              the test suite (plain bash, run from the repository root)
```

```bash
bash build.sh                     # rebuild dist/
bash tests/00-static.sh           # and the rest of tests/*.sh
```

The bundles are generated and committed so users can download one file; CI
rebuilds them and fails if `dist/` differs from what `src/` produces.

---

## License

MIT. See [LICENSE](LICENSE).
