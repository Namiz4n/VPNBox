# shellcheck shell=bash
# tests/lib.sh -- shared helpers for the test suite.
#
# Every test file is a plain bash script run from the repository root.
# A failure exits non-zero; CI treats any non-zero exit as a failed job.
# A test that cannot run at all must print an ::warning:: line and exit 0
# -- it is then shown as "skipped", never as passed.

set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
cd "$ROOT" || exit 1

PASS=0
FAIL=0
SKIP=0

pass() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*" >&2; }
skip() {
    SKIP=$((SKIP + 1))
    printf '::warning title=skipped::%s\n' "$*"
    printf 'skip %s\n' "$*"
}

# warn_skip REASON -- a test that cannot run here. Visible, not fatal.
warn_skip() { skip "$*"; }

summary() {
    printf '\n%s: %d passed, %d failed, %d skipped\n' "${0##*/}" "$PASS" "$FAIL" "$SKIP"
    if ((FAIL > 0)); then
        exit 1
    fi
    exit 0
}

# assert_eq EXPECTED ACTUAL LABEL
assert_eq() {
    if [[ "$1" == "$2" ]]; then
        pass "${3:-equal}: '$1'"
    else
        fail "${3:-equal}: expected '$1', got '$2'"
    fi
}

# assert_true LABEL -- reads the exit status of the previous command.
assert_ok() {
    local label="$1"
    shift
    if "$@"; then
        pass "$label"
    else
        fail "$label"
    fi
}

assert_fail() {
    local label="$1"
    shift
    if "$@"; then
        fail "$label (expected failure, got success)"
    else
        pass "$label"
    fi
}

# assert_contains NEEDLE FILE LABEL
assert_contains() {
    local needle="$1" file="$2" label="${3:-$2 contains $1}"
    if grep -qF -- "$needle" "$file"; then
        pass "$label"
    else
        fail "$label (missing: $needle)"
    fi
}

assert_lacks() {
    local needle="$1" file="$2" label="${3:-$2 does not contain $1}"
    if grep -qF -- "$needle" "$file"; then
        fail "$label (found: $needle)"
    else
        pass "$label"
    fi
}

has() { command -v "$1" >/dev/null 2>&1; }

# sandbox -- a scratch etc/state pair exported for one module run.
# Prints the root of the sandbox. Caller removes it.
# The template stays inside mktemp's writable area; callers that hand the
# path to a tool which checks directory permissions (wg-quick) use
# sandbox_private instead.
sandbox() {
    local d
    d="$(mktemp -d "${TMPDIR:-/tmp}/vpnbox-test.XXXXXX")"
    printf '%s' "$d"
}

# sandbox_private -- like sandbox, but created directly under a 0700
# temporary directory (so every ancestor is private too).
sandbox_private() {
    local base d
    base="$(mktemp -d "${TMPDIR:-/tmp}/vpnbox-private.XXXXXX")"
    chmod 700 "$base"
    d="${base}/run"
    mkdir -p "$d"
    chmod 700 "$d"
    printf '%s' "${base}"
}

# run_bundle BUNDLE ARGS... -- execute a dist bundle against the sandbox,
# with the test hooks set so nothing touches the real system.
run_bundle() {
    local bundle="$1"
    shift
    VPNBOX_TEST_ROOT=1 \
    VPNBOX_TEST_OS="${VPNBOX_TEST_OS:-ubuntu:24.04}" \
    VPNBOX_ETC_DIR="${SBX}/etc" \
    VPNBOX_STATE_DIR="${SBX}/state" \
        bash "$bundle" "$@"
}

# source_bundle BUNDLE -- load a generated bundle without running the
# dispatcher, so tests can call the generator functions directly.
source_bundle() {
    # shellcheck source=/dev/null
    VPNBOX_TEST_NO_DISPATCH=1 . "$1"
}
