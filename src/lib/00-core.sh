# shellcheck shell=bash
# VPNBox shared library -- core helpers.
#
# This file is concatenated into dist/*.sh by build.sh. It is not a
# standalone script: no shebang, no top-level side effects beyond
# variable initialisation.
#
# Invariant used throughout the library: human-readable output goes to
# STDERR; STDOUT carries answers and data only. Callers can therefore
# freely capture function output with $(...) without polluting it.

set -euo pipefail

# shellcheck disable=SC2034  # read by other library files
VPNBOX_VERSION="1.0.0"

# Directory layout. Both are overridable so the test suite can point them
# at a scratch directory without touching the machine.
# shellcheck disable=SC2034  # read by other library files
VPNBOX_ETC="${VPNBOX_ETC_DIR:-/etc/vpnbox}"
VPNBOX_STATE="${VPNBOX_STATE_DIR:-/var/lib/vpnbox}"
# shellcheck disable=SC2034  # read by other library files
VPNBOX_BACKUP_DIR="${VPNBOX_STATE}/backups"

# 0 = currently inside an automated run (--auto or non-tty stdin).
VPNBOX_AUTO="${VPNBOX_AUTO:-0}"

# Colour output only when stderr is a terminal.
if [[ -t 2 ]]; then
    C_RED=$'\033[0;31m'
    C_GREEN=$'\033[0;32m'
    C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[0;34m'
    C_CYAN=$'\033[0;36m'
    C_BOLD=$'\033[1m'
    C_OFF=$'\033[0m'
else
    # shellcheck disable=SC2034  # read by other library files
    C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN='' C_BOLD='' C_OFF=''
fi

log()  { printf '%s\n' "${C_GREEN}$*${C_OFF}" >&2; }
info() { printf '%s\n' "${C_BLUE}$*${C_OFF}" >&2; }
warn() { printf '%s\n' "${C_YELLOW}Warning: $*${C_OFF}" >&2; }
err()  { printf '%s\n' "${C_RED}Error: $*${C_OFF}" >&2; }
die()  { err "$*"; exit 1; }

# Fail with an error that is already formatted by a tool; used where the
# message has several lines (e.g. a failing command's own output).
die_raw()  { printf '%s\n' "$*" >&2; exit 1; }

# vpnbox_interactive: true when a human can answer a prompt.
vpnbox_interactive() {
    [[ -t 0 && "$VPNBOX_AUTO" != "1" ]]
}

# require_root -- every entry point starts with this.
require_root() {
    # VPNBOX_TEST_ROOT=1 lets the test suite exercise logic that is not
    # root-specific on an unprivileged machine (CI never sets it).
    [[ "${VPNBOX_TEST_ROOT:-0}" == "1" ]] && return 0
    if [[ "$(id -u)" -ne 0 ]]; then
        err "This script must be run as root."
        info "Try: sudo bash $0"
        info "or download first, then run the file with sudo (see --help)."
        exit 1
    fi
}

# ssh_note -- root via sudo is fine, but never through a pipe.
require_not_piped() {
    # When the script is piped into bash, $0 is "bash" and stdin is the
    # script text: prompts would read the script instead of the keyboard.
    if [[ ! -t 0 && -z "${VPNBOX_ALLOW_NONTTY:-}" ]]; then
        # Only a problem for interactive flows; --auto and subcommands work.
        :
    fi
}

# --- helpers ---------------------------------------------------------------

# command_exists NAME
command_exists() { command -v "$1" >/dev/null 2>&1; }

# validate_client_name NAME -- DNS-label-ish, safe as a filename.
validate_client_name() {
    local name="$1"
    [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,62}$ ]] \
        || die "Client name '${name}' is invalid. Allowed: letters, digits, '_', '.', '-'; must not start with '.' or '-'."
    [[ "$name" != "server" ]] || die "The name 'server' is reserved."
}

