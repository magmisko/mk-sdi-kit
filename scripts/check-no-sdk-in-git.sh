#!/bin/bash
# Fails if git tracks any path under vendor/decklink-sdk/ (the SDK is licensed and must never be committed),
# or if git would not ignore that folder. Run by scripts/verify.sh.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
cd "$ROOT" || exit 1

if ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "check-no-sdk-in-git: FAILED - not a git repository: $ROOT"
    exit 1
fi

tracked="$(git ls-files -- vendor/decklink-sdk)"
if [ -n "$tracked" ]; then
    echo "check-no-sdk-in-git: FAILED - git tracks files under vendor/decklink-sdk/ (the SDK must not be committed):"
    printf '%s\n' "$tracked"
    exit 1
fi

if ! git check-ignore -q -- vendor/decklink-sdk/.probe; then
    echo "check-no-sdk-in-git: FAILED - vendor/decklink-sdk/ is not git-ignored (see .gitignore)"
    exit 1
fi

echo "check-no-sdk-in-git: OK (nothing under vendor/decklink-sdk/ is tracked, and the folder is git-ignored)"
