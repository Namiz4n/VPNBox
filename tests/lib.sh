# shellcheck shell=bash
# shellcheck disable=SC2015,SC2034
# Shared test helpers: every test runs in a throwaway sandbox; nothing
# touches the dev machine's /etc, systemd, apt or firewall.
set -euo pipefail
cd "$(dirname "$0")/.."
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
not_ok() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1" >&2; }
assert_contains() { # haystack needle label
  case "$1" in *"$2"*) ok "$3" ;; *) not_ok "$3 (missing: $2)" ;; esac
}
assert_not_contains() {
  case "$1" in *"$2"*) not_ok "$3 (unexpected: $2)" ;; *) ok "$3" ;; esac
}
assert_file() { [ -f "$1" ] && ok "$2" || not_ok "$2 (no file: $1)"; }
assert_no_file() { [ ! -e "$1" ] && ok "$2" || not_ok "$2 (still exists: $1)"; }
finish() {
  printf '%s: %d passed, %d failed\n' "$(basename "$0")" "$PASS" "$FAIL"
  [ "$FAIL" -eq 0 ]
}

setup_sandbox() {
  SANDBOX="$(mktemp -d)"
  export VPNBOX_TEST_ROOT=1 VPNBOX_TEST_SANDBOX=1 VPNBOX_TEST_OS="${VPNBOX_TEST_OS:-ubuntu:24.04}"
  export VPNBOX_ETC_DIR="$SANDBOX/etc" VPNBOX_STATE_DIR="$SANDBOX/state"
  export VPNBOX_BIN_DIR="$SANDBOX/bin" VPNBOX_SYSTEMD_DIR="$SANDBOX/systemd"
  export VPNBOX_WG_DIR="$SANDBOX/wireguard" VPNBOX_OVPN_DIR="$SANDBOX/openvpn"
  export VPNBOX_OCSERV_DIR="$SANDBOX/ocserv" VPNBOX_SYSCTL_FILE="$SANDBOX/sysctl.conf"
  # Use real pinned binaries when a cache is provided, stubs otherwise.
  if [ -z "${VPNBOX_BIN_CACHE:-}" ]; then export VPNBOX_TEST_ALLOW_STUB=1; fi
  trap 'rm -rf "$SANDBOX"' EXIT
}
