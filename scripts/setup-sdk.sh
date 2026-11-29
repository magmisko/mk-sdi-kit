#!/bin/bash
# Puts the pinned Blackmagic DeckLink SDK files ONCE into the Mac-wide store that every app's scripts/setup-sdi-kit.sh reads:
#   ~/Library/Application Support/MK SDI Kit/SDK/<pin version>/Mac/include/      (the store is itself a minimal SDK root)
# Usage: scripts/setup-sdk.sh <SDK root> [<store SDK folder>]
#    or: DECKLINK_SDK_ROOT=<SDK root> scripts/setup-sdk.sh
#        scripts/setup-sdk.sh --check [<store SDK folder>]     verifies the store and changes nothing
#   <SDK root> is the unpacked "Blackmagic DeckLink SDK 16.0" download (the folder that contains Mac/include). It is needed only while
#   the store is empty: when the store already holds the pinned files, the script says so and copies nothing.
#   <store SDK folder> defaults to "$MK_SDI_KIT_STORE/SDK/<version from vendor/SDK-pin.json>", and MK_SDI_KIT_STORE defaults to
#   ~/Library/Application Support/MK SDI Kit.
# Every file is checked against vendor/SDK-pin.json before anything is copied. Only the pinned files are copied, into a temporary folder
# next to the destination that is moved into place when complete, and made read-only. A store that does not match the pin is never
# replaced: the script says so and leaves it for you to move to the Trash.
# The result line is "sdk: OK (<version>, <n> files, <folder>)", or "sdk: FAILED - <reason>" with exit 1.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
PIN="$ROOT/vendor/SDK-pin.json"
STORE="${MK_SDI_KIT_STORE:-$HOME/Library/Application Support/MK SDI Kit}"
case "$STORE" in /*) ;; *) STORE="$PWD/$STORE" ;; esac   # a relative store is made absolute here, so every path below means the same everywhere

CHECK=0
if [ "${1:-}" = "--check" ]; then
    CHECK=1
    shift
fi
case "${1:-}" in
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
esac

fail() {
    echo "sdk: FAILED - $1" >&2
    shift
    for line in "$@"; do printf '%s\n' "$line" | sed 's/^/  /' >&2; done
    exit 1
}

# The pin reader of scripts/check-decklink-sdk.sh: "VERSION<TAB>x", then "FILE<TAB>name<TAB>sha256" lines.
PIN_READER='
import json, re, sys
try:
    pin = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError) as error:
    sys.exit("vendor/SDK-pin.json cannot be read: " + str(error))
if not isinstance(pin, dict) or not isinstance(pin.get("version"), str) or not isinstance(pin.get("files"), dict) or not pin["files"]:
    sys.exit("vendor/SDK-pin.json needs a string version and a non-empty files object")
if not re.fullmatch(r"[0-9]+(\.[0-9]+)*", pin["version"]):
    sys.exit("vendor/SDK-pin.json has an invalid version: " + pin["version"])
print("VERSION\t" + pin["version"])
for name in sorted(pin["files"]):
    sha = pin["files"][name]
    if not re.fullmatch(r"[A-Za-z0-9_]+\.(h|cpp)", name) or not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
        sys.exit("vendor/SDK-pin.json has an invalid entry: " + name)
    print("FILE\t" + name + "\t" + sha)
'
pinned="$(/usr/bin/env python3 -I -c "$PIN_READER" "$PIN")" || fail "the pin is unusable (see the message above)"
VERSION="$(printf '%s\n' "$pinned" | awk -F '\t' '$1 == "VERSION" { print $2 }')"
PAIRS="$(printf '%s\n' "$pinned" | awk -F '\t' '$1 == "FILE" { print $2 "\t" $3 }')"
COUNT="$(printf '%s\n' "$PAIRS" | grep -c .)"

if [ "$CHECK" -eq 1 ]; then
    DEST="${1:-$STORE/SDK/$VERSION}"
    SDK_ROOT=""
else
    SDK_ROOT="${1:-${DECKLINK_SDK_ROOT:-}}"
    DEST="${2:-$STORE/SDK/$VERSION}"
fi

# Prints the problems of the folder $1 against the pin (nothing when it holds exactly the pinned files with their hashes).
problems_in() {
    local folder=$1 name sha path
    while IFS=$'\t' read -r name sha; do
        path="$folder/$name"
        if [ -L "$path" ] || [ ! -f "$path" ]; then
            echo "missing or not a plain file: $name"
        elif [ "$(/usr/bin/env shasum -a 256 "$path" | awk '{ print $1 }')" != "$sha" ]; then
            echo "not the pinned SDK $VERSION, changed: $name"
        fi
    done <<<"$PAIRS"
    for path in "$folder"/*; do
        [ -e "$path" ] || continue
        name="$(basename "$path")"
        # No pipe into grep -q: its early exit gives the writer SIGPIPE, which pipefail reports as a miss (2026-11-29).
        if ! grep -qxF -- "$name" <<<"$(awk -F '\t' '{ print $1 }' <<<"$PAIRS")"; then echo "not in the pin: $name"; fi
    done
}

# 1. The store already holds the pinned files: nothing to do.
if [ -d "$DEST" ]; then
    found="$(problems_in "$DEST/Mac/include")"
    if [ -z "$found" ]; then
        echo "sdk: OK ($VERSION, $COUNT files, $DEST)"
        exit 0
    fi
    fail "the SDK folder in the store does not match vendor/SDK-pin.json: $DEST" "$found" \
        "It is never replaced automatically. Move that folder to the Trash, then run this script again with the SDK root."
fi
if [ "$CHECK" -eq 1 ]; then
    fail "the Blackmagic DeckLink SDK $VERSION is not in the store: $DEST" "Run once: scripts/setup-sdk.sh <SDK root>"
fi

# 2. Copy from the download, after every pinned file was checked.
if [ -z "$SDK_ROOT" ]; then
    fail "no SDK root given, and the store has no SDK $VERSION yet" \
        "usage: scripts/setup-sdk.sh <SDK root>   (or set DECKLINK_SDK_ROOT)" \
        "<SDK root> is the unpacked 'Blackmagic DeckLink SDK $VERSION' download from Blackmagic Design's developer page, the folder that contains Mac/include"
fi
SRC="$SDK_ROOT/Mac/include"
[ -d "$SRC" ] || fail "no Mac/include folder in: $SDK_ROOT"
bad=""
while IFS=$'\t' read -r name sha; do
    if [ ! -f "$SRC/$name" ]; then
        bad="$bad"$'\n'"not in the SDK: $name"
    elif [ "$(/usr/bin/env shasum -a 256 "$SRC/$name" | awk '{ print $1 }')" != "$sha" ]; then
        bad="$bad"$'\n'"not the pinned SDK $VERSION, changed: $name"
    fi
done <<<"$PAIRS"
if [ -n "$bad" ]; then
    fail "the SDK at $SDK_ROOT is not the pinned SDK $VERSION; nothing was copied" "${bad#$'\n'}"
fi

PARENT="$(dirname "$DEST")"
mkdir -p "$PARENT" || fail "cannot create $PARENT"
# STAGE is only ever a folder this run made itself (mktemp); a variable of the caller's environment is never used or cleaned.
STAGE=""
cleanup() {
    if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then
        chmod -R u+w "$STAGE" 2>/dev/null
        rm -rf "$STAGE"
    fi
}
trap cleanup EXIT
STAGE="$(mktemp -d "$PARENT/.tmp-$(basename "$DEST").XXXXXX")" || fail "cannot create a temporary folder in $PARENT"
chmod 755 "$STAGE"
mkdir -p "$STAGE/Mac/include" || fail "cannot create $STAGE/Mac/include"
while IFS=$'\t' read -r name sha; do
    cp "$SRC/$name" "$STAGE/Mac/include/$name" || fail "cannot copy $name"
done <<<"$PAIRS"
found="$(problems_in "$STAGE/Mac/include")"
[ -z "$found" ] || fail "the copy does not match the pin" "$found"
chmod -R a-w "$STAGE" || fail "cannot make the copy read-only"
# An atomic rename that fails instead of moving our copy INTO a destination that appeared meanwhile (mv would nest it).
if /usr/bin/env python3 -I -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$STAGE" "$DEST" 2>/dev/null; then
    STAGE=""
elif [ -d "$DEST" ]; then
    # Another run finished first: our copy is discarded when this script ends; keep theirs if it is good.
    found="$(problems_in "$DEST/Mac/include")"
    [ -z "$found" ] || fail "another copy appeared in the store and does not match the pin: $DEST" "$found"
else
    fail "cannot move the copy into place: $DEST"
fi
echo "sdk: OK ($VERSION, $COUNT files, $DEST)"
