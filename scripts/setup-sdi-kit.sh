#!/bin/bash
# MK SDI Kit for an app. Copy this file into the app as scripts/setup-sdi-kit.sh, UNCHANGED: it is the same bytes in every app.
# Usage (from any folder): scripts/setup-sdi-kit.sh [--check]
#   The app (the folder above scripts/) names the kit's tag in SDI_KIT_VERSION, for example v0.2.0, and git-ignores /vendor/mk-sdi-kit
#   (no trailing slash: git does not treat a link as a folder). Package.swift uses .package(path: "vendor/mk-sdi-kit").
#   Each tag lives once per Mac, read-only: "$MK_SDI_KIT_STORE/kit/<tag>/" is a clean clone of the kit on that tag with the pinned SDK
#   copied in from "$MK_SDI_KIT_STORE/SDK/<version>/". MK_SDI_KIT_STORE defaults to ~/Library/Application Support/MK SDI Kit.
#   Without --check: clones the tag if the store lacks it, copies the SDK into it, makes it read-only, verifies it and points the app's
#   vendor/mk-sdi-kit at it. With --check: changes nothing and only verifies (for build and verify scripts).
#   Verified every time: the clone's HEAD is the tag, its tree is clean and read-only, the SDK copy matches the kit's
#   vendor/SDK-pin.json, and vendor/mk-sdi-kit is a git-ignored link to the store's kit.
#   The SDK is never downloaded: Blackmagic's licence wants each developer to download it. When the store has none, the script says how
#   to put it there once (the kit's scripts/setup-sdk.sh <SDK root>).
#   A real folder at vendor/mk-sdi-kit and a store kit that is not at its tag are never replaced or moved; the script says so and stops.
# The result line is "sdi-kit: OK (<tag>, <kit folder>)", or "sdi-kit: FAILED - <reason>" with exit 1.
# MK_SDI_KIT_REPO overrides the repository (default https://github.com/magmisko/mk-sdi-kit.git), for tests and forks.
set -uo pipefail

