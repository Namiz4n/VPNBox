# shellcheck shell=bash
# Prompts. Questions go to stderr, answers to stdout, so $(...) capture is
# clean. In --auto mode every prompt returns its default without reading.

# prompt_value "Question" "default" -> answer on stdout
prompt_value() {
  local question="$1" def="${2:-}" answer=""
  if [ "$OPT_AUTO" = "1" ] || [ ! -t 0 ]; then
    printf '%s\n' "$def"; return 0
  fi
  if [ -n "$def" ]; then
    printf '%s [%s]: ' "$question" "$def" >&2
  else
    printf '%s: ' "$question" >&2
  fi
  IFS= read -r answer || answer=""
  printf '%s\n' "${answer:-$def}"
}

# prompt_yes_no "Question" "y|n" -> exit 0 for yes
prompt_yes_no() {
  local question="$1" def="${2:-n}" answer=""
  if [ "$OPT_YES" = "1" ] || [ ! -t 0 ]; then
    [ "$def" = "y" ]; return
  fi
  local hint="[y/N]"; [ "$def" = "y" ] && hint="[Y/n]"
  printf '%s %s ' "$question" "$hint" >&2
  IFS= read -r answer || answer=""
  answer="${answer:-$def}"
  case "$answer" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# prompt_choice "Title" "opt1" "opt2" ... -> chosen index (1-based) on stdout
prompt_choice() {
  local title="$1"; shift
  local i=1 opt answer=""
  printf '%s\n' "$title" >&2
  for opt in "$@"; do printf '  %d) %s\n' "$i" "$opt" >&2; i=$((i + 1)); done
  if [ "$OPT_AUTO" = "1" ] || [ ! -t 0 ]; then printf '1\n'; return 0; fi
  printf 'Choose [1]: ' >&2
  IFS= read -r answer || answer=""
  answer="${answer:-1}"
  if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -ge 1 ] && [ "$answer" -le $# ]; then
    printf '%s\n' "$answer"
  else
    printf '1\n'
  fi
}
