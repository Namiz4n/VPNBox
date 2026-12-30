#!/bin/bash
# shellcheck disable=SC2015
# Static checks: syntax, ShellCheck, CR bytes, dist in sync, no legacy
# protocols, VERSION consistency, SHA256SUMS.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"

for f in src/lib/*.sh src/modules/*.sh src/menu.sh src/dispatcher.sh build.sh tests/*.sh dist/*.sh; do
  bash -n "$f" || not_ok "bash -n $f"
done
ok "bash -n on all scripts"

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck dist/*.sh build.sh tests/*.sh; then ok "shellcheck clean"; else not_ok "shellcheck"; fi
else
  printf '::warning::shellcheck not installed; skipping (CI installs it)\n' >&2
fi

if grep -rlP --exclude-dir=__pycache__ '\r' src bot tests dist build.sh README.md README.en.md 2>/dev/null | grep -q .; then
  not_ok "CR bytes found"
else
  ok "no CR bytes"
fi

# dist must be exactly what build.sh generates from src/
tmp="$(mktemp -d)"
cp -r src bot build.sh VERSION "$tmp/"
(cd "$tmp" && bash build.sh >/dev/null)
if diff -r dist "$tmp/dist" >/dev/null; then ok "dist in sync with src"; else not_ok "dist out of sync (run bash build.sh)"; fi
rm -rf "$tmp"

# Removed protocols must not reappear (README migration note excepted).
if grep -rniE '\b(l2tp|mtproto|pptp|ipsec|xl2tpd|strongswan)\b' src dist build.sh | grep -q .; then
  not_ok "legacy protocol reference in src/dist"
else
  ok "no legacy protocol references in src/dist"
fi

grep -q "^VPNBOX_VERSION=\"$(cat VERSION)\"" src/lib/00-core.sh \
  && ok "VERSION matches code" || not_ok "VERSION mismatch"

(cd dist && sha256sum -c SHA256SUMS >/dev/null) && ok "SHA256SUMS verifies" || not_ok "SHA256SUMS"

for mod in hysteria2 tuic wireguard openvpn cisco vless shadowsocks telegram; do
  assert_file "dist/$mod.sh" "standalone bundle dist/$mod.sh"
  out="$(bash "dist/$mod.sh" --help)"
  if [ "$mod" = "telegram" ]; then
    assert_contains "$out" "change-admins" "$mod --help lists bot commands"
  else
    assert_contains "$out" "add-client" "$mod --help lists CLI contract"
    assert_contains "$out" "set-quota" "$mod --help lists user management"
  fi
done
out="$(bash dist/vpnbox.sh --help)"
assert_contains "$out" "all --auto" "menu --help documents install-all automation"
assert_contains "$out" "telegram" "menu --help documents telegram bot"

finish
