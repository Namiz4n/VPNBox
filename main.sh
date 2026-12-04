#!/bin/bash
#
# main.sh -- VPNBox Installation & Toolkit Menu
#
# Presents a menu to install/manage OpenVPN (via the pinned angristan
# installer), WireGuard (via the standalone wireguard-install.sh in this
# repo), and a set of first-party VPN/proxy tools that live in this
# repository's tools/ directory (OpenConnect, MTProto, Cloudflare WARP,
# PPTP, L2TP/IPsec, GRE tunnel).
#
# All child scripts are downloaded to a temp file and executed so nothing
# is left behind in the current working directory.
#
# One-liner, already root:
#   bash <(curl -Ls --max-time 60 --retry 3 https://raw.githubusercontent.com/Namiz4n/VPNBox/refs/heads/main/main.sh)
#
# One-liner as a normal user with sudo -- download first, then run the file.
# (sudo closes inherited file descriptors, so it cannot open the /dev/fd/N
# behind the <(...) form above; do not put sudo in front of that form.)
#   curl -fsSL --max-time 60 --retry 3 -o /tmp/vpnbox.sh \
#     https://raw.githubusercontent.com/Namiz4n/VPNBox/refs/heads/main/main.sh
#   sudo bash /tmp/vpnbox.sh
#
# Do not pipe this script into bash (curl ... | bash): the menu reads the
# answer from stdin, which the pipe would occupy with the script itself.
#
# Override the repo ref used to fetch this repo's own child scripts:
#   VPN_INSTALL_REF=my-branch bash <(curl -Ls --max-time 60 --retry 3 ...)
# with sudo (the variable must come AFTER sudo, or sudo drops it):
#   sudo VPN_INSTALL_REF=my-branch bash /tmp/vpnbox.sh

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

# --- configuration ----------------------------------------------------------
REPO="Namiz4n/VPNBox"
REF="${VPN_INSTALL_REF:-main}"
RAW_BASE="https://raw.githubusercontent.com/${REPO}/refs/heads/${REF}"

# --- root check -------------------------------------------------------------
if [[ "$(id -u)" -ne 0 ]]; then
    echo -e "${RED}Error: this script must be run as root.${NC}" >&2
    # One-line, copy-pasteable hint for the most common way people start the
    # menu (piped from curl): $0 is then not a real file, so point at the URL.
    echo -e "${YELLOW}Re-run as root — download first, then sudo bash:${NC}" >&2
    echo "  curl -fsSL --max-time 60 --retry 3 -o /tmp/vpnbox.sh ${RAW_BASE}/main.sh && sudo bash /tmp/vpnbox.sh" >&2
    exit 1
fi

# --- helpers ----------------------------------------------------------------
# Download a remote script to a temp file, run it, then clean up.
# Usage: run_remote_script <url>
#
# No EXIT trap is used here: a trap registered inside a function would
# outlive the function and reference a local that is out of scope at
# shell exit ("tmp: unbound variable"), leaking the temp file. Instead the
# temp file is removed explicitly on both the failure and success paths.
run_remote_script() {
    local url="$1"
    local filename
    filename="${url##*/}"
    local tmp
    tmp="$(mktemp /tmp/vpnbox.XXXXXX)"

    echo -e "${GREEN}Fetching ${filename}...${NC}" >&2
    if ! curl -fsSL --max-time 60 --retry 3 -o "$tmp" "$url"; then
        echo -e "${RED}Error: failed to download ${filename} from ${url}${NC}" >&2
        rm -f "$tmp"
        echo ""
        echo -e "${YELLOW}Press ENTER to return to the menu...${NC}"
        read -rsn 1 _ || true
        return 1
    fi

    bash "$tmp"
    rm -f "$tmp"
    echo ""
    echo -e "${YELLOW}Press ENTER to return to the menu...${NC}"
    read -rsn 1 _ || true
    return 0
}

# --- main menu loop ---------------------------------------------------------
while true; do
    clear
    echo -e "${YELLOW}+----------------------------------------------------------------+${NC}"
    echo -e "${GREEN}|              VPNBox Installation & Toolkit Menu               |${NC}"
    echo -e "${YELLOW}+----------------------------------------------------------------+${NC}"
    echo -e "${BLUE}|${YELLOW}  1.${NC} ${CYAN}OpenVPN (pinned angristan installer)${NC}                    ${BLUE}|${NC}"
    echo -e "${BLUE}|${YELLOW}  2.${NC} ${CYAN}WireGuard (standalone installer)${NC}                         ${BLUE}|${NC}"
    echo -e "${YELLOW}+----------------------------------------------------------------+${NC}"
    echo -e "${BLUE}|${YELLOW}  3.${NC} ${CYAN}OpenConnect VPN (ocserv)${NC}                                 ${BLUE}|${NC}"
    echo -e "${BLUE}|${YELLOW}  4.${NC} ${CYAN}MTProto proxy (Telegram)${NC}                                 ${BLUE}|${NC}"
    echo -e "${YELLOW}+----------------------------------------------------------------+${NC}"
    echo -e "${BLUE}|${YELLOW}  5.${NC} ${CYAN}Cloudflare WARP${NC}                                          ${BLUE}|${NC}"
    echo -e "${BLUE}|${YELLOW}  6.${NC} ${CYAN}PPTP VPN server${NC}                                          ${BLUE}|${NC}"
    echo -e "${BLUE}|${YELLOW}  7.${NC} ${CYAN}L2TP/IPsec VPN server${NC}                                    ${BLUE}|${NC}"
    echo -e "${BLUE}|${YELLOW}  8.${NC} ${CYAN}GRE tunnel${NC}                                               ${BLUE}|${NC}"
    echo -e "${YELLOW}+----------------------------------------------------------------+${NC}"
    echo -e "${BLUE}|${YELLOW}  0.${NC} ${RED}Quit${NC}                                                     ${BLUE}|${NC}"
    echo -e "${YELLOW}+----------------------------------------------------------------+${NC}"
    echo ""
    read -rp "Enter option number: " choice

    case "$choice" in
        1)
            run_remote_script "${RAW_BASE}/install_openvpn.sh"
            ;;
        2)
            run_remote_script "${RAW_BASE}/wireguard-install.sh"
            ;;
        3)
            run_remote_script "${RAW_BASE}/tools/ocserv.sh"
            ;;
        4)
            run_remote_script "${RAW_BASE}/tools/mtproto.sh"
            ;;
        5)
            run_remote_script "${RAW_BASE}/tools/warp.sh"
            ;;
        6)
            run_remote_script "${RAW_BASE}/tools/pptp.sh"
            ;;
        7)
            run_remote_script "${RAW_BASE}/tools/l2tp.sh"
            ;;
        8)
            run_remote_script "${RAW_BASE}/tools/gre.sh"
            ;;
        0)
            echo -e "${GREEN}Exiting...${NC}"
            exit 0
            ;;
        *)
            echo -e "${RED}Invalid option. Try again.${NC}"
            sleep 1
            ;;
    esac
done
