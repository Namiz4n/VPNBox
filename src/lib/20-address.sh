# shellcheck shell=bash
# VPNBox shared library -- local vs public address detection.
#
# Two different things, never mixed up:
#   LOCAL  address: the address the kernel uses as the source when it
#          talks to the internet (ip route get 1.1.1.1). This is the only
#          address services may bind to, and the only one that appears in
#          a bind/listen/local option.
#   PUBLIC address: what the internet sees. On a 1:1-NAT provider (AWS
#          Lightsail and friends) the NIC holds a private address and the
#          public one exists only upstream. Clients need the public
#          address; the server itself never binds to it.

# Public-IP lookup endpoints, all HTTPS, verified by the test suite.
# Order matters: cheapest and most reliable first.
VPNBOX_IP_URLS=(
    "https://api.ipify.org"
    "https://ipv4.icanhazip.com"
    "https://checkip.amazonaws.com"
)

# local_address -- never empty when the machine has a default route.
local_address() {
    local src
    src="$(default_src)"
    if [[ -z "$src" ]]; then
        # Fall back to the first non-loopback v4 address.
        src="$(ip -4 -o addr show scope global 2>/dev/null \
            | awk '{ print $4; exit }')"
        src="${src%%/*}"
    fi
    printf '%s' "$src"
}

# fetch_public_ip -- prints the first valid IPv4 answer, or nothing.
# Never fails the caller (set -e safe: every step is || true'd).
fetch_public_ip() {
    local url out
    for url in "${VPNBOX_IP_URLS[@]}"; do
        out="$(curl -fsSL --max-time 5 --retry 1 \
                   -A "vpnbox/${VPNBOX_VERSION}" \
                   "$url" 2>/dev/null || true)"
        out="$(printf '%s' "$out" | tr -d '[:space:]')"
        if is_ipv4 "$out"; then
            printf '%s' "$out"
            return 0
        fi
        # Amazon's endpoint answers with a trailing newline only; already
        # stripped. Anything else means the endpoint changed or is down.
        info "Public-IP lookup via ${url} returned a non-IPv4 answer; trying the next one." >&2
    done
    return 1
}

# resolve_public_address -- decides the public address to advertise.
# Sets PUBLIC_ADDRESS. Precedence:
#   1. --public-ip / VPNBOX_PUBLIC_IP (validated, never prompted)
#   2. a successful HTTPS lookup, confirmed interactively
#   3. leftover: an interactive ask with the local address pre-filled
resolve_public_address() {
    local override="${VPNBOX_PUBLIC_IP:-}" detected="" confirmed

    if [[ -n "$override" ]]; then
        is_ipv4 "$override" \
            || die "--public-ip '${override}' is not a valid IPv4 address."
        PUBLIC_ADDRESS="$override"
        log "Public address: ${PUBLIC_ADDRESS} (from --public-ip)"
        return 0
    fi

    detected="$(fetch_public_ip || true)"

    if [[ -n "$detected" ]]; then
        if ! vpnbox_interactive; then
            PUBLIC_ADDRESS="$detected"
            log "Public address: ${PUBLIC_ADDRESS} (detected)"
            return 0
        fi
        confirmed="$(ask "Detected public address (press ENTER to accept, or type a different one)" "$detected")"
        is_ipv4 "$confirmed" \
            || die "'${confirmed}' is not a valid IPv4 address."
        PUBLIC_ADDRESS="$confirmed"
        log "Public address: ${PUBLIC_ADDRESS}"
        return 0
    fi

    # No lookup worked. Ask, defaulting to the local address.
    local fallback
    fallback="$(local_address)"
    warn "Could not detect the public address over HTTPS (no endpoint answered)."
    warn "If this server is behind 1:1 NAT, enter the external address clients should use."
    if ! vpnbox_interactive; then
        die "Public address unknown and no --public-ip given. Pass --public-ip <IPv4>."
    fi
    confirmed="$(ask "Public address clients will connect to" "$fallback")"
    is_ipv4 "$confirmed" || die "'${confirmed}' is not a valid IPv4 address."
    PUBLIC_ADDRESS="$confirmed"
    log "Public address: ${PUBLIC_ADDRESS}"
}
