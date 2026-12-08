# shellcheck shell=bash
# VPNBox shared library -- firewall.
#
# One fw_open / fw_close per direction, used by both install and
# remove/uninstall so a rule added is a rule removed. ufw syntax below is
# taken from ufw(8) ("PORT[/PROTOCOL]", "proto PROTOCOL", a bare
# "delete" prefix repeating the original rule); firewalld from
# firewall-cmd(1); plain iptables as the last resort.

VPNBOX_FW=""

detect_firewall() {
    if [[ -n "$VPNBOX_FW" ]]; then
        printf '%s' "$VPNBOX_FW"
        return 0
    fi
    local fw="none"
    if command_exists ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
        fw="ufw"
    elif systemctl is-active --quiet firewalld 2>/dev/null; then
        fw="firewalld"
    elif command_exists iptables; then
        fw="iptables"
    fi
    VPNBOX_FW="$fw"
    printf '%s' "$fw"
}

# fw_open PORT tcp|udp [COMMENT]
fw_open() {
    local port="$1" proto="$2" comment="${3:-vpnbox}" fw
    fw="$(detect_firewall)"
    case "$fw" in
        ufw)
            # ufw allow PORT/PROTO -- verified persisted and active forms.
            if ufw status 2>/dev/null | grep -qE "^${port}/${proto}[[:space:]]+ALLOW"; then
                return 0
            fi
            ufw allow "${port}/${proto}" comment "$comment" >&2 \
                || die "ufw: could not allow ${port}/${proto}"
            ufw status 2>/dev/null | grep -qE "^${port}/${proto}[[:space:]]+ALLOW" \
                || die "ufw: rule ${port}/${proto} is still missing after 'ufw allow'"
            ;;
        firewalld)
            firewall-cmd --permanent --add-port="${port}/${proto}" >&2 \
                || die "firewalld: could not add ${port}/${proto}"
            firewall-cmd --reload >&2 || die "firewalld: reload failed"
            firewall-cmd --query-port="${port}/${proto}" >/dev/null \
                || die "firewalld: ${port}/${proto} missing after reload"
            ;;
        iptables)
            iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null \
                || iptables -A INPUT -p "$proto" --dport "$port" -j ACCEPT \
                || die "iptables: could not add ${port}/${proto}"
            ;;
        none)
            warn "No active firewall detected (ufw/firewalld/iptables)."
            warn "If your cloud provider has a firewall or security group, open ${proto^^} ${port} there."
            ;;
    esac
}

# fw_close PORT tcp|udp [COMMENT]
fw_close() {
    local port="$1" proto="$2" fw
    fw="$(detect_firewall)"
    case "$fw" in
        ufw)
            ufw status 2>/dev/null | grep -qE "^${port}/${proto}[[:space:]]+ALLOW" || return 0
            # "prefix the original rule with delete" (ufw(8)).
            ufw delete allow "${port}/${proto}" >&2 \
                || warn "ufw: could not remove ${port}/${proto}"
            ;;
        firewalld)
            firewall-cmd --permanent --remove-port="${port}/${proto}" >&2 2>/dev/null || true
            firewall-cmd --reload >&2 2>/dev/null || true
            ;;
        iptables)
            iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null \
                || warn "iptables: rule ${port}/${proto} was not present"
            ;;
        none)
            warn "No active firewall detected; nothing to remove for ${port}/${proto}."
            ;;
    esac
}

# fw_open_loopback_dev DEV -- allow everything on a tunnel device (clients
# must reach services that listen inside the tunnel).
fw_open_loopback_dev() {
    local dev="$1" fw
    fw="$(detect_firewall)"
    case "$fw" in
        ufw)
            ufw status 2>/dev/null | grep -qE "^Anywhere on ${dev}" \
                || ufw allow in on "$dev" >&2 || warn "ufw: could not allow in on ${dev}"
            ;;
        firewalld)
            firewall-cmd --zone=trusted --add-interface="$dev" >&2 2>/dev/null || true
            ;;
        *) : ;;
    esac
}

# fw_warn_provider PORTS... -- always-visible note for cloud users.
fw_warn_provider() {
    local proto_port
    warn "Cloud providers (AWS, GCP, Azure, Hetzner, OVH, ...) keep their own firewall in front of the VM."
    warn "Open these there yourself as well:"
    for proto_port in "$@"; do
        warn "  ${proto_port}"
    done
}
