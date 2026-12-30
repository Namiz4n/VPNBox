#!/bin/bash
# shellcheck disable=SC2015
# Port/subnet registry conflicts + OS guard + address validation.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox
export VPNBOX_TEST_NO_DISPATCH=1
# shellcheck disable=SC1091
source dist/vpnbox.sh

registry_claim udp 443 hysteria2 && ok "claim udp/443 hysteria2"
registry_claim tcp 443 vless && ok "tcp/443 coexists with udp/443"
registry_claim udp 443 hysteria2 && ok "re-claim by same module is idempotent"
if (registry_claim udp 443 tuic) 2>/dev/null; then not_ok "udp/443 conflict not detected"; else ok "udp/443 conflict detected"; fi
registry_release_module hysteria2
registry_claim udp 443 tuic && ok "claim after release"

subnet_claim 10.66.66.0/24 wireguard && ok "claim subnet"
if (subnet_claim 10.66.66.0/24 openvpn) 2>/dev/null; then not_ok "subnet conflict not detected"; else ok "subnet conflict detected"; fi

valid_ipv4 203.0.113.9 && ok "valid_ipv4 accepts"
valid_ipv4 999.1.1.1 || ok "valid_ipv4 rejects 999"
valid_port 443 && ok "valid_port accepts"
valid_port 70000 || ok "valid_port rejects 70000"
valid_client_name phone-1 && ok "client name accepts"
valid_client_name '../etc' || ok "client name rejects traversal"
valid_domain vpn.example.com && ok "domain accepts"
valid_domain 'not a domain' || ok "domain rejects spaces"

for os in debian:12 debian:13 ubuntu:22.04 ubuntu:24.04 ubuntu:26.04; do
  VPNBOX_TEST_OS="$os" bash -c 'VPNBOX_TEST_NO_DISPATCH=1; source dist/vpnbox.sh; check_os' \
    && ok "OS supported: $os" || not_ok "OS supported: $os"
done
if VPNBOX_TEST_OS=debian:11 bash -c 'VPNBOX_TEST_NO_DISPATCH=1; source dist/vpnbox.sh; check_os' 2>/dev/null; then
  not_ok "debian:11 should be rejected"
else
  ok "debian:11 rejected"
fi

finish
