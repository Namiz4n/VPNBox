#!/bin/bash
# tests/10-prompt.sh -- the prompt helpers write to stderr, the answer to
# stdout. Exercised through a real pseudo-terminal so the interactive branch
# runs, exactly as an operator would see it.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

# The driver is a small script that sources the bundle and prints markers.
# It runs under a pty via `script -qec` (util-linux) or python's pty module.
driver() {
    # Sourcing carries no positional parameters, so the bundle path is baked
    # in here instead of being passed as $1 (the placeholder is filled in at
    # generation time).
    cat >"${SBX}/driver.sh" <<EOS
# shellcheck shell=bash
cd "@@ROOT@@" || exit 1
# shellcheck disable=SC1090
VPNBOX_TEST_NO_DISPATCH=1 . ./dist/vpnbox.sh
out_ask="\$(ask "Name" "default-name")"
out_yn="\$(ask_yes_no "Continue" "y")"
out_choice="\$(ask_choice "DNS" 2 "one" "two" "three")"
printf 'ASK=<%s>\n' "\$out_ask"
printf 'YN=<%s>\n' "\$out_yn"
printf 'CHOICE=<%s>\n' "\$out_choice"
EOS
    # Bake the absolute path in at generation time (no metacharacters used
    # by the pattern beyond '|', which the replacement escapes).
    python3 - "${SBX}/driver.sh" "$ROOT" <<'EOP' 2>/dev/null \
        || sed -i "s|@@ROOT@@|${ROOT//|/\\|}|" "${SBX}/driver.sh"
import sys
path, root = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    text = fh.read()
with open(path, "w", encoding="utf-8", newline="\n") as fh:
    fh.write(text.replace("@@ROOT@@", root))
EOP
}

# run_pty SCRIPT [INPUT...] -- run under a pty, feeding lines on stdin.
# Prints the child's combined output. Uses `script` when present, else the
# literal pty through python3.
run_pty() {
    local script="$1" input="$2"
    if has script; then
        # -q quiet, -e return child's exit code, -c command.
        printf '%s' "$input" | script -qec "bash $(printf '%q' "$script")" /dev/null
    elif has python3 && python3 -c 'import pty' 2>/dev/null; then
        # pty.fork() gives the child a terminal for both stdin and stdout, so
        # the prompts run interactively; answers are written into the pty
        # master here (the script's own stdin is therefore not used).
        cat >"${SBX}/ptyrun.py" <<'EOP'
import os, pty, sys, time
script, answers = sys.argv[1], sys.argv[2].encode()
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", script])
data = b""

def drain() -> bool:
    """Read whatever is ready; False when the child is gone."""
    global data
    while True:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            return False
        if not chunk:
            return False
        data += chunk

# Wait for the first prompt, then answer the three questions.
time.sleep(1.0)
drain()
os.write(fd, answers)
deadline = time.time() + 30
while time.time() < deadline and drain():
    time.sleep(0.2)
os.waitpid(pid, 0)
sys.stdout.write(data.decode(errors="replace"))
EOP
        python3 -I "${SBX}/ptyrun.py" "$script" "$input"
    else
        return 1
    fi
}

SBX="$(sandbox)"
trap 'rm -rf -- "${SBX:?}"' EXIT

if ! (has script || { has python3 && python3 -c 'import pty' 2>/dev/null; }); then
    warn_skip "no pty tool (script(1) or python3 pty); prompt test skipped"
    summary
fi

driver
export SBX_TRAP=1

# Driver inputs: name prompt, y/n prompt (RETURN accepts default 'y'),
# choice prompt (2 -> "two").
input=$'alice\n\ny\n2\n'
out="$(run_pty "${SBX}/driver.sh" "$input" 2>&1 || true)"

# The captured variables must hold the answers alone, with no prompt text.
if grep -qF 'ASK=<alice>' <<<"$out"; then
    pass "ask(): answer captured cleanly, prompt not in \$(...)"
else
    fail "ask(): unexpected capture"
    printf '%s\n' "$out" >&2
fi
if grep -qF 'YN=<yes>' <<<"$out"; then
    pass "ask_yes_no(): prints exactly 'yes'"
else
    fail "ask_yes_no(): unexpected capture"
fi
if grep -qF 'CHOICE=<2>' <<<"$out"; then
    pass "ask_choice(): prints the chosen key"
else
    fail "ask_choice(): unexpected capture"
fi
# The prompt text must still be visible (on stderr -> terminal).
if grep -qF 'Name [default-name]:' <<<"$out"; then
    pass "ask(): prompt text still reaches the terminal"
else
    fail "ask(): prompt text disappeared"
fi
if grep -qF 'Continue [Y/n]:' <<<"$out"; then
    pass "ask_yes_no(): prompt text still reaches the terminal"
else
    fail "ask_yes_no(): prompt text disappeared"
fi
# And the answer line itself must not carry the prompt: ASK=<...> is alone.
if grep -qF 'ASK=<alice>' <<<"$out" && ! grep -qE 'ASK=<.*Name' <<<"$out"; then
    pass "prompt text is not mixed into the captured answer"
else
    fail "prompt text leaked into the captured answer"
fi

# Non-interactive: defaults come back, nothing is printed to stdout.
SBX_IN="$(sandbox)"
iso_out="$(VPNBOX_TEST_NO_DISPATCH=1 VPNBOX_TEST_ROOT=1 bash -c '
    . "'"$ROOT"'/dist/vpnbox.sh" 2>/dev/null
    a="$(ask "Name" "dflt" </dev/null)"
    b="$(ask_yes_no "Go" "n" </dev/null)"
    printf "%s|%s" "$a" "$b"
')"
rm -rf -- "${SBX_IN:?}"
if [[ "$iso_out" == "dflt|no" ]]; then
    pass "non-interactive: ask() and ask_yes_no() return the defaults"
else
    fail "non-interactive defaults: got '$iso_out'"
fi

summary
