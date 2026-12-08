# shellcheck shell=bash
# VPNBox shared library -- interactive prompts.
#
# Hard rule: the prompt text goes to STDERR, the answer to STDOUT. Callers
# use  x="$(ask_prompt ...)"  and must receive the answer alone.

# ask TEXT DEFAULT -- free-form question. Prints the answer on stdout.
ask() {
    local text="$1" default="${2:-}" reply
    if ! vpnbox_interactive; then
        printf '%s' "$default"
        return 0
    fi
    if [[ -n "$default" ]]; then
        printf '%s [%s]: ' "$text" "$default" >&2
    else
        printf '%s: ' "$text" >&2
    fi
    read -r reply || reply=""
    printf '%s' "${reply:-$default}"
}

# ask_yes_no TEXT DEFAULT(y|n) -- prints exactly "yes" or "no".
ask_yes_no() {
    local text="$1" default="${2:-n}" reply
    if ! vpnbox_interactive; then
        [[ "${default,,}" == "y"* ]] && printf 'yes' || printf 'no'
        return 0
    fi
    local hint="y/N"
    [[ "${default,,}" == "y"* ]] && hint="Y/n"
    while true; do
        printf '%s [%s]: ' "$text" "$hint" >&2
        read -r reply || reply=""
        reply="${reply:-$default}"
        case "${reply,,}" in
            y|yes) printf 'yes'; return 0 ;;
            n|no)  printf 'no';  return 0 ;;
            *) warn "Please answer y or n." ;;
        esac
    done
}

# ask_choice TEXT DEFAULT -- numbered menu; prints the chosen key on stdout.
#   ask_choice "DNS" 1  "Cloudflare 1.1.1.1"  "Quad9 9.9.9.9"
ask_choice() {
    local text="$1" default="$2"; shift 2
    local -a options=("$@")
    local i reply

    if ! vpnbox_interactive; then
        printf '%s' "$default"
        return 0
    fi
    printf '%s\n' "$text" >&2
    for i in "${!options[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${options[$i]}" >&2
    done
    while true; do
        printf 'Choose [%s]: ' "$default" >&2
        read -r reply || reply=""
        reply="${reply:-$default}"
        [[ "$reply" =~ ^[0-9]+$ ]] || { warn "Enter a number."; continue; }
        ((reply >= 1 && reply <= ${#options[@]})) || { warn "Out of range."; continue; }
        printf '%s' "$reply"
        return 0
    done
}

# pause_for_enter [TEXT]
pause_for_enter() {
    [[ -t 0 ]] || return 0
    printf '%s' "${1:-Press ENTER to continue...}" >&2
    read -r _ || true
    return 0
}

# clear_screen -- only on a terminal.
clear_screen() {
    if [[ -t 2 ]]; then
        printf '\033[H\033[2J' >&2
    fi
    return 0
}
