#!/bin/bash
# Verifies vendor/decklink-sdk/ against vendor/SDK-pin.json. Every pinned file must be present as a regular
# file with its pinned SHA-256, and no other .h or .cpp file may be there. Prints
# "decklink-sdk: OK (<version>, <n> files)", or each problem on its own line and exits 1.
# Run by scripts/verify.sh and, after copying, by scripts/setup-decklink-sdk.sh.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
PIN="$ROOT/vendor/SDK-pin.json"
DEST="$ROOT/vendor/decklink-sdk"
problems=0

problem() {
    echo "decklink-sdk: $1"
    problems=$((problems + 1))
}

# Reads the pin with python3 in isolated mode. Prints "VERSION<TAB>x" and one "FILE<TAB>name<TAB>sha256" per file.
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
    echo "decklink-sdk: FAILED - the pin is unusable (see the message above)"
    exit 1
fi

version="$(printf '%s\n' "$pinned" | awk -F '\t' '$1 == "VERSION" { print $2 }')"
names="$(printf '%s\n' "$pinned" | awk -F '\t' '$1 == "FILE" { print $2 }')"
count="$(printf '%s\n' "$names" | grep -c .)"

if [ ! -d "$DEST" ]; then
    problem "vendor/decklink-sdk/ is missing; run scripts/setup-decklink-sdk.sh"
else
    while IFS=$'\t' read -r name sha; do
        path="$DEST/$name"
        if [ -L "$path" ]; then
            problem "not a plain copy (symbolic link): $name"
        elif [ ! -e "$path" ]; then
            problem "missing: $name"
        elif [ ! -f "$path" ]; then
            problem "not a regular file: $name"
        else
            actual="$(/usr/bin/shasum -a 256 "$path" | awk '{ print $1 }')"
            if [ "$actual" != "$sha" ]; then
                problem "changed: $name (sha256 $actual, pinned $sha)"
            fi
        fi
    done < <(printf '%s\n' "$pinned" | awk -F '\t' '$1 == "FILE" { print $2 "\t" $3 }')

    shopt -s nullglob
    for path in "$DEST"/*.h "$DEST"/*.cpp; do
        name="$(basename "$path")"
        # A herestring, not a pipe: grep -q exits at its first match, and under pipefail the writer's SIGPIPE (141) would read as
        # "not in the pin" (a false "unexpected file", 2026-11-29).
        if ! grep -qxF -- "$name" <<<"$names"; then
            problem "unexpected file not in the pin: $name (remove it)"
        fi
    done
    shopt -u nullglob
fi

# The combined hash (the apps that use the kit pin the same one): sha256 of `shasum -a 256` over the pinned files in name order.
combined_pin="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("combinedSha256", ""))' "$PIN")"
if [ -n "$combined_pin" ] && [ "$problems" -eq 0 ]; then
    combined_now="$(cd "$DEST" && printf '%s\n' "$names" | LC_ALL=C sort | xargs /usr/bin/shasum -a 256 | /usr/bin/shasum -a 256 | awk '{ print $1 }')"
    if [ "$combined_now" != "$combined_pin" ]; then
        problem "the combined hash of the $count files is $combined_now, pinned $combined_pin"
    fi
fi

if [ "$problems" -eq 0 ]; then
    echo "decklink-sdk: OK ($version, $count files, combined ${combined_pin:0:8}…)"
    exit 0
fi
echo "decklink-sdk: FAILED ($problems problem(s))"
exit 1
