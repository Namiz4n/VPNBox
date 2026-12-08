# shellcheck shell=bash
# VPNBox shared library -- secrets.
#
# Generated with openssl (available everywhere we support) or the tools'
# own generators (wg genkey / wg genpsk). Files are 0600 from the moment
# they exist; values are never logged except in the final client summary
# that the operator explicitly asked for.

# random_hex BYTES -- lowercase hex on stdout.
random_hex() {
    local bytes="${1:-16}"
    openssl rand -hex "$bytes"
}

# random_password LEN -- URL-safe alphanumerics, no shell metacharacters.
random_password() {
    local len="${1:-24}"
    LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$len"
    printf '\n'
}

# require_secret_file PATH -- refuses group/world access.
require_secret_file() {
    local path="$1" mode
    [[ -e "$path" ]] || die "Expected secret file is missing: ${path}"
    mode="$(stat -c '%a' "$path")"
    if [[ "$mode" != "600" && "$mode" != "400" ]]; then
        warn "${path} has mode ${mode}; tightening to 600."
        chmod 0600 -- "$path"
    fi
}

# redact STRING -- prints a masked value for logs.
redact() {
    local s="$1"
    if ((${#s} <= 8)); then
        printf '****'
    else
        printf '%s****%s' "${s:0:2}" "${s: -2}"
    fi
}
