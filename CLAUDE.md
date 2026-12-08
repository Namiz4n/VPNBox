# VPNBox

Bash installers/managers for a Debian/Ubuntu VPS. One shared library plus one
module per protocol, bundled into single-file scripts.

## Layout

- `src/lib/*.sh` — shared library, concatenated in filename order:
  `00-core` (errors, addresses, OS, apt, files, traps, module registry, flag
  parser), `10-prompt`, `20-address` (local vs public address), `30-registry`
  (ports/subnets), `40-firewall`, `40-nat`, `50-backup`, `60-secret`.
- `src/modules/<name>.sh` — one file per protocol; ends with
  `module_register <name> "<title>" "<description>" <prefix>`, functions are
  `<prefix>_*`, and `<prefix>_dispatch <cmd>` is the entry point.
- `src/dispatcher.sh` — entry point of `dist/<name>.sh`; `@@MODULE@@` is
  replaced by `build.sh`.
- `src/menu.sh` — entry point of `dist/vpnbox.sh` (the ASCII menu and `all`).
- `build.sh` — generates `dist/<name>.sh`, `dist/vpnbox.sh`, `dist/SHA256SUMS`.
  **`dist/` is committed; CI rebuilds it and fails on any diff.**
- `tests/*.sh` — the test suite, plain bash, run from the repository root.
- `.github/workflows/ci.yml` — every job runs plain shell steps; the only
  third-party action is the pinned `actions/checkout`.
- `tools/ocserv.sh`, `tools/l2tp.sh`, `tools/mtproto.sh`, `tools/warp.sh` —
  legacy tools, not yet migrated; the menu fetches and runs them unchanged.

## Rules

- **Clean-room**: write from official docs/man pages only. Never read, copy or
  paraphrase third-party installer scripts. A pinned, checksum-verified
  third-party binary may be downloaded at runtime (like `mtg` in
  `tools/mtproto.sh`) and must be stated plainly in the README.
- Verify every package name, option and URL before using it (man pages,
  `apt-cache policy`, curl, and the real validators: `ocserv --test-config`,
  `ipsec starter --nofork`, `xl2tpd -D`, `nginx -t`, `wg-quick strip`,
  `openvpn --config`). Never invent options.
- NEVER run the installers/tools on the dev machine. Static and sandboxed
  checks only: ShellCheck, `bash -n`, `test*`, the test hooks below.
- Every `rm -rf` on a variable path goes through `safe_rm_rf PATH PREFIX`
  (non-empty, absolute, not `/`, under the prefix).
- Style: `#!/bin/bash`, `set -euo pipefail`, root check, idempotent, validate
  inputs, back up before editing, automatic rollback, full uninstall. Functions
  whose output is captured with `$(...)` log to stderr and print data only.
  LF line endings only.
- UX: a bundle with no arguments starts the guided install (or the management
  menu if installed); `--auto` for automation; usage only with `--help`.
- Never commit secrets and never print them outside the requested client
  profile (`show-client`, `show-qr`).

## Test hooks (test suite only, never set by an installer)

- `VPNBOX_TEST_ROOT=1` — skip the root check.
- `VPNBOX_TEST_OS=ubuntu:24.04` — pretend `/etc/os-release`.
- `VPNBOX_TEST_STOP_BEFORE_CHANGES=1` — a guided flow exits just before its
  first system change (exercises every prompt and the whole plan).
- `VPNBOX_ETC_DIR`, `VPNBOX_STATE_DIR` — redirect `/etc/vpnbox` and
  `/var/lib/vpnbox` into a sandbox. Module paths have the same treatment:
  `VPNBOX_WG_DIR`, `VPNBOX_WG_CLIENT_DIR`, `VPNBOX_WG_STATE`,
  `VPNBOX_OVPN_DIR`, `VPNBOX_OVPN_PKI`, `VPNBOX_OVPN_CLIENT_DIR`,
  `VPNBOX_OVPN_STATE`, `VPNBOX_OVPN_TLS_DIR`.
- `VPNBOX_TEST_NO_DISPATCH=1` — source a bundle without running its entry
  point, so tests call the generator functions directly.

## Checks before every commit

```
shellcheck -x src/lib/*.sh src/modules/*.sh src/dispatcher.sh src/menu.sh build.sh tests/*.sh .github/scripts/*.sh
shellcheck -x dist/*.sh
bash build.sh
bash tests/00-static.sh tests/10-prompt.sh tests/20-registry.sh tests/25-menu.sh tests/30-config.sh tests/50-flows.sh tests/60-rollback.sh
```

No CR characters in tracked files (`grep -cP '\r'` must be 0; `.gitattributes`
forces LF for `*.sh`, `*.yml`, `*.md`, `VERSION`, `LICENSE`).

## Status (2026-12-08)

- New architecture done: shared library, WireGuard and OpenVPN modules, the
  `dist/` bundles and the menu. `wireguard-install.sh`, `install_openvpn.sh`,
  `main.sh`, `tools/pptp.sh` and `tools/gre.sh` are deleted; L2TP is the only
  legacy protocol whose CI stayed.
- CI: ShellCheck strict, `bash -n`, CR, dist-in-sync, menu width, pty prompts,
  registry, configs with a non-local public IP, NAT with real iptables, the
  five-release Docker matrix (`wg-quick strip`, real openvpn start), a
  WireGuard netns handshake/ping test, and the generated `.ovpn` connecting
  over UDP and over the TCP fallback.
- Still to do: a throwaway-VPS run (long-term stability, real-provider NAT);
  the TCP fallback behind an actual proxy that drops UDP.
- Later: DNS tunnel server tool (pinned, checksum-verified binary; needs a
  domain with NS delegation and port 53 free); ocserv real certificate and a
  `camouflage` option.
