#!/bin/bash
# tests/60-rollback.sh -- backup / rollback and the failure trap.
#
# The pieces the guided installs rely on when something goes wrong: a
# pristine backup is taken once, timestamped backups afterwards, and the
# rollback restores the exact file (or removes what did not exist before).
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

SBX="$(sandbox)"
trap 'rm -rf -- "${SBX:?}"' EXIT
export VPNBOX_ETC_DIR="${SBX}/etc" VPNBOX_STATE_DIR="${SBX}/state"
source_bundle dist/vpnbox.sh

target="${SBX}/conf/thing.conf"
mkdir -p "${SBX}/conf"
printf 'original\n' >"$target"

# --- pristine + timestamped backups ---------------------------------------
p1="$(pristine_backup "$target")"
if [[ -f "$p1" ]] && grep -qx 'original' "$p1"; then
    pass "pristine_backup copies the file"
else
    fail "pristine_backup did not produce a copy"
fi
if [[ "$p1" == *pristine* ]]; then
    pass "pristine backup is named as such (${p1##*/})"
else
    fail "pristine backup name: ${p1##*/}"
fi
printf 'second\n' >"$target"
b2="$(backup_file "$target")"
if [[ -f "$b2" ]] && grep -qx 'second' "$b2"; then
    pass "backup_file copies the current contents"
else
    fail "backup_file failed"
fi
if [[ "$b2" != "$p1" ]]; then
    pass "timestamped backup is a distinct file"
else
    fail "timestamped backup overwrote the pristine one"
fi

# --- rollback restores the exact path -------------------------------------
# remember_file snapshots the current contents ("second" by now); rollback
# has to bring exactly those back.
remember_file "$target" >/dev/null
printf 'broken\n' >"$target"
rollback >/dev/null 2>&1
assert_eq "second" "$(cat "$target")" "rollback restored the remembered contents"

# --- a file that did not exist is removed --------------------------------
created="${SBX}/conf/new.conf"
remember_absent "$created"
printf 'new\n' >"$created"
rollback >/dev/null 2>&1
if [[ -e "$created" ]]; then
    fail "rollback left a file that did not exist before"
else
    pass "rollback removed a file it created"
fi

# --- rollback never fails under set -e -----------------------------------
if ( set -euo pipefail; source_bundle dist/vpnbox.sh 2>/dev/null; exit 0 ) >/dev/null 2>&1; then
    pass "sourcing the bundle under set -e is safe"
else
    fail "sourcing the bundle aborts under set -e"
fi

# --- the failure trap rolls back -----------------------------------------
# A tiny script installs the trap, records a change, then dies.
cat >"${SBX}/failing.sh" <<'EOS'
# shellcheck shell=bash
VPNBOX_TEST_NO_DISPATCH=1 . "$1"
target="$2"
printf 'pre-existing\n' >"$target"
remember_file "$target" >/dev/null
on_failure my_rollback
my_rollback() { rollback; }
printf 'half-written\n' >"$target"
false
EOS
printf 'pre-existing\n' >"${SBX}/conf/trapped.conf"
if bash "${SBX}/failing.sh" "${ROOT}/dist/vpnbox.sh" "${SBX}/conf/trapped.conf" >"${SBX}/trap.out" 2>&1; then
    fail "the trap script was expected to exit non-zero"
else
    pass "failure exits non-zero"
fi
assert_eq "pre-existing" "$(cat "${SBX}/conf/trapped.conf")" \
    "the EXIT trap rolled the file back"
if grep -q 'rolling back' "${SBX}/trap.out"; then
    pass "the trap says it is rolling back"
else
    fail "the trap stayed silent"
fi

# --- safe_rm_rf guards -----------------------------------------------------
# safe_rm_rf refuses by calling die (exit 1), so each case runs in a
# child shell: an exit here would end the test.
# The child shell sources the bundle without running its dispatcher, then
# calls the guard; die() ends only that child.
# shellcheck disable=SC2329  # called through assert_fail
guard_case() {
    local arg="$1" prefix="$2"
    bash -c "VPNBOX_TEST_NO_DISPATCH=1 . \"${ROOT}/dist/vpnbox.sh\"; safe_rm_rf \"$arg\" \"$prefix\""
}
assert_fail "safe_rm_rf refuses /"              guard_case "/" "/etc"
assert_fail "safe_rm_rf refuses an empty path"  guard_case "" "/etc"
assert_fail "safe_rm_rf refuses a relative path" guard_case "etc/vpnbox" "/etc"
assert_fail "safe_rm_rf refuses a foreign prefix" guard_case "/etc/other" "/etc/vpnbox"
mkdir -p "${SBX}/tree/sub"
assert_ok  "safe_rm_rf removes a guarded tree" safe_rm_rf "${SBX}/tree" "$SBX"
if [[ -e "${SBX}/tree" ]]; then fail "guarded tree survived"; else pass "guarded tree removed"; fi

summary
