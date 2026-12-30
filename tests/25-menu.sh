#!/bin/bash
# shellcheck disable=SC2015
# Menu rendering: all protocols + actions listed, quit works via pty,
# status-all works non-interactively.
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
setup_sandbox

out="$(bash dist/vpnbox.sh status)"
for title in Hysteria2 "TUIC v5" WireGuard OpenVPN Cisco "VLESS + REALITY" "Shadowsocks 2022"; do
  assert_contains "$out" "$title" "status-all lists $title"
done
assert_not_contains "$out" "legacy" "no legacy section"

if command -v python3 >/dev/null 2>&1; then
  out="$(python3 - <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "dist/vpnbox.sh"])
os.write(fd, b"13\n")  # 7 protocols + bot + 5 actions; 13 = Quit
data = b""
try:
    while True:
        chunk = os.read(fd, 4096)
        if not chunk: break
        data += chunk
except OSError:
    pass
_, status = os.waitpid(pid, 0)
sys.stdout.write(data.decode(errors="replace"))
sys.stdout.write("\nEXIT=%d\n" % os.waitstatus_to_exitcode(status))
PY
)"
  for label in Hysteria2 WireGuard "Telegram management bot" "Install ALL" "Status of all" "Show all client configs" "Uninstall ALL" Quit; do
    assert_contains "$out" "$label" "menu shows: $label"
  done
  assert_contains "$out" "EXIT=0" "menu quit exits 0"
else
  printf '::warning::python3 missing; menu pty test skipped\n' >&2
fi

finish
