# shellcheck shell=bash
# --- dispatcher (dist/<module>.sh) ----------------------------------------
#
# A standalone module bundle: no arguments runs the guided install (or the
# management menu when installed); subcommands match the library contract.
#
# build.sh replaces @@MODULE@@ below with the module name.

vpnbox_usage() {
    local name
    name="$(basename "$0")"
    cat <<EOF
VPNBox ${VPNBOX_VERSION} -- ${name}
Usage:
  bash ${name}                 guided install, or the management menu
  bash ${name} <subcommand>    automation
  bash ${name} --help          this text

Subcommands:
  install
  add-client NAME
  remove-client NAME
  list-clients
  show-client NAME
  status
  print-config
  uninstall

Flags:
  --auto                 no prompts; use flags/env vars or defaults
  --yes                  confirm destructive actions in --auto mode
  --public-ip IPv4       address clients connect to (skips detection)
  --port N               service port
  --dns "A, B"           client DNS servers (or "none")
  --subnet CIDR          client subnet (wireguard)
  --mtu N                WireGuard MTU (default 1420)
  --only udp|tcp         OpenVPN profile limited to one instance
  --domain NAME          host name clients use instead of the public IP

Environment:
  VPNBOX_PUBLIC_IP       same as --public-ip
  VPNBOX_AUTO=1          same as --auto
EOF
}

# vpnbox_parse_common ARGS... -- shared flags (vpnbox_parse_flags in the
# library), then the first non-option word becomes the subcommand and the
# rest its arguments. Flags may appear anywhere.
vpnbox_parse_common() {
    vpnbox_parse_flags "$@"
    VPNBOX_SUBCOMMAND=""
    VPNBOX_SUBCOMMAND_ARGS=()
    if ((${#VPNBOX_POSITIONALS[@]} > 0)); then
        VPNBOX_SUBCOMMAND="${VPNBOX_POSITIONALS[0]}"
        VPNBOX_SUBCOMMAND_ARGS=("${VPNBOX_POSITIONALS[@]:1}")
    fi
}

main_module() {
    local name="${VPNBOX_DIST_MODULE:-}" prefix
    [[ -n "$name" ]] || die "This bundle is missing VPNBOX_DIST_MODULE."
    prefix="${VPNBOX_MODULE_PREFIX[$name]:-$name}"

    VPNBOX_AUTO="${VPNBOX_AUTO:-0}"
    vpnbox_parse_common "$@"

    if [[ -z "$VPNBOX_SUBCOMMAND" ]]; then
        if "${prefix}_installed"; then
            "${prefix}_dispatch" menu
        else
            "${prefix}_dispatch" install
        fi
        return 0
    fi
    "${prefix}_dispatch" "${VPNBOX_SUBCOMMAND}" \
        ${VPNBOX_SUBCOMMAND_ARGS[@]+"${VPNBOX_SUBCOMMAND_ARGS[@]}"}
}

VPNBOX_DIST_MODULE="@@MODULE@@"
# VPNBOX_TEST_NO_DISPATCH=1 lets the test suite source this bundle and call
# the generator functions directly (CI only; never set by the installers).
if [[ "${VPNBOX_TEST_NO_DISPATCH:-0}" != "1" ]]; then
    main_module "$@"
fi
