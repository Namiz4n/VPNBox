# shellcheck shell=bash
# shellcheck disable=SC2034
# VPNBox 2.1.0 - shared core: logging, paths, OS guard, flags, secrets,
# state/client stores, backup + rollback, safe removal, download+verify.
# This file is concatenated into every bundle by build.sh; it is not
# meant to be run on its own.

VPNBOX_VERSION="2.1.0"

# --- paths (every path is redirectable for the sandboxed test suite) ---
VPNBOX_ETC_DIR="${VPNBOX_ETC_DIR:-/etc/vpnbox}"
VPNBOX_STATE_DIR="${VPNBOX_STATE_DIR:-/var/lib/vpnbox}"
VPNBOX_BIN_DIR="${VPNBOX_BIN_DIR:-/usr/local/lib/vpnbox}"
VPNBOX_SYSTEMD_DIR="${VPNBOX_SYSTEMD_DIR:-/etc/systemd/system}"
VPNBOX_SYSCTL_FILE="${VPNBOX_SYSCTL_FILE:-/etc/sysctl.d/99-vpnbox.conf}"
VPNBOX_WG_DIR="${VPNBOX_WG_DIR:-/etc/wireguard}"
VPNBOX_OVPN_DIR="${VPNBOX_OVPN_DIR:-/etc/openvpn/server}"
VPNBOX_OCSERV_DIR="${VPNBOX_OCSERV_DIR:-/etc/ocserv}"

# shellcheck disable=SC2034
# --- pinned upstream binaries (see docs/SOURCES.md) ---
HYSTERIA_VERSION="2.14.1"
HYSTERIA_SHA256_AMD64="365d2ad2c8c3c5318930ed85f9ed2c204154af4159da327d44253f66fc200115"
HYSTERIA_SHA256_ARM64="01dc94b66fbe0b59e8ccfcc9884bf86436f705aa85d5ad91b41e4392edc2ac18"
SINGBOX_VERSION="1.14.11"
SINGBOX_SHA256_AMD64="4ee312005becc6cdb9315508f42238d2908eac62cde895d2000aa278ec7feeec"
SINGBOX_SHA256_ARM64="ec4d676f4f92b6f75065eb9b8e5ea9a3f4181d0624ba1517b5bebd4409bf4182"

# --- logging (stderr only; stdout is data) ---
log_info() { printf '[vpnbox] %s\n' "$*" >&2; }
log_warn() { printf '[vpnbox] WARNING: %s\n' "$*" >&2; }
log_error() { printf '[vpnbox] ERROR: %s\n' "$*" >&2; }
die() { log_error "$*"; exit 1; }

is_sandbox() { [ "${VPNBOX_TEST_SANDBOX:-0}" = "1" ]; }

# --- module registry (filled by module_register in each module) ---
declare -a MODULE_NAMES=()
declare -A MODULE_TITLE=() MODULE_DESC=() MODULE_PREFIX=()
module_register() { # name title description prefix
  MODULE_NAMES+=("$1")
  MODULE_TITLE["$1"]="$2"
  MODULE_DESC["$1"]="$3"
  MODULE_PREFIX["$1"]="$4"
}
module_known() { [ -n "${MODULE_PREFIX[$1]:-}" ]; }

# --- guards ---
require_root() {
  if [ "${VPNBOX_TEST_ROOT:-0}" = "1" ]; then return 0; fi
  [ "$(id -u)" -eq 0 ] || die "This script must run as root (try: sudo bash $0 ...)."
}

