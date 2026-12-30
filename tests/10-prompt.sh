#!/bin/bash
# shellcheck disable=SC2015
# Prompt helpers: non-tty returns defaults; a real pty round-trips input
# and keeps the question on stderr / answer on stdout.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox

out="$(VPNBOX_TEST_NO_DISPATCH=1 bash -c 'source dist/vpnbox.sh; OPT_AUTO=0; prompt_value "Name" "def"' </dev/null)"
[ "$out" = "def" ] && ok "prompt_value non-tty default" || not_ok "prompt_value non-tty: $out"

out="$(VPNBOX_TEST_NO_DISPATCH=1 bash -c 'source dist/vpnbox.sh; OPT_AUTO=1; prompt_value "Name" "auto-def"')"
[ "$out" = "auto-def" ] && ok "prompt_value --auto default" || not_ok "prompt_value auto: $out"

if command -v python3 >/dev/null 2>&1; then
  out="$(python3 - <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c",
        'VPNBOX_TEST_NO_DISPATCH=1; source dist/vpnbox.sh; '
        'a=$(prompt_value "Client name" "client1"); printf "ANSWER=%s\\n" "$a"'])
os.write(fd, b"phone\n")
data = b""
try:
    while True:
        chunk = os.read(fd, 1024)
        if not chunk: break
        data += chunk
except OSError:
    pass
os.waitpid(pid, 0)
sys.stdout.write(data.decode(errors="replace"))
PY
)"
  assert_contains "$out" "ANSWER=phone" "pty prompt round-trip"
  assert_contains "$out" "Client name [client1]" "pty prompt shows default"
else
  printf '::warning::python3 missing; pty prompt test skipped\n' >&2
fi

finish
