#!/bin/bash
# Tests scripts/setup-sdk.sh and scripts/setup-sdi-kit.sh without the network, the real SDK or the real store: a throw-away kit repository
# (the kit's own scripts from this checkout, a two-file fake pin), a fake SDK download, a store and an app, all in one temporary folder
# that is removed at the end. Run by scripts/verify.sh and by the hygiene workflow. Prints "test-setup-scripts: OK (<n> cases)", or each
# failed case and "test-setup-scripts: FAILED (<n> of <m>)" with exit 1.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mk-sdi-kit-setup-test.XXXXXX")" || exit 1
cleanup() {
    chmod -R u+w "$WORK" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

cases=0
failures=0
pass() { cases=$((cases + 1)); echo "  ok    $1"; }
fail() { cases=$((cases + 1)); failures=$((failures + 1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }

# A command that must succeed and print `expect` in its last line.
expect_ok() {
    local name=$1 expect=$2 out status
    shift 2
    out="$("$@" 2>&1)"
    status=$?
    # Herestrings, not pipes into grep -q (its early exit + pipefail would read SIGPIPE as a miss).
    if [ "$status" -eq 0 ] && grep -qF -- "$expect" <<<"$(tail -n 1 <<<"$out")"; then pass "$name"; else fail "$name (exit $status)" "$out"; fi
}

# A command that must fail and say `expect` somewhere in its output.
expect_fail() {
    local name=$1 expect=$2 out status
    shift 2
    out="$("$@" 2>&1)"
    status=$?
    if [ "$status" -ne 0 ] && grep -qF -- "$expect" <<<"$out"; then pass "$name"; else fail "$name (exit $status)" "$out"; fi
}

sha() { /usr/bin/env shasum -a 256 "$1" | awk '{ print $1 }'; }
git_quiet() { git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main -c advice.detachedHead=false "$@" >/dev/null 2>&1; }

# ---- The fake SDK download: Mac/include with the two pinned files and one file the pin does not name ------------------------------
DOWNLOAD="$WORK/Blackmagic DeckLink SDK 16.0"
mkdir -p "$DOWNLOAD/Mac/include"
printf '/* fake API header for the setup test */\n' >"$DOWNLOAD/Mac/include/DeckLinkAPI.h"
printf '/* fake dispatch for the setup test */\n' >"$DOWNLOAD/Mac/include/DeckLinkAPIDispatch.cpp"
printf '/* not pinned */\n' >"$DOWNLOAD/Mac/include/DeckLinkAPIExtra.h"
combined="$(cd "$DOWNLOAD/Mac/include" && printf '%s\n' DeckLinkAPI.h DeckLinkAPIDispatch.cpp | LC_ALL=C sort \
    | xargs shasum -a 256 | shasum -a 256 | awk '{ print $1 }')"

# ---- The kit repository: this checkout's scripts, the fake pin, tagged v9.9.9 (and a later commit that is not the tag) ------------
KITREPO="$WORK/kit-repo"
mkdir -p "$KITREPO/scripts" "$KITREPO/vendor"
for script in setup-sdk.sh setup-sdi-kit.sh setup-decklink-sdk.sh check-decklink-sdk.sh; do
    if [ ! -f "$ROOT/scripts/$script" ]; then
        echo "test-setup-scripts: FAILED - scripts/$script is missing"
        exit 1
    fi
    cp -p "$ROOT/scripts/$script" "$KITREPO/scripts/$script"
done
cat >"$KITREPO/vendor/SDK-pin.json" <<JSON
{
  "sdk": "Blackmagic DeckLink SDK",
  "version": "16.0",
  "files": {
    "DeckLinkAPI.h": "$(sha "$DOWNLOAD/Mac/include/DeckLinkAPI.h")",
    "DeckLinkAPIDispatch.cpp": "$(sha "$DOWNLOAD/Mac/include/DeckLinkAPIDispatch.cpp")"
  },
  "combinedSha256": "$combined"
}
JSON
printf '/vendor/decklink-sdk/\n' >"$KITREPO/.gitignore"
git_quiet -C "$KITREPO" init
git_quiet -C "$KITREPO" add -A
git_quiet -C "$KITREPO" commit -m "kit v9.9.9"
git_quiet -C "$KITREPO" tag -a v9.9.9 -m "v9.9.9"
printf 'later\n' >"$KITREPO/LATER"
git_quiet -C "$KITREPO" add -A
git_quiet -C "$KITREPO" commit -m "after the tag"

STORE="$WORK/store"
export MK_SDI_KIT_STORE="$STORE"
export MK_SDI_KIT_REPO="file://$KITREPO"
SETUP_SDK="$KITREPO/scripts/setup-sdk.sh"

# ---- An app: SDI_KIT_VERSION, the script (the same bytes as the kit's), /vendor/mk-sdi-kit ignored -------------------------------
make_app() {
    local app=$1
    mkdir -p "$app/scripts"
    cp -p "$ROOT/scripts/setup-sdi-kit.sh" "$app/scripts/setup-sdi-kit.sh"
    printf 'v9.9.9\n' >"$app/SDI_KIT_VERSION"
    printf '/vendor/mk-sdi-kit\n' >"$app/.gitignore"
    git_quiet -C "$app" init
}
APP="$WORK/My App"
make_app "$APP"
SETUP="$APP/scripts/setup-sdi-kit.sh"
KIT="$STORE/kit/v9.9.9"

echo "== setup-sdk.sh"
expect_fail "--check before the SDK is in the store fails" "not in the store" "$SETUP_SDK" --check
mkdir -p "$WORK/bad/Mac/include"
cp "$DOWNLOAD/Mac/include/"* "$WORK/bad/Mac/include/"
printf 'changed\n' >>"$WORK/bad/Mac/include/DeckLinkAPI.h"
expect_fail "a download that differs from the pin is refused" "not the pinned SDK" "$SETUP_SDK" "$WORK/bad"
if [ ! -e "$STORE/SDK/16.0" ]; then pass "a refused download copies nothing"; else fail "a refused download copies nothing"; fi
expect_fail "no SDK root given and none in the store" "no SDK root given" env -u DECKLINK_SDK_ROOT "$SETUP_SDK"
expect_ok "the pinned files are copied into the store (default path from the pin's version)" "sdk: OK (16.0, 2 files" "$SETUP_SDK" "$DOWNLOAD"
if [ -f "$STORE/SDK/16.0/Mac/include/DeckLinkAPI.h" ] && [ ! -e "$STORE/SDK/16.0/Mac/include/DeckLinkAPIExtra.h" ]; then
    pass "only the pinned files are in the store"
else
    fail "only the pinned files are in the store" "$(ls -la "$STORE/SDK/16.0/Mac/include" 2>&1)"
fi
if [ -z "$(find "$STORE/SDK/16.0" -perm -u+w -print -quit)" ]; then pass "the SDK in the store is read-only"; else fail "the SDK in the store is read-only"; fi
expect_ok "a second run finds the store complete and needs no download" "sdk: OK (16.0, 2 files" env -u DECKLINK_SDK_ROOT "$SETUP_SDK"
expect_ok "--check accepts the store" "sdk: OK (16.0, 2 files" "$SETUP_SDK" --check
if [ -z "$(find "$STORE/SDK" -name '.tmp-*' -print -quit)" ]; then pass "no temporary folder is left in the store"; else fail "no temporary folder is left in the store"; fi

echo "== setup-sdi-kit.sh"
if cmp -s "$ROOT/scripts/setup-sdi-kit.sh" "$SETUP"; then pass "the app's copy is the kit's script, byte for byte"; else fail "the app's copy is the kit's script, byte for byte"; fi
expect_fail "--check before the kit is in the store fails and creates nothing" "not in the store" "$SETUP" --check
if [ ! -e "$KIT" ] && [ ! -e "$APP/vendor/mk-sdi-kit" ]; then pass "--check created nothing"; else fail "--check created nothing"; fi
expect_ok "setup clones the tag, copies the SDK, links vendor/mk-sdi-kit" "sdi-kit: OK (v9.9.9, $KIT)" "$SETUP"
if [ -L "$APP/vendor/mk-sdi-kit" ] && [ "$(readlink "$APP/vendor/mk-sdi-kit")" = "$KIT" ]; then
    pass "vendor/mk-sdi-kit is a link to the store's kit"
else
    fail "vendor/mk-sdi-kit is a link to the store's kit" "$(ls -la "$APP/vendor" 2>&1)"
fi
if [ "$(git -C "$KIT" rev-parse HEAD 2>/dev/null)" = "$(git -C "$KITREPO" rev-parse 'v9.9.9^{commit}')" ]; then
    pass "the store's kit is at the tag, not at the newer commit"
else
    fail "the store's kit is at the tag, not at the newer commit"
fi
if [ -f "$KIT/vendor/decklink-sdk/DeckLinkAPI.h" ]; then pass "the SDK was copied into the kit"; else fail "the SDK was copied into the kit"; fi
if [ -z "$(find "$KIT" -perm -u+w -print -quit)" ]; then pass "the store's kit is read-only"; else fail "the store's kit is read-only"; fi
if [ -z "$(git -C "$APP" status --porcelain 2>/dev/null | grep 'vendor')" ]; then pass "git ignores the link in the app"; else fail "git ignores the link in the app"; fi
marker="$(ls -id "$KIT" | awk '{ print $1 }')"
expect_ok "a second run is quiet and changes nothing" "sdi-kit: OK (v9.9.9" "$SETUP"
if [ "$(ls -id "$KIT" | awk '{ print $1 }')" = "$marker" ]; then pass "the second run did not clone again"; else fail "the second run did not clone again"; fi
expect_ok "--check accepts a complete setup" "sdi-kit: OK (v9.9.9, $KIT)" "$SETUP" --check
expect_ok "the script works from any current folder" "sdi-kit: OK (v9.9.9" bash -c 'cd / && "$0" --check' "$SETUP"

APP2="$WORK/Second App"
make_app "$APP2"
expect_ok "a second app on the same tag shares the store's kit" "sdi-kit: OK (v9.9.9, $KIT)" "$APP2/scripts/setup-sdi-kit.sh"

echo "== setup-sdi-kit.sh refuses what is wrong"
chmod u+w "$KIT"
printf 'edited\n' >"$KIT/EDITED"
chmod a-w "$KIT/EDITED" "$KIT"
expect_fail "--check refuses a kit with a change in its tree" "not clean" "$SETUP" --check
chmod u+w "$KIT"; rm -f "$KIT/EDITED"; chmod u-w "$KIT"

chmod -R u+w "$KIT/vendor/decklink-sdk"
printf 'changed\n' >>"$KIT/vendor/decklink-sdk/DeckLinkAPI.h"
expect_fail "--check refuses a kit whose SDK copy differs from the pin" "SDK" "$SETUP" --check
expect_ok "setup repairs the SDK copy from the store" "sdi-kit: OK (v9.9.9" "$SETUP"
expect_ok "--check accepts the repaired kit" "sdi-kit: OK (v9.9.9" "$SETUP" --check

chmod -R u+w "$KIT"
git_quiet -C "$KIT" fetch --quiet "$KITREPO" main
git_quiet -C "$KIT" checkout --quiet FETCH_HEAD
chmod -R a-w "$KIT"
expect_fail "a kit that is not at its tag is refused" "not at the tag" "$SETUP" --check
expect_fail "setup does not move a kit that is not at its tag" "not at the tag" "$SETUP"
chmod -R u+w "$KIT"
git_quiet -C "$KIT" checkout --quiet v9.9.9
chmod -R a-w "$KIT"
expect_ok "back at the tag, the kit is accepted again" "sdi-kit: OK (v9.9.9" "$SETUP" --check

chmod u+w "$KIT"
expect_fail "--check refuses a kit that is writable" "read-only" "$SETUP" --check
expect_ok "setup makes the kit read-only again" "sdi-kit: OK (v9.9.9" "$SETUP"

ln -sfn "$WORK" "$APP/vendor/mk-sdi-kit"
expect_fail "--check refuses a link that points elsewhere" "points to" "$SETUP" --check
expect_ok "setup points the link at the store's kit again" "sdi-kit: OK (v9.9.9" "$SETUP"

rm "$APP/vendor/mk-sdi-kit"
mkdir -p "$APP/vendor/mk-sdi-kit"
printf 'mine\n' >"$APP/vendor/mk-sdi-kit/KEEP"
expect_fail "a real folder at vendor/mk-sdi-kit is never replaced" "not a link" "$SETUP"
if [ -f "$APP/vendor/mk-sdi-kit/KEEP" ]; then pass "the folder and its file are still there"; else fail "the folder and its file are still there"; fi
rm -rf "$APP/vendor/mk-sdi-kit"
expect_ok "with the folder gone, setup links again" "sdi-kit: OK (v9.9.9" "$SETUP"

printf 'vendor/mk-sdi-kit/\n' >"$APP/.gitignore"
expect_fail "a .gitignore line with a slash does not ignore a link, and is refused" "/vendor/mk-sdi-kit" "$SETUP" --check
printf '/vendor/mk-sdi-kit\n' >"$APP/.gitignore"

printf 'v9.9\n' >"$APP/SDI_KIT_VERSION"
expect_fail "a malformed SDI_KIT_VERSION is refused" "SDI_KIT_VERSION" "$SETUP" --check
printf 'v1.0.0\n' >"$APP/SDI_KIT_VERSION"
expect_fail "a tag the repository does not have is refused and leaves nothing behind" "cannot clone" "$SETUP"
if [ ! -e "$STORE/kit/v1.0.0" ] && [ -z "$(find "$STORE/kit" -maxdepth 1 -name '.clone-*' -print -quit)" ]; then
    pass "a failed clone leaves no folder in the store"
else
    fail "a failed clone leaves no folder in the store" "$(ls -la "$STORE/kit")"
fi
rm -f "$APP/SDI_KIT_VERSION"
expect_fail "a missing SDI_KIT_VERSION is refused" "SDI_KIT_VERSION" "$SETUP" --check
printf 'v9.9.9\n' >"$APP/SDI_KIT_VERSION"

APP3="$WORK/Third App"
make_app "$APP3"
chmod -R u+w "$STORE/SDK"
mv "$STORE/SDK" "$WORK/SDK-away"
chmod -R u+w "$KIT"
rm -rf "$KIT"
expect_fail "without the SDK in the store, setup says how to put it there" "setup-sdk.sh" "$APP3/scripts/setup-sdi-kit.sh"
mv "$WORK/SDK-away" "$STORE/SDK"
expect_ok "with the SDK back, the same run completes the kit" "sdi-kit: OK (v9.9.9" "$APP3/scripts/setup-sdi-kit.sh"

echo "== hardening: private temporary names, safe moves, repair order, trusted scripts, absolute store"
REAL_GIT="$(command -v git)"
export REAL_GIT
# A fresh store with the SDK in it (made by the kit's own setup-sdk.sh), for cases that must not share state.
new_store() {
    local dir=$1
    MK_SDI_KIT_STORE="$dir" "$SETUP_SDK" "$DOWNLOAD" >/dev/null 2>&1 || echo "test setup: cannot fill the store $dir" >&2
}
# The permission bits of a path: BSD stat on macOS, GNU stat on Linux (the hosted CI runner; 2026-11-29 its `stat -f` failed).
# (GNU `stat -f` reads file-system data and prints it for the path before it fails, so the two forms must not be chained.)
perm() { if [ "$(uname -s)" = Darwin ]; then stat -f %Lp "$1"; else stat -c %a "$1"; fi; }

# 1. A TMP variable from the caller's environment is never touched (not by --check, not by a normal run, not by setup-sdk).
S1="$WORK/store-env"
new_store "$S1"
SENT="$WORK/sentinel-tmp"
mkdir -p "$SENT"
printf 'keep\n' >"$SENT/file"
chmod 500 "$SENT"
APP_E="$WORK/Env App"
make_app "$APP_E"
expect_fail "--check with a foreign TMP variable still fails as before" "not in the store" env MK_SDI_KIT_STORE="$S1" TMP="$SENT" "$APP_E/scripts/setup-sdi-kit.sh" --check
if [ -f "$SENT/file" ] && [ "$(perm "$SENT")" = "500" ]; then pass "--check leaves the folder named by the caller's TMP alone"; else fail "--check leaves the folder named by the caller's TMP alone" "$(ls -ld "$SENT" 2>&1)"; fi
expect_ok "a normal run with a foreign TMP variable completes" "sdi-kit: OK (v9.9.9" env MK_SDI_KIT_STORE="$S1" TMP="$SENT" "$APP_E/scripts/setup-sdi-kit.sh"
if [ -f "$SENT/file" ] && [ "$(perm "$SENT")" = "500" ]; then pass "a normal run leaves the folder named by the caller's TMP alone"; else fail "a normal run leaves the folder named by the caller's TMP alone" "$(ls -ld "$SENT" 2>&1)"; fi
expect_fail "setup-sdk with a foreign TMP variable and a bad download still fails as before" "not the pinned SDK" env MK_SDI_KIT_STORE="$WORK/store-env-sdk" TMP="$SENT" "$SETUP_SDK" "$WORK/bad"
expect_ok "setup-sdk with a foreign TMP variable completes" "sdk: OK" env MK_SDI_KIT_STORE="$WORK/store-env-sdk" TMP="$SENT" "$SETUP_SDK" "$DOWNLOAD"
if [ -f "$SENT/file" ] && [ "$(perm "$SENT")" = "500" ]; then pass "setup-sdk leaves the folder named by the caller's TMP alone"; else fail "setup-sdk leaves the folder named by the caller's TMP alone" "$(ls -ld "$SENT" 2>&1)"; fi
chmod 700 "$SENT"

# 2. A folder that has the old PID-derived name is somebody else's: it is neither used nor deleted.
S2="$WORK/store-pid"
new_store "$S2"
mkdir -p "$S2/kit"
APP_P="$WORK/Pid App"
make_app "$APP_P"
expect_ok "setup works although a folder has the old PID-derived clone name" "sdi-kit: OK (v9.9.9" \
    bash -c 'mkdir -p "$1/.clone-v9.9.9-$$" && echo keep >"$1/.clone-v9.9.9-$$/KEEP" && MK_SDI_KIT_STORE="$2" exec "$3"' x "$S2/kit" "$S2" "$APP_P/scripts/setup-sdi-kit.sh"
kept=""
for f in "$S2"/kit/.clone-v9.9.9-*/KEEP; do [ -f "$f" ] && kept="$f"; done
if [ -n "$kept" ] && [ ! -e "$S2/kit/v9.9.9/KEEP" ]; then pass "the folder with the old clone name is still there, and was not moved into the kit"; else fail "the folder with the old clone name is still there, and was not moved into the kit" "$(ls -la "$S2/kit")"; fi
S2B="$WORK/store-pid-sdk"
mkdir -p "$S2B/SDK"
expect_ok "setup-sdk works although a folder has the old PID-derived temporary name" "sdk: OK (16.0" \
    bash -c 'mkdir -p "$1/.tmp-16.0-$$" && echo keep >"$1/.tmp-16.0-$$/KEEP" && MK_SDI_KIT_STORE="$2" exec "$3" "$4"' x "$S2B/SDK" "$S2B" "$SETUP_SDK" "$DOWNLOAD"
kept=""
for f in "$S2B"/SDK/.tmp-16.0-*/KEEP; do [ -f "$f" ] && kept="$f"; done
if [ -n "$kept" ] && [ ! -e "$S2B/SDK/16.0/KEEP" ]; then pass "setup-sdk did not use or move the folder with the old temporary name"; else fail "setup-sdk did not use or move the folder with the old temporary name" "$(ls -la "$S2B/SDK")"; fi

# 3. The destination appears while we work (another run won): our copy is discarded, theirs is verified, nothing is nested.
mkdir -p "$WORK/fakebin"
cat >"$WORK/fakebin/git" <<'FAKE'
#!/bin/bash
# The real git; after a clone it also puts a copy of the clone at $FAKE_WINNER, as a run that finished first would have.
"$REAL_GIT" "$@" || exit $?
if [ -n "${FAKE_WINNER:-}" ]; then
    for a in "$@"; do
        if [ "$a" = clone ]; then cp -Rp "${@: -1}" "$FAKE_WINNER"; break; fi
    done
fi
FAKE
cat >"$WORK/fakebin/chmod" <<'FAKE'
#!/bin/bash
# The real chmod; after "chmod -R a-w <folder>" it also puts a copy of the folder at $FAKE_SDK_WINNER.
/bin/chmod "$@" || exit $?
if [ -n "${FAKE_SDK_WINNER:-}" ] && [ "${1:-}" = -R ] && [ "${2:-}" = a-w ] && [ ! -e "$FAKE_SDK_WINNER" ]; then cp -Rp "${@: -1}" "$FAKE_SDK_WINNER"; fi
FAKE
/bin/chmod +x "$WORK/fakebin/git" "$WORK/fakebin/chmod"
S3="$WORK/store-race"
new_store "$S3"
APP_R="$WORK/Race App"
make_app "$APP_R"
expect_ok "when another run puts the kit in place first, setup keeps and verifies theirs" "sdi-kit: OK (v9.9.9" \
    env PATH="$WORK/fakebin:$PATH" FAKE_WINNER="$S3/kit/v9.9.9" MK_SDI_KIT_STORE="$S3" "$APP_R/scripts/setup-sdi-kit.sh"
if [ -z "$(find "$S3/kit" -maxdepth 2 -name '.clone-*' -print -quit)" ]; then pass "our clone was discarded, not moved into the winner's kit"; else fail "our clone was discarded, not moved into the winner's kit" "$(ls -laR "$S3/kit" | head -30)"; fi
S3B="$WORK/store-race-sdk"
expect_ok "when another run puts the SDK in place first, setup-sdk keeps and verifies theirs" "sdk: OK (16.0" \
    env PATH="$WORK/fakebin:$PATH" FAKE_SDK_WINNER="$S3B/SDK/16.0" MK_SDI_KIT_STORE="$S3B" "$SETUP_SDK" "$DOWNLOAD"
if [ -z "$(find "$S3B/SDK" -maxdepth 2 -name '.tmp-*' -print -quit)" ] && [ ! -e "$S3B/SDK/16.0/16.0" ]; then pass "setup-sdk discarded its copy and did not nest it"; else fail "setup-sdk discarded its copy and did not nest it" "$(ls -laR "$S3B/SDK" | head -30)"; fi

# 4. A bad SDK in the store must not cost the kit its SDK: validate first, and leave the kit read-only on every failure.
S4="$WORK/store-repair"
new_store "$S4"
APP_F="$WORK/Repair App"
make_app "$APP_F"
MK_SDI_KIT_STORE="$S4" "$APP_F/scripts/setup-sdi-kit.sh" >/dev/null 2>&1
K4="$S4/kit/v9.9.9"
chmod -R u+w "$K4" "$S4/SDK"
printf 'changed in the kit\n' >>"$K4/vendor/decklink-sdk/DeckLinkAPI.h"
printf 'changed in the store\n' >>"$S4/SDK/16.0/Mac/include/DeckLinkAPIDispatch.cpp"
chmod -R a-w "$K4" "$S4/SDK"
expect_fail "setup fails when the kit's SDK copy and the store's SDK are both bad" "not the pinned SDK" env MK_SDI_KIT_STORE="$S4" "$APP_F/scripts/setup-sdi-kit.sh"
if grep -q 'changed in the kit' "$K4/vendor/decklink-sdk/DeckLinkAPI.h" 2>/dev/null && [ -f "$K4/vendor/decklink-sdk/DeckLinkAPIDispatch.cpp" ]; then
    pass "the kit's old SDK files are still there"
else
    fail "the kit's old SDK files are still there" "$(ls -la "$K4/vendor" "$K4/vendor/decklink-sdk" 2>&1)"
fi
if [ -z "$(find "$K4" -perm -u+w -print -quit)" ]; then pass "the kit is read-only again after the failure"; else fail "the kit is read-only again after the failure" "$(find "$K4" -perm -u+w | head -5)"; fi

# 5. Nothing from the kit runs before the clone is known to be at its tag with a clean tree.
S5="$WORK/store-trust"
new_store "$S5"
APP_T="$WORK/Trust App"
make_app "$APP_T"
MK_SDI_KIT_STORE="$S5" "$APP_T/scripts/setup-sdi-kit.sh" >/dev/null 2>&1
K5="$S5/kit/v9.9.9"
RAN="$WORK/script-ran"
chmod -R u+w "$K5"
printf '#!/bin/bash\ntouch "%s"\n' "$RAN" >"$K5/scripts/check-decklink-sdk.sh"
chmod -R a-w "$K5"
expect_fail "--check refuses a kit with a modified script" "not clean" env MK_SDI_KIT_STORE="$S5" "$APP_T/scripts/setup-sdi-kit.sh" --check
if [ ! -e "$RAN" ]; then pass "--check did not run the modified script"; else fail "--check did not run the modified script"; fi
rm -f "$RAN"
expect_fail "setup refuses a kit with a modified script" "not clean" env MK_SDI_KIT_STORE="$S5" "$APP_T/scripts/setup-sdi-kit.sh"
if [ ! -e "$RAN" ]; then pass "setup did not run the modified script"; else fail "setup did not run the modified script"; fi

# 6. A relative store is made absolute: the app's link must work from anywhere.
mkdir -p "$WORK/rel"
REL="$(cd "$WORK/rel" && pwd)"
APP_L="$WORK/Relative App"
make_app "$APP_L"
expect_ok "setup-sdk accepts a relative store" "sdk: OK (16.0" bash -c 'cd "$1" && MK_SDI_KIT_STORE=store exec "$2" "$3"' x "$WORK/rel" "$SETUP_SDK" "$DOWNLOAD"
if [ -f "$WORK/rel/store/SDK/16.0/Mac/include/DeckLinkAPI.h" ]; then pass "the SDK went into the relative store"; else fail "the SDK went into the relative store"; fi
expect_ok "setup-sdi-kit.sh accepts a relative store" "sdi-kit: OK (v9.9.9" bash -c 'cd "$1" && MK_SDI_KIT_STORE=store exec "$2"' x "$WORK/rel" "$APP_L/scripts/setup-sdi-kit.sh"
if [ -f "$APP_L/vendor/mk-sdi-kit/scripts/setup-sdi-kit.sh" ] && [ "$(readlink "$APP_L/vendor/mk-sdi-kit")" = "$REL/store/kit/v9.9.9" ]; then
    pass "the app's link is absolute and reaches the kit"
else
    fail "the app's link is absolute and reaches the kit" "$(ls -la "$APP_L/vendor" 2>&1)"
fi
expect_ok "--check from another folder accepts the link made from a relative store" "sdi-kit: OK (v9.9.9" \
    bash -c 'cd / && MK_SDI_KIT_STORE="$1" exec "$2" --check' x "$REL/store" "$APP_L/scripts/setup-sdi-kit.sh"

echo ""
if [ "$failures" -eq 0 ]; then
    echo "test-setup-scripts: OK ($cases cases)"
    exit 0
fi
echo "test-setup-scripts: FAILED ($failures of $cases)"
exit 1
