#!/bin/bash
# Sourced by scripts/verify.sh before any Swift command; not meant to be run on its own.
# It pins every Swift build to SwiftPM's native build system (Swift 6.4 otherwise defaults to swiftbuild)
# and checks that the Apple toolchain answers. It exports no SDK path: xcrun resolves the active SDK, and a
# versioned SDK path (for example MacOSX27.0.sdk) is never pinned.
# On failure it prints one line and returns 1 (or exits 1 when run directly).

export MK_SWIFT_BUILD_SYSTEM=native

mk_wall_sdk_path="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)" || mk_wall_sdk_path=""
if [ -z "$mk_wall_sdk_path" ] || [ ! -d "$mk_wall_sdk_path" ]; then
    echo "toolchain preflight: FAIL - xcrun cannot show the macOS SDK path (xcrun --sdk macosx --show-sdk-path)." >&2
    echo "  Install Xcode and select it: sudo xcode-select -s /Applications/Xcode.app" >&2
    return 1 2>/dev/null || exit 1
fi
unset mk_wall_sdk_path

if ! swift --version >/dev/null 2>&1; then
    echo "toolchain preflight: FAIL - 'swift --version' does not run; swift is missing from PATH." >&2
    echo "  Install Xcode and select it: sudo xcode-select -s /Applications/Xcode.app" >&2
    return 1 2>/dev/null || exit 1
fi