APP="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
STORE="${MK_SDI_KIT_STORE:-$HOME/Library/Application Support/MK SDI Kit}"
case "$STORE" in /*) ;; *) STORE="$PWD/$STORE" ;; esac   # the app's link must not depend on the folder the script runs in
REPO="${MK_SDI_KIT_REPO:-https://github.com/magmisko/mk-sdi-kit.git}"
LINK="$APP/vendor/mk-sdi-kit"

CHECK=0
case "${1:-}" in
    "") ;;
    --check) CHECK=1 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "sdi-kit: FAILED - unknown argument: $1 (only --check)" >&2; exit 1 ;;
esac

fail() {
    echo "sdi-kit: FAILED - $1" >&2
    shift
    for line in "$@"; do printf '%s\n' "$line" | sed 's/^/  /' >&2; done
    exit 1
}

# ---- The tag -------------------------------------------------------------------------------------------------------------------------
[ -f "$APP/SDI_KIT_VERSION" ] || fail "no SDI_KIT_VERSION in $APP" "Write the kit's tag into it, for example: echo v0.2.0 > SDI_KIT_VERSION"
TAG="$(tr -d ' \t\r\n' <"$APP/SDI_KIT_VERSION")"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "SDI_KIT_VERSION must hold one tag like v0.2.0, not '$TAG'"
KIT="$STORE/kit/$TAG"

# ---- One run at a time per tag, across apps (shlock clears a lock whose process is gone) ------------------------------------------------
# CLONE_DIR is only ever a folder this run made itself (mktemp); a variable of the caller's environment is never used or cleaned.
LOCK=""
CLONE_DIR=""
KIT_WRITABLE=0
cleanup() {
    [ -n "$LOCK" ] && rm -f "$LOCK"
    if [ -n "$CLONE_DIR" ] && [ -d "$CLONE_DIR" ]; then
        chmod -R u+w "$CLONE_DIR" 2>/dev/null
        rm -rf "$CLONE_DIR"
    fi
    # Whatever went wrong after the kit was made writable for the SDK repair, it is read-only again when this script ends.
    if [ "$KIT_WRITABLE" -eq 1 ]; then chmod -R a-w "$KIT" 2>/dev/null; fi
}
trap cleanup EXIT
if [ "$CHECK" -eq 0 ]; then
    mkdir -p "$STORE/kit" || fail "cannot create the store: $STORE/kit"
    if command -v shlock >/dev/null 2>&1; then
        waited=0
        until shlock -f "$STORE/kit/.lock-$TAG" -p $$; do
            [ "$waited" -lt 300 ] || fail "another setup of $TAG has held $STORE/kit/.lock-$TAG for 5 minutes"
            sleep 1
            waited=$((waited + 1))
        done
        LOCK="$STORE/kit/.lock-$TAG"
    fi
fi

# ---- 1. The clone of the tag ---------------------------------------------------------------------------------------------------------
if [ ! -d "$KIT" ]; then
    [ "$CHECK" -eq 0 ] || fail "the kit $TAG is not in the store: $KIT" "Run scripts/setup-sdi-kit.sh (without --check) once."
    mkdir -p "$STORE/kit" || fail "cannot create the store: $STORE/kit"
    CLONE_DIR="$(mktemp -d "$STORE/kit/.clone-$TAG.XXXXXX")" || fail "cannot create a temporary folder in $STORE/kit"
    chmod 755 "$CLONE_DIR"
    if ! git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$TAG" "$REPO" "$CLONE_DIR" >/dev/null 2>&1; then
        fail "cannot clone $TAG from $REPO" "Is the tag right, and is the network up? Nothing was left in the store."
    fi
    # An atomic rename that fails instead of moving the clone INTO a kit that appeared meanwhile (mv would nest it).
    if /usr/bin/env python3 -I -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$CLONE_DIR" "$KIT" 2>/dev/null; then
        CLONE_DIR=""
    elif [ -d "$KIT" ]; then
        :   # another run finished first: our clone is discarded when this script ends, and theirs is verified below
    else
        fail "cannot move the clone into place: $KIT"
    fi
fi

# ---- 2. HEAD is the tag (never moved: a kit off its tag may hold someone's work) ------------------------------------------------------
[ -d "$KIT/.git" ] || fail "the store's kit is not a git clone: $KIT" "Move that folder to the Trash and run this script again."
head="$(git -C "$KIT" rev-parse --verify --quiet HEAD 2>/dev/null)"
tagged="$(git -C "$KIT" rev-parse --verify --quiet "refs/tags/$TAG^{commit}" 2>/dev/null)"
if [ -z "$tagged" ] || [ "$head" != "$tagged" ]; then
    fail "the store's kit is not at the tag $TAG: $KIT (HEAD ${head:-none}, tag ${tagged:-missing})" \
        "Nobody should work in the store. Move that folder to the Trash and run this script again."
fi

# ---- 3. The tree is clean, before any script of the kit runs (vendor/decklink-sdk is git-ignored, so the SDK does not matter here) -------
dirty="$(git -C "$KIT" --no-optional-locks status --porcelain --untracked-files=all 2>&1)" || fail "git cannot read the store's kit" "$dirty"
if [ -n "$dirty" ]; then
    fail "the store's kit is not clean: $KIT" "$dirty" "Nobody should work in the store. Move that folder to the Trash and run this script again."
fi

# ---- 4. The SDK inside the kit, from the store ---------------------------------------------------------------------------------------
if ! sdk_report="$("$KIT/scripts/check-decklink-sdk.sh" 2>&1)"; then
    [ "$CHECK" -eq 0 ] || fail "the SDK in the store's kit is missing or differs from its vendor/SDK-pin.json" "$sdk_report" \
        "Run scripts/setup-sdi-kit.sh (without --check) to copy it again from the store."
    version="$(/usr/bin/env python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["version"])' \
        "$KIT/vendor/SDK-pin.json" 2>/dev/null)" || fail "cannot read the SDK version from $KIT/vendor/SDK-pin.json"
    SDK="$STORE/SDK/$version"
    if [ ! -d "$SDK/Mac/include" ]; then
        fail "the Blackmagic DeckLink SDK $version is not in the store yet: $SDK" \
            "Download 'Blackmagic DeckLink SDK $version' from Blackmagic Design's developer page, unpack it, and run once:" \
            "\"$KIT/scripts/setup-sdk.sh\" \"<the unpacked SDK folder>\"" \
            "Then run scripts/setup-sdi-kit.sh again."
    fi
    # The store's SDK must be good before anything of the kit's SDK is removed (the kit's setup-sdk.sh exists from v0.2.0).
    if [ -f "$KIT/scripts/setup-sdk.sh" ]; then
        store_report="$("$KIT/scripts/setup-sdk.sh" --check "$SDK" 2>&1)" \
            || fail "the SDK in the store is not the pinned SDK; the kit's SDK copy was left as it is" "$store_report"
    fi
    chmod -R u+w "$KIT" || fail "cannot make the store's kit writable for the SDK copy"
    KIT_WRITABLE=1
    rm -rf "$KIT/vendor/decklink-sdk"   # git-ignored; only the pinned copy belongs there, and it comes again from the store
    copy_report="$("$KIT/scripts/setup-decklink-sdk.sh" "$SDK" 2>&1)" || fail "copying the SDK from the store into the kit failed" "$copy_report"
fi

# ---- 5. Read-only, and the SDK checked once more -------------------------------------------------------------------------------------
if [ -n "$(find "$KIT" -perm -u+w -print -quit)" ]; then
    [ "$CHECK" -eq 0 ] || fail "the store's kit is not read-only: $KIT" "Run scripts/setup-sdi-kit.sh (without --check)."
    chmod -R a-w "$KIT" || fail "cannot make the store's kit read-only"
fi
KIT_WRITABLE=0
sdk_report="$("$KIT/scripts/check-decklink-sdk.sh" 2>&1)" || fail "the SDK in the store's kit differs from its vendor/SDK-pin.json" "$sdk_report"

# ---- 6. The app's link ---------------------------------------------------------------------------------------------------------------
if [ -L "$LINK" ]; then
    target="$(readlink "$LINK")"
    if [ "$target" != "$KIT" ]; then
        [ "$CHECK" -eq 0 ] || fail "vendor/mk-sdi-kit points to $target, not to $KIT" "Run scripts/setup-sdi-kit.sh (without --check)."
        ln -sfn "$KIT" "$LINK" || fail "cannot point vendor/mk-sdi-kit at $KIT"
    fi
elif [ -e "$LINK" ]; then
    fail "vendor/mk-sdi-kit is not a link but a real folder or file: $LINK" \
        "It is never replaced automatically. Move it away (it may hold work), then run this script again."
else
    [ "$CHECK" -eq 0 ] || fail "vendor/mk-sdi-kit is missing" "Run scripts/setup-sdi-kit.sh (without --check)."
    mkdir -p "$APP/vendor" || fail "cannot create $APP/vendor"
    ln -s "$KIT" "$LINK" || fail "cannot create the link vendor/mk-sdi-kit"
fi
if git -C "$APP" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [ -n "$(git -C "$APP" ls-files -- vendor/mk-sdi-kit)" ]; then
        fail "git tracks vendor/mk-sdi-kit in the app" "Remove it from the index: git rm --cached vendor/mk-sdi-kit"
    fi
    if ! git -C "$APP" check-ignore -q -- vendor/mk-sdi-kit; then
        fail "git does not ignore vendor/mk-sdi-kit in the app" "Add this line to the app's .gitignore: /vendor/mk-sdi-kit (no trailing slash)"
    fi
fi

echo "sdi-kit: OK ($TAG, $KIT)"
