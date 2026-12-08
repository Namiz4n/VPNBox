# shellcheck shell=bash
# VPNBox shared library -- NAT, forwarding and MSS clamping.
#
# One mechanism for every module, so rules never duplicate or fight:
#   /etc/vpnbox/nat.rules          subnet<TAB>iface, one line per VPN subnet
#   /etc/vpnbox/nat-apply.sh       renders/applies the rules (generated once)
#   /etc/systemd/system/vpnbox-nat.service   oneshot, runs at boot
#   /etc/sysctl.d/90-vpnbox.conf   ip_forward = 1, for good
#
# All rules live in our own chains (VPNBOX-NAT / VPNBOX-MSS / VPNBOX-FWD)
# so applying is idempotent and uninstall removes exactly ours.

NAT_RULES_FILE="${VPNBOX_ETC}/nat.rules"
NAT_APPLY_SCRIPT="${VPNBOX_ETC}/nat-apply.sh"
NAT_UNIT_FILE="/etc/systemd/system/vpnbox-nat.service"
SYSCTL_FILE="/etc/sysctl.d/90-vpnbox.conf"

nat_enabled() { [[ -s "$NAT_RULES_FILE" ]]; }

# nat_iface -- interface carrying the real default route.
nat_iface() {
    local iface
    iface="$(default_iface)"
    [[ -n "$iface" ]] || die "Cannot find the default-route interface (ip route show default)."
    printf '%s' "$iface"
}

# nat_add SUBNET -- add a VPN subnet to the NAT set and re-apply.
nat_add() {
    local cidr="$1" tmp
    is_ipv4_cidr "$cidr" || die "nat_add: '${cidr}' is not a valid IPv4 CIDR."
    ensure_dir "$VPNBOX_ETC" 0755
    tmp="$(mktemp "${NAT_RULES_FILE}.XXXXXX")"
    if [[ -f "$NAT_RULES_FILE" ]]; then
        awk -F'\t' -v n="$cidr" '$1 != n' "$NAT_RULES_FILE" >"$tmp"
    else
        : >"$tmp"
    fi
    printf '%s\t%s\n' "$cidr" "$(nat_iface)" >>"$tmp"
    mv -f -- "$tmp" "$NAT_RULES_FILE"
    nat_install_unit
    nat_apply
}

# nat_del SUBNET -- remove a VPN subnet and re-apply (or tear down).
nat_del() {
    local cidr="$1" tmp
    [[ -f "$NAT_RULES_FILE" ]] || return 0
    tmp="$(mktemp "${NAT_RULES_FILE}.XXXXXX")"
    awk -F'\t' -v n="$cidr" '$1 != n' "$NAT_RULES_FILE" >"$tmp"
    mv -f -- "$tmp" "$NAT_RULES_FILE"
    if nat_enabled; then
        nat_apply
    else
        nat_teardown
    fi
}

