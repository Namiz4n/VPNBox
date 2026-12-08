#!/bin/bash
# tests/25-menu.sh -- the ASCII menu geometry.
#
# Every rendered row between the rules must have exactly the box width in
# visible characters (ANSI sequences ignored), the rules must match it, and
# no content may be truncated to an empty row. Also checks that the menu
# lists every module and the legacy tools.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

SBX="$(sandbox)"
trap 'rm -rf -- "${SBX:?}"' EXIT

menu_out="${SBX}/menu.txt"
VPNBOX_TEST_ROOT=1 VPNBOX_TEST_OS=ubuntu:24.04 \
VPNBOX_ETC_DIR="${SBX}/etc" VPNBOX_STATE_DIR="${SBX}/state" \
    bash dist/vpnbox.sh </dev/null >"${menu_out}" 2>&1 || true

if [[ ! -s "$menu_out" ]]; then
    fail "vpnbox.sh produced no menu"
    summary
fi

# Measure. A row looks like  |text...|  ; a rule is  +-----+.
if ! (has python3 || has python); then
    warn_skip "python3 not available; exact menu measurement skipped"
    summary
fi

PYBIN="$(command -v python3 || command -v python)"
result="$("$PYBIN" -I - "$menu_out" <<'EOP'
import re, sys

ansi = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
rows = []
rules = []
for raw in open(sys.argv[1], encoding="utf-8", errors="replace"):
    line = ansi.sub("", raw.rstrip("\r\n"))
    if line.startswith("|") and line.endswith("|"):
        rows.append(line)
    elif line.startswith("+") and line.endswith("+") and set(line) <= set("+-"):
        rules.append(line)

widths_rows = {len(r) for r in rows}
widths_rules = {len(r) for r in rules}
problems = []
if not rows:
    problems.append("no box rows found")
if not rules:
    problems.append("no rules found")
if len(widths_rows) > 1:
    problems.append("row widths differ: %s" % sorted(widths_rows))
if len(widths_rules) > 1:
    problems.append("rule widths differ: %s" % sorted(widths_rules))
if widths_rows and widths_rules and widths_rows != widths_rules:
    problems.append("row width %s != rule width %s" % (sorted(widths_rows), sorted(widths_rules)))
# Nothing but spaces inside the border.
for r in rows:
    if r[1:-1].strip() == "":
        problems.append("empty row: %r" % r)
print("rows=%d rules=%d row_widths=%s rule_widths=%s" % (
    len(rows), len(rules), sorted(widths_rows), sorted(widths_rules)))
if problems:
    print("PROBLEMS: " + "; ".join(problems))
    sys.exit(1)
sys.exit(0)
EOP
)"
rc=$?
printf '%s\n' "$result"
if ((rc == 0)); then
    pass "every menu row and rule has the same visible width"
else
    fail "menu geometry: ${result##*PROBLEMS: }"
fi

# Content expectations.
if grep -q 'WireGuard' "$menu_out"; then pass "menu lists WireGuard"; else fail "menu is missing WireGuard"; fi
if grep -q 'OpenVPN' "$menu_out"; then pass "menu lists OpenVPN"; else fail "menu is missing OpenVPN"; fi
if grep -q 'Install ALL' "$menu_out"; then pass "menu lists Install ALL"; else fail "menu is missing Install ALL"; fi
if grep -q 'Status of everything' "$menu_out"; then pass "menu lists status"; else fail "menu is missing status"; fi
if grep -q 'Show all client configs' "$menu_out"; then pass "menu lists client configs"; else fail "menu is missing client configs"; fi
if grep -q 'Legacy tools' "$menu_out"; then pass "menu lists the legacy tools"; else fail "menu is missing the legacy section"; fi
if grep -qE 'L1\)' "$menu_out" && grep -qE 'L4\)' "$menu_out"; then
    pass "menu lists four legacy tools"
else
    fail "legacy tool entries are missing"
fi
if grep -qE 'q\) Quit' "$menu_out"; then pass "menu has Quit"; else fail "menu is missing Quit"; fi

# The menu must not depend on /etc/vpnbox existing: run from a fresh dir too.
fresh="$(sandbox)"
VPNBOX_TEST_ROOT=1 VPNBOX_TEST_OS=ubuntu:24.04 \
VPNBOX_ETC_DIR="${fresh}/etc" VPNBOX_STATE_DIR="${fresh}/state" \
    bash dist/vpnbox.sh </dev/null >"${SBX}/menu2.txt" 2>&1 || true
if diff -q "$menu_out" "${SBX}/menu2.txt" >/dev/null 2>&1; then
    pass "menu is identical across fresh etc/state directories"
else
    fail "menu output depends on leftover state"
    diff -u "$menu_out" "${SBX}/menu2.txt" >&2 || true
fi
rm -rf -- "${fresh:?}"

summary