# Supported: Debian 12/13, Ubuntu 22.04/24.04/26.04.
check_os() {
  local id="" ver="" line
  if [ -n "${VPNBOX_TEST_OS:-}" ]; then
    id="${VPNBOX_TEST_OS%%:*}"; ver="${VPNBOX_TEST_OS##*:}"
  else
    [ -r /etc/os-release ] || die "Cannot read /etc/os-release; unsupported system."
    while IFS= read -r line; do
      case "$line" in
        ID=*) id="${line#ID=}"; id="${id//\"/}" ;;
        VERSION_ID=*) ver="${line#VERSION_ID=}"; ver="${ver//\"/}" ;;
      esac
    done </etc/os-release
  fi
  case "$id:$ver" in
    debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) ;;
    *) die "Unsupported OS: ${id:-unknown} ${ver:-unknown}. Supported: Debian 12/13, Ubuntu 22.04/24.04/26.04." ;;
  esac
}

arch_name() {
  case "$(uname -m)" in
    x86_64|amd64) printf 'amd64\n' ;;
    aarch64|arm64) printf 'arm64\n' ;;
    *) die "Unsupported CPU architecture: $(uname -m) (need x86_64 or arm64)." ;;
  esac
}

# --- validation helpers ---
valid_client_name() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]; }
valid_ipv4() {
  local ip="$1" o
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  # shellcheck disable=SC2206
  local -a parts=($ip)
  for o in "${parts[@]}"; do [ "$o" -le 255 ] || return 1; done
}
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
valid_domain() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; }

# --- secrets (never logged by callers except show-client/show-qr) ---
gen_password() { # hex password, default 32 chars
  local n="${1:-16}"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$n"
  else
    head -c "$n" /dev/urandom | od -An -tx1 | tr -d ' \n'; printf '\n'
  fi
}
gen_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    local h; h="$(gen_password 16)"
    printf '%s-%s-4%s-%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:16:4}" "${h:20:12}"
  fi
}
gen_b64() { # N random bytes, base64 (for Shadowsocks 2022 keys)
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 "$1" | tr -d '\n'; printf '\n'
  else
    head -c "$1" /dev/urandom | base64 | tr -d '\n'; printf '\n'
  fi
}

urlencode() {
  local s="$1" out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9._~-]) out+="$c" ;;
      *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
    esac
  done
  printf '%s\n' "$out"
}
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  printf '%s' "$s"
}
b64url() { printf '%s' "$1" | base64 | tr '+/' '-_' | tr -d '=\n'; printf '\n'; }

