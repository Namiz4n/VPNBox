# shellcheck shell=bash
# VPNBox shared library -- registry.
#
# One registry for every module and for the legacy fetch-and-run tools:
#   /etc/vpnbox/ports.list    service<TAB>proto<TAB>port
#   /etc/vpnbox/subnets.list  service<TAB>subnet
#
# Modules reserve their ports/subnets on install and release them on
# uninstall, so a second protocol never silently steals a port.

REGISTRY_PORTS="${VPNBOX_ETC}/ports.list"
REGISTRY_SUBNETS="${VPNBOX_ETC}/subnets.list"

registry_init() {
    ensure_dir "$VPNBOX_ETC" 0755
    [[ -e "$REGISTRY_PORTS" ]]   || : >"$REGISTRY_PORTS"
    [[ -e "$REGISTRY_SUBNETS" ]] || : >"$REGISTRY_SUBNETS"
}

# port_in_use PORT PROTO -- something already listens (ss -H -ltnu).
port_listening() {
    local port="$1" proto="$2" flag
    case "$proto" in
        tcp) flag="-ltn" ;;
        udp) flag="-lun" ;;
        *) return 1 ;;
    esac
    ss -H $flag 2>/dev/null \
        | awk -v p=":${port}$" '$5 ~ p { found = 1 } END { exit !found }'
}

# registry_port_owner PORT PROTO -- prints "service" if reserved, else nothing.
registry_port_owner() {
    local port="$1" proto="$2"
    [[ -r "$REGISTRY_PORTS" ]] || return 0
    awk -F'\t' -v p="$port" -v pr="$proto" \
        '$3 == p && $2 == pr { print $1; exit }' "$REGISTRY_PORTS"
}

# registry_subnet_owner CIDR -- prints "service" if reserved, else nothing.
registry_subnet_owner() {
    local subnet="$1"
    [[ -r "$REGISTRY_SUBNETS" ]] || return 0
    awk -F'\t' -v s="$subnet" '$2 == s { print $1; exit }' "$REGISTRY_SUBNETS"
}

# route_overlaps CIDR -- true when the subnet collides with a local route.
route_overlaps() {
    local cidr="$1" line
    [[ -r /proc/net/route ]] || return 1
    # /proc/net/route is raw hex; ask iproute2 which understands CIDRs.
    while read -r line; do
        [[ -z "$line" ]] && continue
        cidr_overlap "$cidr" "$line" && return 0
    done < <(ip -4 route show 2>/dev/null | awk '{ print $1 }' \
                 | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' || true)
    return 1
}

# check_port PORT PROTO DEFAULT_SUBNET? -- reservation check with advice.
# Usage:  check_port <port> <tcp|udp> <service>
# Exits non-zero (and prints the advice on stderr) when the port is taken.
check_port() {
    local port="$1" proto="$2" service="$3" owner=""
    owner="$(registry_port_owner "$port" "$proto")"
    if [[ -n "$owner" && "$owner" != "$service" ]]; then
        err "Port ${port}/${proto} is already reserved by '${owner}' in ${REGISTRY_PORTS}."
        return 1
    fi
    if port_listening "$port" "$proto"; then
        err "Port ${port}/${proto} is already in use by a running service (ss -H -ltnu)."
        return 1
    fi
    return 0
}

# check_subnet CIDR SERVICE
check_subnet() {
    local cidr="$1" service="$2" owner=""
    is_ipv4_cidr "$cidr" || { err "'${cidr}' is not a valid IPv4 CIDR."; return 1; }
    owner="$(registry_subnet_owner "$cidr")"
    if [[ -n "$owner" && "$owner" != "$service" ]]; then
        err "Subnet ${cidr} is already reserved by '${owner}' in ${REGISTRY_SUBNETS}."
        return 1
    fi
    if route_overlaps "$cidr"; then
        err "Subnet ${cidr} overlaps a route this host already uses:"
        ip -4 route show >&2 || true
        return 1
    fi
    return 0
}

# next_port_candidates PORT -- 20 successive ports after PORT.
next_port_candidates() {
    local port="$1" i
    for i in $(seq 1 20); do
        printf '%s\n' $((port + i))
    done
}

# suggest_port PORT PROTO SERVICE -- first free port at/after PORT+1.
# Returns non-zero (no output) when none of the candidates are free.
suggest_port() {
    local port="$1" proto="$2" service="$3" cand
    while read -r cand; do
        if check_port "$cand" "$proto" "$service" >/dev/null 2>&1; then
            printf '%s' "$cand"
            return 0
        fi
    done < <(next_port_candidates "$port")
    return 1
}

registry_add_port() {
    local service="$1" proto="$2" port="$3"
    registry_init
    registry_port_owner "$port" "$proto" | grep -qx "$service" && return 0
    printf '%s\t%s\t%s\n' "$service" "$proto" "$port" >>"$REGISTRY_PORTS"
}

registry_del_port() {
    local service="$1" port="$2" proto="${3:-}"
    [[ -r "$REGISTRY_PORTS" ]] || return 0
    local tmp
    tmp="$(mktemp "${REGISTRY_PORTS}.XXXXXX")"
    awk -F'\t' -v s="$service" -v p="$port" -v pr="$proto" \
        '!($1 == s && $3 == p && (pr == "" || $2 == pr))' \
        "$REGISTRY_PORTS" >"$tmp"
    mv -f -- "$tmp" "$REGISTRY_PORTS"
}

registry_add_subnet() {
    local service="$1" subnet="$2"
    registry_init
    registry_subnet_owner "$subnet" | grep -qx "$service" && return 0
    printf '%s\t%s\n' "$service" "$subnet" >>"$REGISTRY_SUBNETS"
}

registry_del_subnet() {
    local service="$1" subnet="$2"
    [[ -r "$REGISTRY_SUBNETS" ]] || return 0
    local tmp
    tmp="$(mktemp "${REGISTRY_SUBNETS}.XXXXXX")"
    awk -F'\t' -v s="$service" -v n="$subnet" \
        '!($1 == s && $2 == n)' "$REGISTRY_SUBNETS" >"$tmp"
    mv -f -- "$tmp" "$REGISTRY_SUBNETS"
}

# registry_list -- human-readable dump on stderr (used by status).
registry_list() {
    registry_init
    info "Port reservations (${REGISTRY_PORTS}):"
    if [[ -s "$REGISTRY_PORTS" ]]; then
        sed 's/^/  /' "$REGISTRY_PORTS" >&2
    else
        printf '  (none)\n' >&2
    fi
    info "Subnet reservations (${REGISTRY_SUBNETS}):"
    if [[ -s "$REGISTRY_SUBNETS" ]]; then
        sed 's/^/  /' "$REGISTRY_SUBNETS" >&2
    else
        printf '  (none)\n' >&2
    fi
}
