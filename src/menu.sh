# shellcheck shell=bash
# --- menu (dist/vpnbox.sh) ------------------------------------------------
#
# One entry point for every module. No arguments: the ASCII menu. With
# arguments: the same subcommand contract as the module bundles, plus the
# "all" flow (install several modules in sequence).
# shellcheck disable=SC2034  # read by the flag parser in the library
VPNBOX_PROTOCOLS=""

VPNBOX_LEGACY=(
    "ocserv|OpenConnect VPN (ocserv)|tools/ocserv.sh"
    "l2tp|L2TP/IPsec VPN|tools/l2tp.sh"
    "mtproto|MTProto proxy (Telegram)|tools/mtproto.sh"
    "warp|Cloudflare WARP|tools/warp.sh"
)

VPNBOX_RAW_BASE="${VPNBOX_RAW_BASE:-https://raw.githubusercontent.com/Namiz4n/VPNBox/refs/heads/main}"

vpnbox_usage() {
    cat <<EOF
VPNBox ${VPNBOX_VERSION}
Usage:
  bash vpnbox.sh                     interactive menu
  bash vpnbox.sh <module> <command>  run one module's subcommand
  bash vpnbox.sh status              status of every installed module
  bash vpnbox.sh uninstall-all       uninstall every module we installed
  bash vpnbox.sh all --auto --protocols wireguard,openvpn [--domain example.com]
  bash vpnbox.sh --help

Modules: wireguard, openvpn
Legacy tools (fetch-and-run, not managed): ocserv, l2tp, mtproto, warp

Flags for "all": --protocols a,b   --domain NAME   --auto   --yes
               --public-ip IPv4    (plus any module flags, passed through)
EOF
}

# menu_width -- visible width of a string with ANSI escapes removed.
menu_visible_len() {
    local s="$1"
    # strip CSI sequences
    s="$(printf '%s' "$s" | sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g')"
    printf '%s' "${#s}"
}

# menu_line TEXT -- one box row padded to the fixed width.
VPNBOX_MENU_WIDTH="${VPNBOX_MENU_WIDTH:-62}"
menu_line() {
    local text="$1" pad
    VPNBOX_MENU_MAX_CONTENT=$(( VPNBOX_MENU_WIDTH - 2 ))
    if (( $(menu_visible_len "$text") > VPNBOX_MENU_MAX_CONTENT )); then
        text="${text:0:$((VPNBOX_MENU_MAX_CONTENT - 1))}~"
    fi
    pad=$(( VPNBOX_MENU_MAX_CONTENT - $(menu_visible_len "$text") ))
    printf '%s|%s%*s|%s\n' "${C_YELLOW}" "$text" "$pad" "" "${C_OFF}" >&2
}

# The rule spans the same visible width as a row: "+" + rule + "+" must
# equal "|" + content + "|" (VPNBOX_MENU_WIDTH characters).
menu_rule() {
    local i line=""
    for ((i = 0; i < VPNBOX_MENU_WIDTH - 2; i++)); do line+="-"; done
    printf '%s+%s+%s\n' "${C_YELLOW}" "$line" "${C_OFF}" >&2
}

vpnbox_header() {
    menu_rule
    menu_line " VPNBox ${VPNBOX_VERSION} -- $(os_pretty 2>/dev/null || printf 'Debian/Ubuntu')"
    menu_rule
}

