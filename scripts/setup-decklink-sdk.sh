#!/bin/bash
# Copies the pinned Blackmagic DeckLink SDK 16.0 headers and DeckLinkAPIDispatch.cpp from an installed SDK into
# vendor/decklink-sdk/ (git-ignored: the Blackmagic EULA does not allow redistribution), then runs
# scripts/check-decklink-sdk.sh on the copy.
# Usage: scripts/setup-decklink-sdk.sh <SDK root>
#    or: DECKLINK_SDK_ROOT=<SDK root> scripts/setup-decklink-sdk.sh
#   <SDK root> is the unpacked "Blackmagic DeckLink SDK 16.0" folder (download it from Blackmagic Design's developer page);
#   the files are read from <SDK root>/Mac/include. There is no default path: the argument wins over the environment variable.
# Every source file is checked against the pin before anything is copied, so a different SDK is never copied.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
SDK_ROOT="${1:-${DECKLINK_SDK_ROOT:-}}"
if [ -z "$SDK_ROOT" ]; then
    echo "setup-decklink-sdk: FAILED - no SDK root given" >&2
    echo "  usage: scripts/setup-decklink-sdk.sh <SDK root>   (or set DECKLINK_SDK_ROOT)" >&2
    echo "  <SDK root> is the unpacked 'Blackmagic DeckLink SDK 16.0' folder, the one that contains Mac/include" >&2
    exit 1
fi
SRC="$SDK_ROOT/Mac/include"
PIN="$ROOT/vendor/SDK-pin.json"
DEST="$ROOT/vendor/decklink-sdk"

# Same pin reader as scripts/check-decklink-sdk.sh: "VERSION<TAB>x", then "FILE<TAB>name<TAB>sha256" lines.
PIN_READER='
import json, re, sys
try:
    pin = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError) as error:
    sys.exit("vendor/SDK-pin.json cannot be read: " + str(error))
if not isinstance(pin, dict) or not isinstance(pin.get("version"), str) or not isinstance(pin.get("files"), dict) or not pin["files"]:
    sys.exit("vendor/SDK-pin.json needs a string version and a non-empty files object")
print("VERSION\t" + pin["version"])
for name in sorted(pin["files"]):
    sha = pin["files"][name]
    if not re.fullmatch(r"[A-Za-z0-9_]+\.(h|cpp)", name) or not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
        sys.exit("vendor/SDK-pin.json has an invalid entry: " + name)
    print("FILE\t" + name + "\t" + sha)
'

if ! pinned="$(/usr/bin/python3 -I -c "$PIN_READER" "$PIN")"; then
    echo "setup-decklink-sdk: FAILED - the pin is unusable (see the message above)" >&2
    exit 1
fi
if [ ! -d "$SRC" ]; then
    echo "setup-decklink-sdk: FAILED - no Mac/include folder in: $SDK_ROOT" >&2
    echo "  usage: scripts/setup-decklink-sdk.sh <SDK root>   (or set DECKLINK_SDK_ROOT)" >&2
    exit 1
fi

pairs="$(printf '%s\n' "$pinned" | awk -F '\t' '$1 == "FILE" { print $2 "\t" $3 }')"

bad=0
while IFS=$'\t' read -r name sha; do
    if [ ! -f "$SRC/$name" ]; then
        echo "setup-decklink-sdk: FAILED - not in the SDK: $SRC/$name" >&2
        bad=1
    elif [ "$(/usr/bin/shasum -a 256 "$SRC/$name" | awk '{ print $1 }')" != "$sha" ]; then
        echo "setup-decklink-sdk: FAILED - not the pinned SDK 16.0, changed: $name" >&2
        bad=1
    fi
done < <(printf '%s\n' "$pairs")
if [ "$bad" -ne 0 ]; then
    echo "setup-decklink-sdk: nothing was copied" >&2
    exit 1
fi

mkdir -p "$DEST" || exit 1
copied=0
while IFS=$'\t' read -r name sha; do
    if ! cp -f "$SRC/$name" "$DEST/$name"; then
        echo "setup-decklink-sdk: FAILED - cannot copy $name to vendor/decklink-sdk/" >&2
        exit 1
    fi
    copied=$((copied + 1))
done < <(printf '%s\n' "$pairs")
echo "setup-decklink-sdk: copied $copied files from $SRC"

exec "$ROOT/scripts/check-decklink-sdk.sh"