# --- filesystem safety ---
# safe_rm_rf PATH PREFIX: only delete a non-empty absolute path under PREFIX.
safe_rm_rf() {
  local path="$1" prefix="$2"
  [ -n "$path" ] && [ -n "$prefix" ] || die "safe_rm_rf: empty argument"
  case "$path" in /*) ;; *) die "safe_rm_rf: refusing relative path: $path" ;; esac
  [ "$path" != "/" ] || die "safe_rm_rf: refusing to delete /"
  case "$path" in
    "$prefix"/*) ;;
    *) die "safe_rm_rf: refusing $path (not under $prefix)" ;;
  esac
  rm -rf -- "$path"
}

ensure_dir() { # path [mode]
  mkdir -p -- "$1"
  chmod "${2:-0755}" -- "$1"
}
# write_file PATH MODE  (content on stdin, atomic via temp file)
write_file() {
  local path="$1" mode="${2:-0644}" tmp
  ensure_dir "$(dirname -- "$path")"
  tmp="$(mktemp "$(dirname -- "$path")/.vpnbox-tmp.XXXXXX")"
  cat >"$tmp"
  chmod "$mode" -- "$tmp"
  mv -f -- "$tmp" "$path"
}
backup_file() { # keep one timestamped backup before we edit a system file
  local path="$1"
  [ -e "$path" ] || return 0
  local bak; bak="${path}.vpnbox-bak-$(date +%Y%m%d%H%M%S)"
  cp -a -- "$path" "$bak"
  log_info "Backed up $path -> $bak"
}

# --- rollback (file-based so it survives the install subshell) ---
ROLLBACK_FILE=""
rollback_begin() {
  ensure_dir "$VPNBOX_STATE_DIR" 0700
  ROLLBACK_FILE="$VPNBOX_STATE_DIR/.rollback-$$"
  : >"$ROLLBACK_FILE"; chmod 0600 "$ROLLBACK_FILE"
}
# Record a path we are about to create/modify: restore or delete on failure.
rollback_track_file() {
  [ -n "$ROLLBACK_FILE" ] || return 0
  local path="$1"
  if [ -e "$path" ]; then
    local saved="${path}.vpnbox-rollback-$$"
    cp -a -- "$path" "$saved" 2>/dev/null || true
    printf 'restore\t%s\t%s\n' "$path" "$saved" >>"$ROLLBACK_FILE"
  else
    printf 'delete\t%s\t\n' "$path" >>"$ROLLBACK_FILE"
  fi
}
rollback_track_cmd() { # command string run (best effort) on rollback
  [ -n "$ROLLBACK_FILE" ] || return 0
  printf 'cmd\t%s\t\n' "$1" >>"$ROLLBACK_FILE"
}
rollback_commit() {
  [ -n "$ROLLBACK_FILE" ] || return 0
  local kind path saved
  while IFS="$(printf '\t')" read -r kind path saved; do
    if [ "$kind" = "restore" ] && [ -n "$saved" ]; then rm -f -- "$saved"; fi
  done <"$ROLLBACK_FILE"
  rm -f -- "$ROLLBACK_FILE"
  ROLLBACK_FILE=""
}
rollback_run() {
  [ -n "$ROLLBACK_FILE" ] && [ -f "$ROLLBACK_FILE" ] || return 0
  log_warn "Install failed; rolling back this module's changes..."
  local kind path saved
  # reverse order
  tac "$ROLLBACK_FILE" | while IFS="$(printf '\t')" read -r kind path saved; do
    case "$kind" in
      delete) rm -rf -- "$path" ;;
      restore) [ -e "$saved" ] && mv -f -- "$saved" "$path" ;;
      cmd) eval "$path" >/dev/null 2>&1 || true ;;
    esac
  done
  rm -f -- "$ROLLBACK_FILE"
  ROLLBACK_FILE=""
}

# --- apt (no-op in sandbox) ---
apt_install() {
  if is_sandbox; then log_info "[sandbox] apt-get install -y $*"; return 0; fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq "$@"
}

# --- systemd (no-op in sandbox) ---
systemd_write_unit() { # name ; unit content on stdin
  local name="$1"
  ensure_dir "$VPNBOX_SYSTEMD_DIR"
  rollback_track_file "$VPNBOX_SYSTEMD_DIR/$name"
  write_file "$VPNBOX_SYSTEMD_DIR/$name" 0644
  if ! is_sandbox; then systemctl daemon-reload; fi
}
systemd_enable_start() { # unit
  if is_sandbox; then log_info "[sandbox] systemctl enable --now $1"; return 0; fi
  systemctl enable --now "$1"
}
systemd_restart() {
  if is_sandbox; then log_info "[sandbox] systemctl restart $1"; return 0; fi
  systemctl restart "$1"
}
systemd_stop_disable() {
  if is_sandbox; then log_info "[sandbox] systemctl disable --now $1"; return 0; fi
  systemctl disable --now "$1" >/dev/null 2>&1 || true
}
systemd_is_active() {
  if is_sandbox; then printf 'sandbox\n'; return 0; fi
  systemctl is-active "$1" 2>/dev/null || printf 'inactive\n'
}
ensure_system_user() { # name
  if is_sandbox; then return 0; fi
  id "$1" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$1"
}

# --- pinned binary download with SHA256 verification ---
# download_verified URL SHA256 DEST
download_verified() {
  local url="$1" sha="$2" dest="$3" tmp actual
  ensure_dir "$(dirname -- "$dest")"
  tmp="$(mktemp)"
  if is_sandbox && [ -n "${VPNBOX_BIN_CACHE:-}" ] && [ -f "$VPNBOX_BIN_CACHE/$(basename -- "$url")" ]; then
    cp -- "$VPNBOX_BIN_CACHE/$(basename -- "$url")" "$tmp"
  elif is_sandbox && [ "${VPNBOX_TEST_ALLOW_STUB:-0}" = "1" ]; then
    printf '#!/bin/sh\necho stub-binary\n' >"$tmp"
    log_warn "[sandbox] using stub binary for $(basename -- "$url")"
  else
    curl -fsSL --retry 3 -o "$tmp" "$url" || { rm -f "$tmp"; die "Download failed: $url"; }
  fi
  if ! { is_sandbox && [ "${VPNBOX_TEST_ALLOW_STUB:-0}" = "1" ] && [ ! -f "${VPNBOX_BIN_CACHE:-/nonexistent}/$(basename -- "$url")" ]; }; then
    actual="$(sha256sum "$tmp" | awk '{print $1}')"
    if [ "$actual" != "$sha" ]; then
      rm -f "$tmp"
      die "SHA256 mismatch for $url (got $actual, expected $sha). Refusing to install."
    fi
  fi
  chmod 0755 "$tmp"
  mv -f -- "$tmp" "$dest"
  log_info "Installed verified binary: $dest"
}

# --- shared sing-box binary (TUIC / VLESS / Shadowsocks) ---
# One binary, separate config + systemd unit per module. A marker file per
# module tracks users of the binary; uninstalling one module never removes
# the binary while another module still needs it.
singbox_bin() { printf '%s/sing-box/sing-box\n' "$VPNBOX_BIN_DIR"; }
singbox_ensure() { # module
  local mod="$1" arch sha url tarball dir
  ensure_dir "$VPNBOX_BIN_DIR/sing-box" 0755
  ensure_dir "$VPNBOX_BIN_DIR/.users" 0755
  : >"$VPNBOX_BIN_DIR/.users/sing-box-$mod"
  if [ -x "$(singbox_bin)" ] && "$(singbox_bin)" version 2>/dev/null | grep -q "sing-box version $SINGBOX_VERSION"; then
    return 0
  fi
  arch="$(arch_name)"
  if [ "$arch" = "amd64" ]; then sha="$SINGBOX_SHA256_AMD64"; else sha="$SINGBOX_SHA256_ARM64"; fi
  url="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/sing-box-${SINGBOX_VERSION}-linux-${arch}.tar.gz"
  tarball="$(mktemp -d)/sing-box.tar.gz"
  download_verified "$url" "$sha" "$tarball"
  dir="$(mktemp -d)"
  if tar -xzf "$tarball" -C "$dir" 2>/dev/null; then
    install -m 0755 "$dir/sing-box-${SINGBOX_VERSION}-linux-${arch}/sing-box" "$(singbox_bin)" 2>/dev/null \
      || install -m 0755 "$dir"/*/sing-box "$(singbox_bin)" \
      || die "Failed to install sing-box binary (disk full?)."
  elif is_sandbox && [ "${VPNBOX_TEST_ALLOW_STUB:-0}" = "1" ] && [ -z "${VPNBOX_BIN_CACHE:-}" ]; then
    # Sandbox stub (tests only, VPNBOX_TEST_ALLOW_STUB=1).
    printf '#!/bin/sh\necho "sing-box version %s"\n' "$SINGBOX_VERSION" >"$(singbox_bin)"
    chmod 0755 "$(singbox_bin)"
  else
    die "Failed to extract sing-box tarball."
  fi
  rm -rf -- "$dir" "$(dirname -- "$tarball")"
}
singbox_release() { # module
  rm -f -- "$VPNBOX_BIN_DIR/.users/sing-box-$1"
  local remaining=0 marker
  for marker in "$VPNBOX_BIN_DIR/.users"/sing-box-*; do
    [ -e "$marker" ] && remaining=1
  done
  if [ "$remaining" = "0" ]; then
    safe_rm_rf "$VPNBOX_BIN_DIR/sing-box" "$VPNBOX_BIN_DIR"
  fi
}
# singbox_unit MODULE DESCRIPTION CONFIG_PATH
singbox_unit() {
  local mod="$1" desc="$2" cfg="$3"
  ensure_system_user vpnbox
  systemd_write_unit "vpnbox-$mod.service" <<EOF
[Unit]
Description=VPNBox $desc (sing-box)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=vpnbox
ExecStart=$(singbox_bin) run -c $cfg
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$VPNBOX_ETC_DIR/$mod $VPNBOX_STATE_DIR

[Install]
WantedBy=multi-user.target
EOF
}

