# Contributing

Thank you for helping. The most useful contribution is a report from a device that is not in the "Tested hardware" table yet.

## Reporting a card or device

Open an issue with the **New card report** template and include:

- the exact model (for example "DeckLink Duo 2", "UltraStudio 4K Mini") and how it is attached (Thunderbolt, PCIe, chassis);
- the firmware state shown in Desktop Video Setup, and the Desktop Video version;
- the macOS version and the Mac model;
- the kit version (tag or commit);
- the output of `swift run dlk-health`;
- the JSON lines of `swift run dlk-probe-output --device <persistentID hex> --seconds 20` (it puts a grey stepping pattern on the
  output, so do not run it on a live show), and whether a monitor or a loopback input really showed the picture;
- if the device has an input: the file written by `swift run dlk-probe-capture --device <hex> --out frames.jsonl --seconds 20`;
- what you did when it went wrong (replug, mode change, Desktop Video Setup open, sleep and wake).

The persistent ID identifies your unit. It is not a secret, but you may shorten it in a public report.

## Pull requests

1. **Never commit Blackmagic SDK files** (headers, `DeckLinkAPIDispatch.cpp`, sample code, or text copied from them). They stay in
   the git-ignored `vendor/decklink-sdk/`. `scripts/check-no-sdk-in-git.sh` and the CI check this; a pull request that contains
   SDK material cannot be merged and has to be removed from the history.
2. **The checks must pass without hardware:** `./scripts/verify.sh` must end with `verify: OK`. It needs the pinned SDK 16.0 on your
   Mac (see the README) but no device: `DeckLinkKitCheck` runs on the fake SDK in `DeckLinkKitTesting`.
3. **Every new rule gets a check with a negative control:** the same scenario with one wrong behaviour switched on (a `Mutation`
   case) must fail. A check that cannot fail proves nothing.
4. **New device behaviour goes into the fake.** If your card behaves differently, teach `FakeDeckLink` that behaviour as a scenario
   so that everyone can test against it without owning the card, and write the observation into `docs/SDI-GUIDE.md` with the date,
   the device and the Desktop Video version.
5. **Keep the frame path lock-free.** No lock, queue hop or task on the schedule and completion path; a check scans those sources.
6. **Do not rename** products, targets, modules or public API without discussion: apps pin tags and import these names.
7. Changing the SDK pin (`vendor/SDK-pin.json`) is a separate, discussed change. Regenerate the tables with
   `/usr/bin/python3 -I scripts/gen-decklink-tables.py`.
8. Say in the pull request what was tested on a real device and what only on the fake.

Contributions are accepted under the Mozilla Public License 2.0, the licence of the project.

## Style

Plain, short English in comments and messages. Operator-facing texts say what happened and what to do next. An unbuilt feature
answers `.unsupported` with a note; it is never a silent no-op.