# vpnbox_menu -- the interactive menu.
vpnbox_menu() {
    local choice i name title
    local -a entries=()
    local -a keys=()

    while true; do
        clear_screen
        vpnbox_header
        entries=(); keys=()
        i=0
        for name in "${VPNBOX_MODULES[@]}"; do
            title="${VPNBOX_MODULE_TITLE[$name]}"
            i=$((i + 1))
            keys+=("$i")
            entries+=("$name")
            menu_line " ${i}) ${title}"
        done
        menu_line " ---- Install ALL (choose which) ----"
        VPNBOX_ALL_INDEX=$((i + 1))
        menu_line " ${VPNBOX_ALL_INDEX}) Install ALL (choose which)"
        VPNBOX_STATUS_INDEX=$((i + 2))
        menu_line " ${VPNBOX_STATUS_INDEX}) Status of everything"
        VPNBOX_UNINST_INDEX=$((i + 3))
        menu_line " ${VPNBOX_UNINST_INDEX}) Uninstall everything"
        VPNBOX_SHOWALL_INDEX=$((i + 4))
        menu_line " ${VPNBOX_SHOWALL_INDEX}) Show all client configs"
        menu_rule
        menu_line " Legacy tools (not yet migrated)"
        local j=0
        for name in "${!VPNBOX_LEGACY[@]}"; do
            j=$((j + 1))
            IFS='|' read -r _ title _ <<<"${VPNBOX_LEGACY[$name]}"
            menu_line " L${j}) ${title}"
        done
        menu_rule
        menu_line " q) Quit"
        menu_rule
        printf 'Choose: ' >&2
        read -r choice || return 0

        case "$choice" in
            q|Q|0) return 0 ;;
        esac
        if [[ "$choice" =~ ^L([0-9]+)$ ]]; then
            local idx=$(( BASH_REMATCH[1] - 1 ))
            if ((idx >= 0 && idx < ${#VPNBOX_LEGACY[@]})); then
                IFS='|' read -r _ title path <<<"${VPNBOX_LEGACY[$idx]}"
                vpnbox_run_legacy "$title" "$path"
                continue
            fi
        fi
        if [[ "$choice" =~ ^[0-9]+$ ]]; then
            if [[ "$choice" == "$VPNBOX_ALL_INDEX" ]]; then
                vpnbox_install_all
            elif [[ "$choice" == "$VPNBOX_STATUS_INDEX" ]]; then
                vpnbox_status_all
            elif [[ "$choice" == "$VPNBOX_UNINST_INDEX" ]]; then
                vpnbox_uninstall_all
            elif [[ "$choice" == "$VPNBOX_SHOWALL_INDEX" ]]; then
                vpnbox_show_all_clients
            elif ((choice >= 1 && choice <= ${#entries[@]})); then
                name="${entries[$((choice - 1))]}"
                vpnbox_open_module "$name"
            else
                warn "Invalid choice."
            fi
            pause_for_enter
            continue
        fi
        warn "Invalid choice."
    done
}

# vpnbox_open_module NAME -- module menu or install, like the standalone.
vpnbox_open_module() {
    local name="$1" prefix="${VPNBOX_MODULE_PREFIX[$1]}"
    if "${prefix}_installed"; then
        "${prefix}_dispatch" menu
    else
        "${prefix}_dispatch" install
    fi
}

# vpnbox_status_all -- one line per module.
vpnbox_status_all() {
    local name prefix
    info "VPNBox status on $(os_pretty)"
    for name in "${VPNBOX_MODULES[@]}"; do
        prefix="${VPNBOX_MODULE_PREFIX[$name]}"
        if "${prefix}_installed"; then
            info "${VPNBOX_MODULE_TITLE[$name]}: installed"
            "${prefix}_dispatch" status || true
        else
            info "${VPNBOX_MODULE_TITLE[$name]}: not installed"
        fi
    done
    info "Legacy tools are managed by their own scripts; nothing to report."
    registry_list
}

# vpnbox_uninstall_all -- reverse order, our modules only.
vpnbox_uninstall_all() {
    local name prefix i
    if vpnbox_interactive; then
        [[ "$(ask_yes_no "Uninstall every VPNBox module?" n)" == "yes" ]] || return 0
    fi
    for ((i = ${#VPNBOX_MODULES[@]} - 1; i >= 0; i--)); do
        name="${VPNBOX_MODULES[$i]}"
        prefix="${VPNBOX_MODULE_PREFIX[$name]}"
        if "${prefix}_installed"; then
            info "Uninstalling ${VPNBOX_MODULE_TITLE[$name]}..."
            "${prefix}_dispatch" uninstall || warn "Uninstall of ${name} failed."
        fi
    done
    log "Done."
}

vpnbox_show_all_clients() {
    local name prefix
    for name in "${VPNBOX_MODULES[@]}"; do
        prefix="${VPNBOX_MODULE_PREFIX[$name]}"
        if "${prefix}_installed"; then
            printf '\n%s\n' "${C_BOLD}${VPNBOX_MODULE_TITLE[$name]}${C_OFF}" >&2
            "${prefix}_dispatch" list-clients || true
        fi
    done
}

# vpnbox_run_legacy TITLE PATH -- existing fetch-and-run behaviour.
vpnbox_run_legacy() {
    local title="$1" path="$2" tmp
    require_root
    tmp="$(mktemp /tmp/vpnbox-legacy.XXXXXX)"
    info "Fetching ${title} (${path})..."
    if ! curl -fsSL --max-time 60 --retry 3 -o "$tmp" "${VPNBOX_RAW_BASE}/${path}"; then
        rm -f "$tmp"
        warn "Download failed: ${VPNBOX_RAW_BASE}/${path}"
        return 1
    fi
    bash "$tmp" || warn "The ${title} script exited with an error."
    rm -f "$tmp"
    return 0
}

# vpnbox_install_all -- checklist, plan, one confirmation, sequential run.
vpnbox_install_all() {
    local name prefix
    # Choose which modules.
    local -a chosen=("${VPNBOX_MODULES[@]}")
    if vpnbox_interactive; then
        info "Which modules should be installed? (default: all)"
        for name in "${VPNBOX_MODULES[@]}"; do
            if [[ "$(ask_yes_no "Install ${VPNBOX_MODULE_TITLE[$name]}?" y)" != "yes" ]]; then
                chosen=("${chosen[@]/$name/}")
            fi
        done
    fi
    local -a list=()
    for name in "${chosen[@]}"; do [[ -n "$name" ]] && list+=("$name"); done
    ((${#list[@]} > 0)) || { warn "Nothing selected."; return 0; }

    if [[ -z "${PUBLIC_ADDRESS:-}" ]]; then
        PUBLIC_ADDRESS="$(resolve_public_address >/dev/null 2>&1; printf '%s' "${PUBLIC_ADDRESS:-}")" || true
    fi
    # Optional domain, asked once.
    local domain="${VPNBOX_DOMAIN:-}"
    if [[ -z "$domain" ]] && vpnbox_interactive; then
        domain="$(ask "Domain name for client profiles (optional, ENTER to skip)" "")"
    fi

    vpnbox_print_plan "${list[@]}" "$domain"
    if vpnbox_interactive; then
        [[ "$(ask_yes_no "Install the modules above?" y)" == "yes" ]] || return 0
    fi

    local rc=0
    for name in "${list[@]}"; do
        prefix="${VPNBOX_MODULE_PREFIX[$name]}"
        info "=== ${VPNBOX_MODULE_TITLE[$name]} ==="
        if ! "${prefix}_dispatch" install; then
            err "${VPNBOX_MODULE_TITLE[$name]} failed; stopped before the remaining modules."
            err "Earlier modules stay installed; the failed one rolled itself back."
            return 1
        fi
    done
    vpnbox_summary
    return "$rc"
}

vpnbox_print_plan() {
    local domain="$1"; shift
    local name prefix p
    info "Install plan:"
    for name in "$@"; do
        case "$name" in
            wireguard)
                p="${VPNBOX_WG_PORT:-51820}"
                info "  WireGuard   UDP/${p}, subnet ${VPNBOX_WG_SUBNET:-10.66.66.0/24}"
                ;;
            openvpn)
                info "  OpenVPN     UDP/${VPNBOX_OVPN_PORT_UDP:-1194} + TCP/${VPNBOX_OVPN_PORT_TCP:-8443}, subnets ${VPNBOX_OVPN_SUBNET_UDP:-10.8.0.0/24} and ${VPNBOX_OVPN_SUBNET_TCP:-10.8.1.0/24}"
                ;;
        esac
    done
    [[ -n "$domain" ]] && info "  Domain:     ${domain}"
    info "  Public IP:  ${PUBLIC_ADDRESS:-<detected>}"
}

vpnbox_summary() {
    local name prefix
    info ""
    info "================ Installation summary ================"
    for name in "${VPNBOX_MODULES[@]}"; do
        prefix="${VPNBOX_MODULE_PREFIX[$name]}"
        if "${prefix}_installed"; then
            info "${VPNBOX_MODULE_TITLE[$name]}: installed"
            "${prefix}_dispatch" status || true
        fi
    done
    info "Client files:"
    for name in "${VPNBOX_MODULES[@]}"; do
        prefix="${VPNBOX_MODULE_PREFIX[$name]}"
        case "$name" in
            wireguard) info "  WireGuard: ${VPNBOX_ETC}/wireguard/clients/" ;;
            openvpn)   info "  OpenVPN:   ${VPNBOX_ETC}/openvpn/clients/" ;;
        esac
    done
    info "Remember to open the ports above in your cloud provider's firewall."
}

# vpnbox_all_auto -- non-interactive install of --protocols.
vpnbox_all_auto() {
    local csv="${1:-}" name proto
    local -a protos=()
    [[ -n "$csv" ]] || die "all --auto needs --protocols wireguard,openvpn"
    local -a list=()
    IFS=',' read -ra protos <<<"$csv"
    for proto in ${protos[@]+"${protos[@]}"}; do
        [[ -n "${VPNBOX_MODULE_PREFIX[$proto]:-}" ]] || die "Unknown protocol: ${proto}"
        list+=("$proto")
    done
    ((${#list[@]} > 0)) || die "No protocols selected."
    for proto in "${list[@]}"; do
        name="${VPNBOX_MODULE_PREFIX[$proto]}"
        info "=== ${VPNBOX_MODULE_TITLE[$proto]} ==="
        # Each module owns its state under ${VPNBOX_STATE}/<module>, so a
        # failure here cannot affect the next module's settings; the shared
        # registry is written only after a module succeeds.
        "${name}_dispatch" install \
            || die "${VPNBOX_MODULE_TITLE[$proto]} failed; earlier modules stay installed."
    done
    vpnbox_summary
}

# main_menu -- entry point of dist/vpnbox.sh.
main_menu() {
    vpnbox_parse_flags "$@"
    local -a pos=(${VPNBOX_POSITIONALS[@]+"${VPNBOX_POSITIONALS[@]}"})
    require_root
    detect_os
    registry_init

    if ((${#pos[@]} == 0)); then
        vpnbox_menu
        return 0
    fi

    case "${pos[0]}" in
        all)
            if [[ "${VPNBOX_AUTO:-0}" == "1" ]]; then
                vpnbox_all_auto "${VPNBOX_PROTOCOLS:-}"
            else
                # Interactive Install ALL: checklist, plan, one confirmation.
                # --protocols restricts the checklist when it was given.
                if [[ -n "${VPNBOX_PROTOCOLS:-}" ]]; then
                    local csv="$VPNBOX_PROTOCOLS" name proto
                    local -a restrict=() keep=()
                    IFS=',' read -ra restrict <<<"$csv"
                    for name in "${VPNBOX_MODULES[@]}"; do
                        for proto in "${restrict[@]}"; do
                            [[ "$name" == "$proto" ]] && keep+=("$name")
                        done
                    done
                    ((${#keep[@]} > 0)) || die "No known protocol in --protocols ${csv}."
                    VPNBOX_MODULES=("${keep[@]}")
                fi
                vpnbox_install_all
            fi
            ;;
        status)         vpnbox_status_all ;;
        uninstall-all)  vpnbox_uninstall_all ;;
        --help|-h)      vpnbox_usage ;;
        *)
            local prefix="${VPNBOX_MODULE_PREFIX[${pos[0]}]:-}"
            [[ -n "$prefix" ]]                 || die "Unknown command or module: ${pos[0]} (see --help)"
            "${prefix}_dispatch"                 ${pos[@]+"${pos[@]:1}"}
            ;;
    esac
    return 0
}

if [[ "${VPNBOX_TEST_NO_DISPATCH:-0}" != "1" ]]; then
    main_menu "$@"
fi
