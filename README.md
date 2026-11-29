# MK SDI Kit

**Reliable SDI output for macOS apps. Compatible with Blackmagic DeckLink and UltraStudio.**

A Swift package that puts scheduled video (and embedded audio) on an SDI or HDMI output, and tells your app the truth about whether
a picture is really leaving the device. It was built by [creative studio MK](#who-uses-it) for its own live-production apps after a
driver fault put black on the cable while every API call still answered `S_OK`.

> This is an independent project. It is not made, endorsed or supported by Blackmagic Design. See [Trademarks](#trademarks).

## Why

The DeckLink API will happily report success while nothing is on air. The kit turns the lessons from real shows into code:

- **Completion-based proof of "on air".** Frame rate, late, dropped and flushed counts come only from `ScheduledFrameCompleted`,
  never from the mode constant or from return codes.
- **A completion watchdog.** No first completion within preroll + 10 frame periods, or silence for 25 frame periods (both clamped
  to 0.3 to 1.0 s), is a stall. It runs only while playing; off air there are no timed wake-ups.
- **One bounded re-open.** On a stall the device is released and opened again through a fresh iterator, by its persistent ID, with
  the held connector, SDI level and keyer re-applied. Once per operator start; no retry loops.
- **One discovery for the process.** Hot-plug notifications are set up once, at first use, and kept until the app quits: no
  setup and teardown around every output start or re-open, and nothing runs at rest.
- **Device loss is not a stall.** Flushed frames or refused schedules while playing mean the device is going away; the verdict says
  so and the app waits for the arrival.
- **A cable pull is seen without a removal event.** Desktop Video 16.5 sends none for a Thunderbolt pull (measured), only the arrival
  at the replug. The kit learns of the pull from the watchdog and a re-open that answers "no device", and `DeviceWatcher.deviceGone`
  takes the device off the list.
- **Clear operator messages.** `OperatorText` gives every app the same plain words for the person at the desk.
- **Testable without hardware.** `DeckLinkKitTesting` is a fake SDK with its own callback thread and failure scenarios, so your app
  can prove its stall handling in ordinary tests.

The measured driver behaviour behind these rules is in [`docs/SDI-GUIDE.md`](docs/SDI-GUIDE.md). Read it before you ship.

## Status

Version 0.x: the API may still change between minor versions. Output is in production use. Capture exists as a C bridge and a probe
tool (`DeckLinkKitCore`, `dlk-probe-capture`); a Swift capture session is not built yet.

## Requirements

| | |
|---|---|
| macOS | 26.0 or later (the package's deployment target; tested on macOS 26.6, Apple silicon) |
| Toolchain | Xcode with Swift 6 (swift-tools-version 6.0) |
| Driver | Blackmagic Desktop Video installed (tested with 16.5). It provides `DeckLinkAPI.framework` at run time |
| SDK | Blackmagic DeckLink SDK **16.0**, exactly. 44 files are pinned by SHA-256 in `vendor/SDK-pin.json` |

The SDK headers are **not** in this repository and must not be added to it: Blackmagic's licence does not allow redistribution. You
download the SDK yourself from Blackmagic Design's developer page and a script copies the pinned files into a git-ignored folder.

## Install

```sh
git clone https://github.com/magmisko/mk-sdi-kit.git
cd mk-sdi-kit
scripts/setup-decklink-sdk.sh "/path/to/Blackmagic DeckLink SDK 16.0"    # or set DECKLINK_SDK_ROOT
./scripts/verify.sh               # builds every product and runs the kit's checks; no hardware needed
```

`setup-decklink-sdk.sh` checks every file against the pin before it copies anything, so a different SDK version is refused rather
than half-installed. The SDK root is the unpacked folder that contains `Mac/include`. `scripts/verify.sh` runs the whole gate (SDK
pin, generated tables, build, checks, "no SDK in git") and ends with `verify: OK`; the log of each step is kept in `.build/verify/`.

To build by hand, use the build system the gate uses: `swift build --build-system native`, then
`swift run --build-system native DeckLinkKitCheck`. The kit is tested only with SwiftPM's native build system; add the same flag
to the `swift run` commands below.

Use it from your app as a **local** package (a clone or a git submodule), because the SDK headers have to sit inside the checkout:

```swift
// Package.swift of your app
dependencies: [
    .package(path: "vendor/mk-sdi-kit"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "DeckLinkKit", package: "mk-sdi-kit"),
        // tests: .product(name: "DeckLinkKitTesting", package: "mk-sdi-kit"),
    ]),
]
```

The package identity is the folder name of the path you give (`mk-sdi-kit` above). Run `scripts/setup-decklink-sdk.sh` inside that
checkout once, or your app will not compile (`DeckLinkAPI.h` not found). A plain URL dependency does not work out of the box, since
SwiftPM's own checkout would lack the SDK headers. Check out a tag (see [`CHANGELOG.md`](CHANGELOG.md)); the Mac that runs your app
needs Desktop Video installed.

### Several apps on one Mac: the shared store

Two scripts keep one read-only copy of each kit tag per Mac, so every app builds against exactly the tag it names:

```sh
scripts/setup-sdk.sh "/path/to/Blackmagic DeckLink SDK 16.0"   # once per Mac: the 44 pinned files into the store
```

```text
~/Library/Application Support/MK SDI Kit/
  SDK/16.0/Mac/include/   the pinned SDK files, checked against vendor/SDK-pin.json, read-only
  kit/<tag>/              a clean clone of this repository on <tag>, with the SDK copied in, read-only
```

In each app:

1. Copy `scripts/setup-sdi-kit.sh` from the kit into the app's `scripts/` folder **unchanged** (it is the same bytes in every app).
2. Write the tag into `SDI_KIT_VERSION` in the app's root, for example `v0.2.0`.
3. Add `/vendor/mk-sdi-kit` to the app's `.gitignore` (no trailing slash: git does not treat a link as a folder).
4. Depend on `.package(path: "vendor/mk-sdi-kit")` as above.
5. Run `scripts/setup-sdi-kit.sh`. It clones the tag into the store if it is missing, copies the SDK in, makes it read-only, checks
   that HEAD is the tag, the tree is clean and the SDK matches the pin, and links `vendor/mk-sdi-kit` to it. It ends with
   `sdi-kit: OK (<tag>, <path>)`. In build and verify scripts use `scripts/setup-sdi-kit.sh --check`, which changes nothing.

An app moves to a new kit version only by changing `SDI_KIT_VERSION`, after its own tests pass. Nothing is updated automatically. The
scripts never download the SDK, never replace a real folder at `vendor/mk-sdi-kit`, and never move a store kit that is off its tag:
they say what is wrong and stop. `MK_SDI_KIT_STORE` and `MK_SDI_KIT_REPO` override the store and the repository (for tests and forks).

## Use

```swift
import DeckLinkKit

// 1. Pick the device by its persistent ID (never by name or index). Store the ID in your settings.
guard let device = RealOutputBackendFactory.shared.attachedDevices().first(where: { $0.outputConnectors.contains(.sdi) }) else {
    fatalError("no SDI output device attached")
}
// DeviceID(capabilities) is nil when the card reads ID 0 and its display name could not be read: it has no safe identity then.
guard let id = DeviceID(device) else { fatalError("the device cannot be identified") }
let session = try OutputSession.open(id)

// 2. The card's completion is your clock: schedule the next frame right here, on the SDK thread. Do not block, and never
//    close, stop or release from inside a callback.
let timeScale: Int64 = 50_000, frameDuration: Int64 = 1_000        // 1080p50
nonisolated(unsafe) var nextTime: Int64 = 0
nonisolated(unsafe) var pool: FramePool?
func scheduleNext(_ frame: FramePool.Frame) {
    _ = frame.withBytes { bytes, rowBytes in /* write the final 2vuy picture */ }
    frame.tag = UInt64(nextTime / frameDuration)                    // comes back in the Completion
    do { try session.schedule(frame, at: nextTime, duration: frameDuration, timeScale: timeScale) } catch { pool?.recycle(frame) }
    nextTime += frameDuration
}
session.onCompletion = { completion in                               // .completed, .displayedLate, .dropped or .flushed
    if completion.result != .flushed, let frame = completion.frame, pool?.reserve(frame) == true { scheduleNext(frame) }
}

// 3. The guard watches completions. Create it before enableVideo: callbacks may be set only while none can run.
let prerollFrames = 3
let guardian = OutputGuard(session: session,
                           watchdog: CompletionWatchdog(framePeriod: .milliseconds(20), prerollFrames: prerollFrames),
                           wake: .ownDeadline)                       // or .appTick, and call guardian.verdict(now:) from your tick
guardian.onStall = { report in
    // On the guard's thread. Leave the on-air state, show OperatorText.stalledTitle / .stalledStep, then HOP to your owner
    // thread and call guardian.reopen { ...enable, preroll and start again on guardian.session... } once.
}

// 4. Go on air.
try session.setConnector(.sdi)                                       // read back; held until close()
try session.setSDILevel(.a)                                          // held; written right after enableVideo, and after a re-open
try session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .yuv2vuy)
pool = try session.makeFramePool(count: prerollFrames + 4)
for _ in 0..<prerollFrames { if let frame = pool?.acquire() { scheduleNext(frame) } }
try session.startPlayback(at: 0, timeScale: timeScale)

// 5. What is really happening:
print(guardian.completionFps ?? 0, guardian.counters, guardian.isStalled)

// 6. Off air, on the owner thread:
guardian.shutdown()
session.close()
```

The snippet shows the order of the calls; a real app keeps the stream time and the pool in its own engine object. After a re-open
the live session is `guardian.session`. `Sources/DeckLinkKitCheck/Rig.swift` is a complete small "app" over the fake SDK.

### Threads (binding)

`schedule`, `scheduleWithAudioSpan`, `scheduleAudio`, `startPlayback`, `beginAudioPreroll` and `endAudioPreroll` may be called from
any thread, also inside `onCompletion`. There is no Swift-side lock and no queue hop on the video or audio path; the Objective-C++ bridge takes one short, uncontended pool mutex (`poolMutex`) per scheduled and per completed frame. Everything else (open,
enable, disable, release, close, and the settings: `setConnector`, `setSDILevel`, `setKeyer`, `disableKeyer`) belongs to one owner
thread of your app, never a callback and never `onStall`. `close()`, `releaseOutput()`, `disableVideo()`,
`stopPlayback()` and `detachObserver()` are forbidden inside a callback, and `reopen` / `shutdown` inside `onStall`: they are
reported to `OutputSession.misuseHandler` (by default a precondition failure). The full contract is at the top of
`Sources/DeckLinkKit/Output/OutputSession.swift`.

### Keyer (fill + key)

```swift
try session.setKeyer(KeyerSetting(external: true, level: 255))      // held: written right after enableVideo, again after a re-open
try session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)   // frames must carry alpha
```

External keying puts fill on SDI A and key on SDI B. `DeviceCapabilities.supportsExternalKeying` and
`ModeCapability.keyingPixelFormats` say what a device can key. Call both on the owner thread.

- **Checked before the card is touched:** the frames must be 8-bit BGRA (the alpha is the key), the device must have that kind of
  keyer, and the snapshot must report the mode as keyable in BGRA (on the held connector, or on any connector when none is held).
  Otherwise `.unsupported`, nothing is enabled, and the setting is not held.
- **Order:** `EnableVideoOutput`, the keyer, then the SDI Level. A refused keyer releases the output: BGRA fill never goes out without
  its key. A re-open writes the held keyer again.
- **A change on a live output** that the card refuses throws, and the setting held before is written again and stays held, so the card
  and `heldKeyer` agree. If even that fails, the keyer goes off and the output is released.
- **`disableKeyer()`** returns the card's answer (`DeckLinkResult`). A refused `IDeckLinkKeyer::Disable` may leave the card keying;
  the kit switches the keyer off again before it disables the output (on `disableVideo`, `releaseOutput` and `close`).
- Internal keying and level ramps are not verified on a card yet.

### Not built yet

These answer `.unsupported` with a note, never a silent no-op: `OutputSession.warmUp(...)`, `StoredSettings.inputConnector` /
`setInputConnector`, and a Swift capture session.

## Layers

| Target | Language | What it is |
|---|---|---|
| `DeckLinkKitCore` | Objective-C++ | the only code that touches the SDK: COM objects, callbacks, the iterator, the held configuration, the capability snapshot, the output and input bridges, the probe engines. Plain C API in `include/*.h` |
| `DeckLinkKit` | Swift | devices and capabilities, `OutputSession`, `FramePool`, `CompletionWatchdog` (the pure judge), `StallLedger`, `OutputGuard`, `DeviceWatcher`, `StoredSettings`, `Health`, `CodeReadback`, `OperatorText` |
| `DeckLinkKitTesting` | Swift | `FakeDeckLink` (a fake SDK with its own thread and scenarios), `FakeDiscovery`, `ManualHostClock`, the tick-driven `FakeDeckLinkHost` |
| `DeckLinkKitProbes` | Swift | the engines of probes that run the kit's Swift layer on a card (`KeyerProbe` for `dlk-probe-keyer`, `PoolProbe` for `dlk-probe-pool`). Not a product; the checks run the same engine over the fake SDK |
| `DeckLinkKitCheck` | executable | the kit's own check suite (no XCTest). Every rule has a negative control |

Not in the kit: clocks, mixers, compositing, pixel conversion, UI, your app's routing and policy. The kit takes finished frames and
gives back completions and status.

## Command-line tools

| Tool | What it does |
|---|---|
| `swift run dlk-health` | Driver health: counts `BlackmagicIO.DExt` processes against attached devices. Read-only. Exit 0 healthy, 1 orphan suspected (restart the Mac), 2 Desktop Video not installed |
| `swift run dlk-probe-output --device <persistentID hex> [--mode Hp50] [--pixel BGRA\|2vuy] [--connection sdi\|hdmi] [--level a\|b\|keep] [--seconds 20]` | One real output with a stepping grey pattern; JSON lines on standard output. **It puts a picture on the device**, so run it by hand. Nothing is stored in the Desktop Video preferences |
| `swift run dlk-probe-keyer --device <persistentID hex> [--mode Hp50] [--level 255] [--seconds 20] [--level-steps] [--stall-after <s>] [--disable-on-air] [--replug-wait 60] [--no-keyer]` | Fill + key through the kit's own `OutputSession` and `OutputGuard`: on air keyed, live level steps, an injected stall with one re-open that must key again, `disableKeyer` on air, and a cable pull with a replug. `--no-keyer` runs the same session without a keyer on a card that cannot key. JSON lines on standard output. **It puts a picture on the device**, so run it by hand |
| `swift run dlk-probe-capture --device <persistentID hex> --out frames.jsonl [--pixel 2vuy\|v210\|BGRA] [--seconds 30] [--dump-dir DIR]` | One real input; one JSON line per frame (format, signal), optional raw frame dumps |
| `swift run dlk-probe-pool --device <persistentID hex> [--pixel 2vuy\|v210] [--mode Hp50\|Hp60] [--pool N] [--seconds 300] [--reenable-count 20] [--out pool.jsonl]` | Captures through the kit's own `mkdl_input_*` API and measures the capture pool: one JSON line per second with every counter (allocation refusals, driver and owner peaks, pool bytes), then N re-enables of the same mode with no disable in between, each HRESULT logged, then a summary. Holds the card lock for the run (exit 9 if another process holds it). `--list` shows the inputs read-only. Read the footprint with `footprint <pid>` (the pid is in the first line) |
| `swift run dlk-readback <frame.raw> [--format v210\|2vuy] [--width 1920] [--height 1080]` | Counts the distinct luma codes in the top and bottom halves of a dumped frame (a loopback read-back of a split ramp) |
| `scripts/setup-sdk.sh <SDK root>`, or `--check` | Puts the pinned SDK into the shared store once per Mac (see [the shared store](#several-apps-on-one-mac-the-shared-store)) |
| `scripts/setup-sdi-kit.sh [--check]` | Copied into each app unchanged: links the app's `vendor/mk-sdi-kit` to the store's read-only kit for the tag in `SDI_KIT_VERSION` |

The probes print their full usage with `--help`. They refuse to start (exit 4) while an app named "MK Studio" is running; that
guard is specific to the author's setup and harmless elsewhere.

## Tested hardware

All on macOS 26.6, Desktop Video 16.5, DeckLink SDK 16.0, Apple silicon (M4 Max), November 2026. Evidence: [`docs/SDI-GUIDE.md`](docs/SDI-GUIDE.md).

| Device | Output | Capture | Notes |
|---|---|---|---|
| UltraStudio Monitor 3G | Tested: 1080p50 SDI, watchdog, cable pull on air, one re-open, replug (v0.2.0 on 2026-11-22 with `dlk-probe-keyer --no-keyer`: stall at 500 ms, on air again 68 ms after the arrival, 0 late, 0 dropped) | n/a (output only) | Reports its connection as SDI + HDMI (`0x3`) on read |
| UltraStudio HD Mini | Tested: 1080p25 and 1080p50, external keyer (fill + key) into an ATEM downstream key, replug with the keyer on | This device gives frame bytes only between `StartAccess` and `EndAccess` (field finding, 2026-11-18) | A stall with the keyer on is untested |
| UltraStudio Recorder 3G | n/a (input only) | Tested as the loopback input in 2vuy | Capture in 2vuy; BGRA showed "no input" on a good signal. The input sometimes needs a re-arm to lock |
| DeckLink Duo 2 | Untested | Untested | The half-duplex connector pairing rule is assumed from the SDK's `DeviceGroupID` description |
| Anything else | Unknown | Unknown | Should work if Desktop Video 16.5 supports it. Please [report it](CONTRIBUTING.md) |

4K, 8K, dual-link and quad-link modes are in the mode tables but have not been on a card here.

## No warranty, best-effort support

This software is provided "as is", without warranty of any kind (see sections 6 and 7 of the licence). It drives live output: test it
on your own hardware before you rely on it on a show. Issues and pull requests are read when time allows; there is no support
commitment.

## Who uses it

creative studio MK, s.r.o. uses the kit in its own apps (MK Wall, LiveSub and others). The code was moved out of those apps, and the
sources still show it:

- Comments mention those apps, task numbers such as `T38`, numbered "findings", field-test names, and files such as
  `docs/briefs/...`, `docs/measurements/...` or `SPEC §...`. They record where a rule came from. Those documents belong to the
  author's private projects and are **not** in this repository; everything you need is in the comment itself and in
  [`docs/SDI-GUIDE.md`](docs/SDI-GUIDE.md).
- A few runtime strings keep older names because the apps read them: the capability snapshot says `"tool": "mkwall-devices"`, and
  the probe engines sign their error lines `mkwall-probe-output` / `mkwall-probe-capture`.
- "The daemon" in a comment is MK Wall's output process, the first user of this code.

Versions before 0.2.0 were private and are not published; this repository starts at v0.2.0.

## Licence

[Mozilla Public License 2.0](LICENSE). Copyright (c) 2026 creative studio MK, s.r.o. You can use the kit in
closed-source apps; changes to the kit's own files must be published under the same licence, and an app that ships the kit must say
so and point to the source (section 3.2 of the licence). v0.2.0 is the first public release; earlier versions were private and
are not covered by this licence (see [`NOTICE`](NOTICE)). The Blackmagic DeckLink SDK is not covered by this licence
and is not part of this repository.

## Trademarks

Blackmagic Design, DeckLink and UltraStudio are trademarks of Blackmagic Design Pty. Ltd. This project is not affiliated with or
endorsed by Blackmagic Design. "DeckLink" in module and file names only names the SDK and devices the code works with.