# nat_install_unit -- write the apply script, sysctl drop-in and unit once.
nat_install_unit() {
    ensure_dir "$VPNBOX_ETC" 0755

    # Persist forwarding with our own drop-in. net.ipv4.ip_forward is the
    # only knob required for routed NAT (RFC 1122 host behaviour changed by
    # RFC 1812 routers); rp_filter is relaxed only for the tunnel case
    # where asymmetric routing is expected.
    write_file "$SYSCTL_FILE" 0644 <<'EOF'
# Managed by VPNBox. Required for VPN routing to the internet.
net.ipv4.ip_forward = 1
EOF
    sysctl --system >/dev/null 2>&1 || sysctl -p >/dev/null 2>&1 || true

    write_file "$NAT_APPLY_SCRIPT" 0755 <<'EOF'
#!/bin/bash
# Managed by VPNBox. Applies the rules listed in the file given as $1
# (the unit passes the rules path, so the script is prefix-independent).
set -euo pipefail
RULES="${1:-/etc/vpnbox/nat.rules}"

iptables -t nat   -N VPNBOX-NAT 2>/dev/null || true
iptables -t mangle -N VPNBOX-MSS 2>/dev/null || true
iptables -t filter -N VPNBOX-FWD 2>/dev/null || true
for chain in "nat VPNBOX-NAT" "mangle VPNBOX-MSS" "filter VPNBOX-FWD"; do
    set -- $chain
    iptables -t "$1" -C POSTROUTING -j "$2" 2>/dev/null \
        || iptables -t "$1" -A POSTROUTING -j "$2" 2>/dev/null || true
done
# FORWARD hook lives in the filter table chain FORWARD.
iptables -t filter -C FORWARD -j VPNBOX-FWD 2>/dev/null \
    || iptables -t filter -A FORWARD -j VPNBOX-FWD 2>/dev/null || true
iptables -t nat -F VPNBOX-NAT
iptables -t mangle -F VPNBOX-MSS
iptables -t filter -F VPNBOX-FWD

while IFS=$'\t' read -r cidr iface; do
    [ -n "${cidr:-}" ] || continue
    [ -n "${iface:-}" ] || continue
    iptables -t nat -A VPNBOX-NAT -s "$cidr" -o "$iface" -j MASQUERADE
    # Clamp MSS for tunnel traffic so TCP works over a lower-MTU link.
    iptables -t mangle -A VPNBOX-MSS -p tcp -m tcp --tcp-flags SYN,RST SYN \
        -m comment --comment "vpnbox-mss" -j TCPMSS --clamp-mss-to-pmtu
    # Forwarding: our modes are routed; INPUT/OUTPUT policies stay untouched.
    iptables -t filter -A VPNBOX-FWD -s "$cidr" -j ACCEPT
    iptables -t filter -A VPNBOX-FWD -d "$cidr" -j ACCEPT
done <"$RULES"
EOF
    chmod 0755 "$NAT_APPLY_SCRIPT"

    write_file "$NAT_UNIT_FILE" 0644 <<EOF
[Unit]
Description=VPNBox NAT and forwarding rules
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${NAT_APPLY_SCRIPT} ${NAT_RULES_FILE}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable vpnbox-nat.service >/dev/null 2>&1 || true
}

# nat_apply -- run the apply script now (unit start also runs it).
nat_apply() {
    [[ -x "$NAT_APPLY_SCRIPT" ]] || nat_install_unit
    "$NAT_APPLY_SCRIPT" "$NAT_RULES_FILE" >&2         || die "Applying NAT rules failed (${NAT_APPLY_SCRIPT})."
    systemctl restart vpnbox-nat.service >/dev/null 2>&1 || true
}

# nat_teardown -- remove every rule and the unit (uninstall path).
nat_teardown() {
    local t
    for t in nat mangle filter; do
        case "$t" in
            nat)    chain=VPNBOX-NAT ;;
            mangle) chain=VPNBOX-MSS ;;
            filter) chain=VPNBOX-FWD ;;
        esac
        iptables -t "$t" -C POSTROUTING -j "$chain" 2>/dev/null \
            && iptables -t "$t" -D POSTROUTING -j "$chain" 2>/dev/null || true
    done
    iptables -t filter -C FORWARD -j VPNBOX-FWD 2>/dev/null \
        && iptables -t filter -D FORWARD -j VPNBOX-FWD 2>/dev/null || true
    for t in nat mangle filter; do
        case "$t" in
            nat)    chain=VPNBOX-NAT ;;
            mangle) chain=VPNBOX-MSS ;;
            filter) chain=VPNBOX-FWD ;;
        esac
        iptables -t "$t" -F "$chain" 2>/dev/null || true
        iptables -t "$t" -X "$chain" 2>/dev/null || true
    done
    unset chain

    systemctl disable --now vpnbox-nat.service >/dev/null 2>&1 || true
    rm -f -- "$NAT_UNIT_FILE" "$NAT_APPLY_SCRIPT"
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [[ ! -s "$NAT_RULES_FILE" ]]; then
        rm -f -- "$SYSCTL_FILE"
        sysctl --system >/dev/null 2>&1 || true
    fi
    return 0
}