#Guard an rm -rf target: absolute, non-empty, not "/", under a prefix.
safe_rm_rf() {
    local path="$1" prefix="$2"
    [[ -n "$path" ]] || die "safe_rm_rf: empty path"
    [[ "$path" == /* ]] || die "safe_rm_rf: not absolute: $path"
    [[ "$path" != "/" ]] || die "safe_rm_rf: refusing to remove /"
    [[ "$path" == "$prefix"/* ]] || die "safe_rm_rf: $path is not under $prefix"
    # Never follow a symlink out of the expected tree.
    [[ -L "$path" ]] && { rm -f -- "$path"; return 0; }
    rm -rf -- "$path"
}

# is_ipv4 STRING -- strict dotted-quad validation.
is_ipv4() {
    local ip="$1" a b c d
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
    c="${BASH_REMATCH[3]}" d="${BASH_REMATCH[4]}"
    ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255)) || return 1
    return 0
}

# is_private_ipv4 STRING -- RFC1918, loopback, link-local, CGNAT.
is_private_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^10\. ]] && return 0
    [[ "$ip" =~ ^192\.168\. ]] && return 0
    [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] && return 0
    [[ "$ip" =~ ^127\. ]] && return 0
    [[ "$ip" =~ ^169\.254\. ]] && return 0
    [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]] && return 0
    return 1
}

# is_ipv4_cidr STRING
is_ipv4_cidr() {
    local cidr="$1" prefix
    [[ "$cidr" == */* ]] || return 1
    is_ipv4 "${cidr%/*}" || return 1
    prefix="${cidr#*/}"
    [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
    ((10#$prefix <= 32)) || return 1
    return 0
}

# ipv4_to_int ADDR -- 32-bit integer of a dotted quad.
ipv4_to_int() {
    local IFS='.' a b c d
    read -r a b c d <<<"$1"
    printf '%d' $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
}

# cidr_network CIDR -- normalised network address of CIDR.
cidr_network() {
    local ip prefix mask net
    ip="$(ipv4_to_int "${1%/*}")"
    prefix="${1#*/}"
    if ((10#$prefix == 0)); then
        mask=0
    else
        mask=$(( (0xFFFFFFFF << (32 - 10#$prefix)) & 0xFFFFFFFF ))
    fi
    net=$(( ip & mask ))
    printf '%d.%d.%d.%d' $(( (net >> 24) & 255 )) $(( (net >> 16) & 255 )) \
        $(( (net >> 8) & 255 )) $(( net & 255 ))
}

# cidr_overlap A B -- true when two IPv4 CIDRs share any address.
cidr_overlap() {
    local a_ip a_p b_ip b_p
    is_ipv4_cidr "$1" && is_ipv4_cidr "$2" || return 1
    a_ip="$(ipv4_to_int "${1%/*}")"; a_p="${1#*/}"
    b_ip="$(ipv4_to_int "${2%/*}")"; b_p="${2#*/}"
    local a_mask b_mask
    if ((10#$a_p == 0)); then a_mask=0; else a_mask=$(( (0xFFFFFFFF << (32 - 10#$a_p)) & 0xFFFFFFFF )); fi
    if ((10#$b_p == 0)); then b_mask=0; else b_mask=$(( (0xFFFFFFFF << (32 - 10#$b_p)) & 0xFFFFFFFF )); fi
    [[ $((a_ip & a_mask)) -eq $((b_ip & a_mask)) ]] \
        || [[ $((a_ip & b_mask)) -eq $((b_ip & b_mask)) ]]
}

# cidr_prefix_len CIDR -> prefix length.
cidr_prefix_len() { printf '%s' "${1#*/}"; }

# host_in_cidr ADDR CIDR
host_in_cidr() {
    local ip net prefix mask
    is_ipv4 "$1" && is_ipv4_cidr "$2" || return 1
    ip="$(ipv4_to_int "$1")"; net="$(ipv4_to_int "${2%/*}")"; prefix="${2#*/}"
    if ((10#$prefix == 0)); then mask=0; else mask=$(( (0xFFFFFFFF << (32 - 10#$prefix)) & 0xFFFFFFFF )); fi
    (( (ip & mask) == (net & mask) ))
}

# strip_cidr ADDR/PREFIX -> ADDR
strip_cidr() { printf '%s' "${1%%/*}"; }

# --- platform --------------------------------------------------------------

VPNBOX_DISTRO="" VPNBOX_RELEASE="" VPNBOX_CODENAME=""

detect_os() {
    if [[ -n "${VPNBOX_TEST_OS:-}" ]]; then
        # Test hook: "ubuntu:24.04" or "debian:13". CI never sets it.
        VPNBOX_DISTRO="${VPNBOX_TEST_OS%%:*}"
        VPNBOX_RELEASE="${VPNBOX_TEST_OS#*:}"
        VPNBOX_CODENAME="test"
        return 0
    fi
    [[ -r /etc/os-release ]] || die "Cannot detect OS: /etc/os-release is missing."
    # shellcheck source=/dev/null
    . /etc/os-release
    VPNBOX_DISTRO="${ID:-unknown}"
    VPNBOX_RELEASE="${VERSION_ID:-unknown}"
    # shellcheck disable=SC2034  # used by status output
    VPNBOX_CODENAME="${VERSION_CODENAME:-unknown}"
    case "${VPNBOX_DISTRO}" in
        ubuntu)
            case "$VPNBOX_RELEASE" in
                22.04|24.04|26.04) : ;;
                *) die "Unsupported Ubuntu release: ${VPNBOX_RELEASE}. Supported: 22.04, 24.04, 26.04." ;;
            esac
            ;;
        debian)
            case "$VPNBOX_RELEASE" in
                12|13) : ;;
                *) die "Unsupported Debian release: ${VPNBOX_RELEASE}. Supported: 12, 13." ;;
            esac
            ;;
        *)
            die "Unsupported OS: ${VPNBOX_DISTRO} ${VPNBOX_RELEASE}. VPNBox supports Debian 12/13 and Ubuntu 22.04/24.04/26.04."
            ;;
    esac
}

os_pretty() { printf '%s %s' "${VPNBOX_DISTRO}" "${VPNBOX_RELEASE}"; }

# --- packages --------------------------------------------------------------

APT_UPDATED=0
apt_refresh() {
    [[ "$APT_UPDATED" == "1" ]] && return 0
    info "Updating package lists..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq </dev/null >&2 \
        || die "apt-get update failed."
    APT_UPDATED=1
}

# pkg_candidate PKG -- prints the candidate version, or "(none)".
pkg_candidate() {
    apt-cache policy "$1" 2>/dev/null \
        | awk '/Candidate:/ { print $2; exit }'
}

# pkg_available PKG -- true when apt has an install candidate.
pkg_available() {
    local cand
    cand="$(pkg_candidate "$1")"
    [[ -n "$cand" && "$cand" != "(none)" ]]
}

# pkg_installed PKG
pkg_installed() {
    dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null | grep -q '^ii'
}

# preflight_packages PKG... -- every package must have an install candidate.
preflight_packages() {
    local missing=() pkg
    for pkg in "$@"; do
        pkg_available "$pkg" || missing+=("$pkg")
    done
    if ((${#missing[@]} > 0)); then
        err "These packages are not installable on $(os_pretty):"
        printf '  - %s\n' "${missing[@]}" >&2
        info "Check that the 'main' (and on Ubuntu 'universe') components are enabled:"
        info "  add-apt-repository universe   # Ubuntu"
        info "  apt-get update"
        exit 1
    fi
}

# apt_install PKG...
apt_install() {
    local pkg
    for pkg in "$@"; do
        pkg_installed "$pkg" && continue
        info "Installing ${pkg}..."
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" </dev/null >&2 \
            || die "apt-get install ${pkg} failed."
    done
}

# --- files -----------------------------------------------------------------

chmod_600() { chmod 0600 -- "$1"; }

# write_file PATH MODE -- contents on stdin. Creates parent dirs.
write_file() {
    local path="$1" mode="${2:-0644}" dir tmp
    dir="$(dirname -- "$path")"
    mkdir -p -- "$dir"
    tmp="$(mktemp "${dir}/.vpnbox.XXXXXX")"
    cat >"$tmp"
    chmod "$mode" -- "$tmp"
    mv -f -- "$tmp" "$path"
}

# ensure_dir PATH MODE
ensure_dir() { mkdir -p -- "$1" && chmod "$2" -- "$1"; }

# --- trap plumbing ---------------------------------------------------------
#
# Under set -e an EXIT trap that returns non-zero aborts the shell at a
# surprising point. Every trap body below therefore ends with a successful
# command, and cleans up defensively.

VPNBOX_TMPDIRS=()
VPNBOX_ROLLBACK_FN=""

register_tmpdir() {
    VPNBOX_TMPDIRS+=("$1")
    if [[ -z "${VPNBOX_TMPTRAP:-}" ]]; then
        VPNBOX_TMPTRAP=1
        trap 'vpnbox_cleanup_tmpdirs' EXIT
    fi
}

vpnbox_cleanup_tmpdirs() {
    local d
    for d in ${VPNBOX_TMPDIRS[@]+"${VPNBOX_TMPDIRS[@]}"}; do
        [[ -n "$d" && "$d" == /tmp/* ]] && rm -rf -- "$d"
    done
    return 0
}

vpnbox_mktempdir() {
    local d
    d="$(mktemp -d /tmp/vpnbox.XXXXXX)"
    register_tmpdir "$d"
    printf '%s' "$d"
}

# on_failure ROLLBACK_FUNCTION -- installs an EXIT trap that calls ROLLBACK
# when the script exits non-zero.
on_failure() {
    VPNBOX_ROLLBACK_FN="$1"
    trap 'vpnbox_exit_handler' EXIT
}

vpnbox_exit_handler() {
    local code=$?
    if ((code != 0)) && [[ -n "${VPNBOX_ROLLBACK_FN:-}" ]]; then
        warn "Installation failed; rolling back..."
        "$VPNBOX_ROLLBACK_FN" || true
    fi
    vpnbox_cleanup_tmpdirs
    return 0
}

# --- command line ---------------------------------------------------------
#
# One flag parser for both bundles, so the same words work before or after
# the subcommand:  wireguard.sh --auto install   ==  wireguard.sh install --auto
# Non-option words are collected in VPNBOX_POSITIONALS; the callers decide
# which are the subcommand and its arguments.
# The VPNBOX_* assignments below are read by the bundled modules.
VPNBOX_POSITIONALS=()
# shellcheck disable=SC2034
vpnbox_parse_flags() {
    VPNBOX_POSITIONALS=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto)      VPNBOX_AUTO=1; shift ;;
            --yes)       VPNBOX_ASSUME_YES=1; shift ;;
            --public-ip)
                [[ $# -ge 2 ]] || die "--public-ip needs an IPv4 address."
                VPNBOX_PUBLIC_IP="$2"
                is_ipv4 "$VPNBOX_PUBLIC_IP"                     || die "--public-ip '${VPNBOX_PUBLIC_IP}' is not a valid IPv4 address."
                shift 2 ;;
            --protocols)
                [[ $# -ge 2 ]] || die "--protocols needs a comma-separated list."
                VPNBOX_PROTOCOLS="$2"; shift 2 ;;
            --domain)
                [[ $# -ge 2 ]] || die "--domain needs a host name."
                VPNBOX_DOMAIN="$2"; shift 2 ;;
            --port)
                [[ $# -ge 2 ]] || die "--port needs a number."
                VPNBOX_WG_PORT="$2"; VPNBOX_OVPN_PORT_UDP="$2"; shift 2 ;;
            --port-udp)
                [[ $# -ge 2 ]] || die "--port-udp needs a number."
                VPNBOX_OVPN_PORT_UDP="$2"; shift 2 ;;
            --port-tcp)
                [[ $# -ge 2 ]] || die "--port-tcp needs a number."
                VPNBOX_OVPN_PORT_TCP="$2"; shift 2 ;;
            --subnet)
                [[ $# -ge 2 ]] || die "--subnet needs a CIDR."
                VPNBOX_WG_SUBNET="$2"; VPNBOX_WG_SUBNET_GIVEN=1; shift 2 ;;
            --dns)
                [[ $# -ge 2 ]] || die "--dns needs a value."
                VPNBOX_DNS="$2"; shift 2 ;;
            --mtu)
                [[ $# -ge 2 ]] || die "--mtu needs a number."
                VPNBOX_WG_MTU="$2"; shift 2 ;;
            --only)
                [[ $# -ge 2 ]] || die "--only needs udp or tcp."
                VPNBOX_ONLY="$2"; shift 2 ;;
            --help|-h)
                vpnbox_usage; exit 0 ;;
            -*)          err "Unknown option: $1"; exit 2 ;;
            *)           VPNBOX_POSITIONALS+=("$1"); shift ;;
        esac
    done
}

# --- module registration ---------------------------------------------------
#
# A module calls module_register once, then defines mod_<name>_* functions.
# dist/vpnbox.sh discovers modules from the registry; dist/<name>.sh finds
# its own functions through VPNBOX_DIST_MODULE.
VPNBOX_MODULES=()
declare -A VPNBOX_MODULE_TITLE=()
declare -A VPNBOX_MODULE_DESC=()
# shellcheck disable=SC2034  # read by the dispatcher and the menu
declare -A VPNBOX_MODULE_PREFIX=()

module_register() {
    local name="$1" title="$2" desc="$3" prefix="${4:-$1}"
    VPNBOX_MODULES+=("$name")
    # shellcheck disable=SC2034  # read by the menu build
    VPNBOX_MODULE_TITLE["$name"]="$title"
    # shellcheck disable=SC2034  # read by the menu build
    VPNBOX_MODULE_DESC["$name"]="$desc"
    # shellcheck disable=SC2034  # read by the dispatcher and the menu
    VPNBOX_MODULE_PREFIX["$name"]="$prefix"
}

# vpnbox_stop_before_changes -- test hook. Guided flows call this right
# before their first system change so CI can exercise every prompt.
vpnbox_stop_before_changes() {
    if [[ "${VPNBOX_TEST_STOP_BEFORE_CHANGES:-0}" == "1" ]]; then
        log "VPNBOX_TEST_STOP_BEFORE_CHANGES=1: stopping before the first system change."
        exit 0
    fi
}

# --- misc ------------------------------------------------------------------

# confirm_destructive PROMPT DEFAULT -- yes/no gate for irreversible actions.
confirm_destructive() {
    local prompt="$1" default="${2:-n}"
    if ! vpnbox_interactive; then
        [[ "$default" == "y" ]] || die "$prompt (refused in non-interactive mode without --yes)"
        return 0
    fi
    local reply
    reply="$(ask_yes_no "$prompt" "$default")"
    [[ "$reply" == "yes" ]]
}

# service_active UNIT
service_active() {
    systemctl is-active --quiet "$1" 2>/dev/null
}

# service_enabled UNIT
service_enabled() {
    systemctl is-enabled --quiet "$1" 2>/dev/null
}

# default_iface -- interface of the IPv4 default route.
default_iface() {
    ip -4 route show default 2>/dev/null \
        | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

# default_src -- source address the kernel picks for 1.1.1.1.
default_src() {
    ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }'
}