# --- TLS helper: self-signed EC cert (domain certs are module-specific) ---
# tls_selfsigned DIR CN  -> creates DIR/cert.pem + DIR/key.pem if missing
tls_selfsigned() {
  local dir="$1" cn="$2"
  ensure_dir "$dir" 0700
  if [ -f "$dir/cert.pem" ] && [ -f "$dir/key.pem" ]; then return 0; fi
  rollback_track_file "$dir/cert.pem"; rollback_track_file "$dir/key.pem"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -days 3650 -keyout "$dir/key.pem" -out "$dir/cert.pem" \
    -subj "/CN=$cn" -addext "subjectAltName=DNS:$cn" >/dev/null 2>&1 \
    || die "Failed to generate self-signed certificate (openssl)."
  chmod 0600 "$dir/key.pem"; chmod 0644 "$dir/cert.pem"
}

# --- key=value state + client stores ---
state_file() { printf '%s/%s.state\n' "$VPNBOX_STATE_DIR" "$1"; }
clients_dir() { printf '%s/%s.clients\n' "$VPNBOX_STATE_DIR" "$1"; }
state_get() { # module key [default]
  local f; f="$(state_file "$1")"
  if [ -f "$f" ]; then
    local v; v="$(grep -E "^$2=" "$f" | tail -1 | cut -d= -f2- || true)"
    if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
  fi
  printf '%s\n' "${3:-}"
}
state_set() { # module key value
  local f; f="$(state_file "$1")"
  ensure_dir "$VPNBOX_STATE_DIR" 0700
  touch "$f"; chmod 0600 "$f"
  local tmp; tmp="$(mktemp)"
  grep -v -E "^$2=" "$f" >"$tmp" || true
  printf '%s=%s\n' "$2" "$3" >>"$tmp"
  chmod 0600 "$tmp"; mv -f -- "$tmp" "$f"
}
client_file() { printf '%s/%s\n' "$(clients_dir "$1")" "$2"; }
client_exists() { [ -f "$(client_file "$1" "$2")" ]; }
client_get() { # module name key [default]
  local f; f="$(client_file "$1" "$2")"
  if [ -f "$f" ]; then
    local v; v="$(grep -E "^$3=" "$f" | tail -1 | cut -d= -f2- || true)"
    if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
  fi
  printf '%s\n' "${4:-}"
}
client_set() { # module name key value
  local f; f="$(client_file "$1" "$2")"
  ensure_dir "$(clients_dir "$1")" 0700
  touch "$f"; chmod 0600 "$f"
  local tmp; tmp="$(mktemp)"
  grep -v -E "^$3=" "$f" >"$tmp" || true
  printf '%s=%s\n' "$3" "$4" >>"$tmp"
  chmod 0600 "$tmp"; mv -f -- "$tmp" "$f"
}
list_client_names() { # module
  local d; d="$(clients_dir "$1")"
  [ -d "$d" ] || return 0
  local f
  for f in "$d"/*; do [ -e "$f" ] && basename -- "$f"; done | sort
}
module_installed() { [ "$(state_get "$1" installed 0)" = "1" ]; }

# --- global flags ---
# shellcheck disable=SC2034
OPT_AUTO=0; OPT_YES=0; OPT_PUBLIC_IP=""; OPT_DOMAIN=""; OPT_PORT=""
OPT_OBFS=""; OPT_SNI=""; OPT_DNS=""; OPT_PROTOCOLS=""; OPT_EMAIL=""
OPT_QUOTA=""; OPT_DAYS=""; OPT_EXPIRES=""; OPT_NEVER=0; OPT_ADMINS=""
declare -a ARGS=()
parse_flags() {
  ARGS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --auto) OPT_AUTO=1; OPT_YES=1 ;;
      --yes|-y) OPT_YES=1 ;;
      --public-ip) shift; OPT_PUBLIC_IP="${1:-}" ;;
      --public-ip=*) OPT_PUBLIC_IP="${1#*=}" ;;
      --domain) shift; OPT_DOMAIN="${1:-}" ;;
      --domain=*) OPT_DOMAIN="${1#*=}" ;;
      --port) shift; OPT_PORT="${1:-}" ;;
      --port=*) OPT_PORT="${1#*=}" ;;
      --obfs) shift; OPT_OBFS="${1:-}" ;;
      --obfs=*) OPT_OBFS="${1#*=}" ;;
      --sni|--dest) shift; OPT_SNI="${1:-}" ;;
      --sni=*|--dest=*) OPT_SNI="${1#*=}" ;;
      --dns) shift; OPT_DNS="${1:-}" ;;
      --dns=*) OPT_DNS="${1#*=}" ;;
      --email) shift; OPT_EMAIL="${1:-}" ;;
      --email=*) OPT_EMAIL="${1#*=}" ;;
      --protocols) shift; OPT_PROTOCOLS="${1:-}" ;;
      --protocols=*) OPT_PROTOCOLS="${1#*=}" ;;
      --quota) shift; OPT_QUOTA="${1:-}" ;;
      --quota=*) OPT_QUOTA="${1#*=}" ;;
      --days) shift; OPT_DAYS="${1:-}" ;;
      --days=*) OPT_DAYS="${1#*=}" ;;
      --expires) shift; OPT_EXPIRES="${1:-}" ;;
      --expires=*) OPT_EXPIRES="${1#*=}" ;;
      --never) OPT_NEVER=1 ;;
      --admins) shift; OPT_ADMINS="${1:-}" ;;
      --admins=*) OPT_ADMINS="${1#*=}" ;;
      --help|-h) ARGS+=("--help") ;;
      --) shift; while [ $# -gt 0 ]; do ARGS+=("$1"); shift; done; break ;;
      --*) die "Unknown flag: $1 (see --help)" ;;
      *) ARGS+=("$1") ;;
    esac
    shift
  done
}

# singbox_tls_json MODULE DOMAIN SNI ALPN_JSON
# Prints a sing-box inbound "tls" object. With a domain, sing-box ACME
# issues the certificate (needs TCP/80 reachable); otherwise the module's
# self-signed EC cert under $ETC/<module>/ is used.
singbox_tls_json() {
  local mod="$1" domain="$2" sni="$3" alpn="${4:-[]}"
  if [ -n "$domain" ]; then
    printf '{"enabled":true,"server_name":"%s","alpn":%s,"acme":{"domain":["%s"],"email":"%s"}}' \
      "$(json_escape "$domain")" "$alpn" "$(json_escape "$domain")" \
      "$(json_escape "${OPT_EMAIL:-admin@$domain}")"
  else
    printf '{"enabled":true,"server_name":"%s","alpn":%s,"certificate_path":"%s/%s/cert.pem","key_path":"%s/%s/key.pem"}' \
      "$(json_escape "$sni")" "$alpn" "$VPNBOX_ETC_DIR" "$mod" "$VPNBOX_ETC_DIR" "$mod"
  fi
}
