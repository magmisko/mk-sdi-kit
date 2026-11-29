#!/bin/bash
# The gate for the kit: ./scripts/verify.sh
# It runs the steps in order and stops at the first failure. On a Mac that has MK's build lock tool (mklock) it first takes the Mac-wide
# build lock and runs at the lowest priority; everywhere else it runs directly. MK_DECKLINK_KIT_NO_LOCK=1 skips the lock.
# The last line is "verify: OK", or "verify: FAILED (<step>)" with exit 1. The full output of each step is kept in .build/verify/.
# Steps: the SDK pin (44 files and their combined hash), the generated tables, the build of every product, the kit's own checks
# (DeckLinkKitCheck: every rule with a NEGATIVE CONTROL), the setup scripts for the shared store (scripts/test-setup-scripts.sh, no
# network and no real SDK), and "no SDK in version control".
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
SELF="$ROOT/scripts/verify.sh"
MKLOCK="$HOME/Library/Application Support/MK Locks/mklock"

if [ "${MK_DECKLINK_KIT_LOCK_HELD:-}" != "1" ] && [ "${MK_DECKLINK_KIT_NO_LOCK:-}" != "1" ] && [ -x "$MKLOCK" ]; then
    export MK_DECKLINK_KIT_LOCK_HELD=1
    exec "$MKLOCK" build "MK DeckLink Kit: verify" /usr/sbin/taskpolicy -b nice -n 19 "$SELF" "$@"
    echo "verify: FAILED (lock) - could not start mklock; nothing was run" >&2
    exit 1
fi

cd "$ROOT" || exit 1
LOG_DIR="$ROOT/.build/verify"
mkdir -p "$LOG_DIR" || exit 1

if ! source "$ROOT/scripts/toolchain-preflight.sh"; then
    echo "verify: FAILED (toolchain)"
    exit 1
fi
echo "verify: toolchain: $(swift --version 2>&1 | head -n 1); build system: $MK_SWIFT_BUILD_SYSTEM"

run_step() {
    local name=$1
    shift
    local log="$LOG_DIR/${name// /-}.log"
    echo "verify: $name: running"
    "$@" >"$log" 2>&1
    local status=$?
    local last warnings
    last="$(tail -n 1 "$log")"
    warnings="$(grep -c 'warning:' "$log" || true)"
    if [ "$status" -eq 0 ]; then
        echo "verify: $name: PASS - $last (warnings: $warnings)"
    else
        echo "verify: $name: FAIL (exit $status), full log: $log" >&2
        tail -n 40 "$log" >&2
        echo "verify: FAILED ($name)"
        exit 1
    fi
}

run_step check-decklink-sdk "$ROOT/scripts/check-decklink-sdk.sh"
run_step gen-decklink-tables /usr/bin/python3 -I "$ROOT/scripts/gen-decklink-tables.py" --check
run_step "swift build" swift build --build-system "$MK_SWIFT_BUILD_SYSTEM"
run_step DeckLinkKitCheck swift run --build-system "$MK_SWIFT_BUILD_SYSTEM" DeckLinkKitCheck
run_step test-setup-scripts "$ROOT/scripts/test-setup-scripts.sh"
run_step check-no-sdk-in-git "$ROOT/scripts/check-no-sdk-in-git.sh"

echo "verify: OK"
