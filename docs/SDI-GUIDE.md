# SDI output through DeckLink and UltraStudio devices: what the driver really does, and the rules that follow

This guide is the reason MK SDI Kit exists. It records how Blackmagic Design's Desktop Video driver behaved on real devices on macOS,
and the rules an app must follow so that "on air" on the screen means a picture on the cable. `DeckLinkKit` implements rules 1 to 5;
the comments in the sources refer to them by number.

It is a field report by one studio, not Blackmagic documentation. Every observation carries its date, device and driver version. If
you see something different on your hardware, please open an issue (see `CONTRIBUTING.md`).

## What the driver does

Measured 2026-11-12 on Desktop Video 16.5, macOS 26.6, Apple M4 Max, with an UltraStudio Monitor 3G (output) and an UltraStudio
Recorder 3G (input) joined by an SDI loopback cable.

- **A stuck driver looks healthy to the API.** After several Thunderbolt replugs plus changes in Desktop Video Setup within about
  15 minutes, `EnableVideoOutput`, the preroll and `StartScheduledPlayback` all returned `S_OK`, but `ScheduledFrameCompleted` never
  came. The cable carried black. A replug did not help; only a restart of the Mac did. An orphaned `BlackmagicIO.DExt` instance (an
  IOUserServer with no device under it) was left behind. This was reported to Blackmagic support on 2026-11-12.
- **A single replug is fine,** whether the device is idle or playing (tested twice after the restart). When the cable is pulled
  while playing, the pending frames come back as `bmdOutputFrameFlushed` and `ScheduleVideoFrame` fails with `0x80000008`. After the
  replug the device works at once.
- **A Thunderbolt pull sends no removal event** (Desktop Video 16.5, UltraStudio Monitor 3G, 2026-11-22). The pull was confirmed by
  `ioreg` (out at 10:20:15, back at 10:20:44). Three listeners ran at once for 330 s: a raw `IDeckLinkDiscovery` with the main thread
  blocked, the same with a `CFRunLoop` on the main thread, and the kit's discovery. None got `DeckLinkDeviceRemoved`, and the open
  output got no removal either. All three got `DeckLinkDeviceArrived` for the replug, in the same millisecond. What does show the pull:
  the watchdog (598 ms of silence at 50p) and an open that answers `0x80FF0001` (no device). So never wait for a removal event: take a
  "no device" open as the removal (`DeviceWatcher.deviceGone`), and only an arrival after that as its replug. An arrival of a device
  you still list is an update: the driver also sends its own first arrival for each attached device a few milliseconds after the
  discovery is installed, on its thread, and that can come after you went on air (the second card run took it for the replug).
- **Card run of v0.2.0 (`f297b7b`), 2026-11-28 23:10-23:17**, Desktop Video 16.5, macOS 26, UltraStudio Monitor 3G SDI out looped into
  UltraStudio Recorder 3G SDI in, both on Thunderbolt, no replug, one run at a time; Finder ran at 50-98 % CPU during the runs.
  - **One card, many COM objects:** two iterator passes and one discovery gave three distinct `IDeckLink` objects per card, and
    `QueryInterface(IUnknown)` answered three distinct identities. So a removal never matches an open output by COM identity on this
    driver: it matches by the removal's own PersistentID read (round 14), and a removal whose read fails reports 0.
  - **The iterator ends with `S_FALSE`** (0x00000001) after the last device, both passes.
  - **The busy read works on a busy card:** with the Monitor playing and the Recorder capturing (other processes), a `skipBusy`
    snapshot read busy word 2 (playback) and 1 (capture), duplex simplex, so both cards got identity only and both were in
    `Listing.busy`. The reads did not disturb the owners: the output stayed on time and the capture had no gap > 30 ms. Not seen: the
    free side of a full-duplex card (K14, no such card here) and a failed busy read (K15, not provoked).
  - **OutputGuard on the card:** an injected stall was reported 510 ms after the last completion, one re-open followed, and the
    output came back with no operator action, then 21 s at 50 fps with 0 late and 0 dropped.
  - **AddressSanitizer, 0 reports:** `dlk-probe-capture --audio` (its own capture engine) for 35 s, and `dlk-probe-pool` (the kit's
    `mkdl_input` with 2 audio channels: 1741 audio blocks queued, 0 dropped, 5 of 5 re-enables `S_OK`).
  - **After a same-mode re-enable with no disable, every frame was foreign (fixed 2026-11-29).** In `dlk-probe-pool`'s sequence
    (pause, enable the same mode while the old buffers are queued, flush, start), every later frame was counted in `foreignFrames`
    and none reached the owner: 243 in 5 s after 5 re-enables, 960 in 20 s on 2026-11-22 after 20. The driver keeps the buffers it
    took (about 13) and fills them again in turn: 18 allocations in 35 s at 1080p50. Such a re-enable starts a new pool generation,
    and the kit looked only in the new pool. It now also finds the retired pool's buffers and delivers them with that pool's
    generation. Re-run on the card on 2026-11-29 (build `da69ec1`): `foreignFrames` 0 after 5 re-enables, ASan 0 reports. Two rules follow from the same driver behaviour. A picture the owner holds can still be
    overwritten when the driver comes round to that buffer again, so use or copy it within the driver's queue depth. And disable
    before re-enabling where you can: MK Wall does, so it never met this case.
  - **In the tool only: `dlk-probe-output` went late in most runs** (the raw diagnostic tool, not `OutputSession`): 4 of 5
    runs at 1080p50 BGRA were on time and then late to the end, from about 27 to 33 s. On 2026-11-29, under the same heavy load
    (a VM at 200-650 % CPU), the kit's `OutputSession` (`dlk-probe-keyer --no-keyer`) ran 60 s with 2998 completed, 0 late and 0
    dropped, and `dlk-probe-output` right after it went late from about 27 s (1695 late, 33 dropped). The kit's output path is not
    affected. Cause, fixed 2026-11-29 (re-run on the card: 63 s, 3149 completed, 0 late, 0 dropped, 0 retimes; `OutputSession` in the same slot: 4 late, 3 dropped in 60 s, Mac in use; again at 16:38 on a quieter Mac: both 0 late and 0 dropped): the tool kept only `max(2, minimum preroll)` frames ahead, which is
    2 (40 ms) on the Monitor 3G, and never re-timed, so after one hiccup every later frame was scheduled in the past. Keep at
    least 3 frames ahead, and after a late or dropped completion schedule again from the card's playback time.
  - **A cable change during output (2026-11-29, unplanned):** the Monitor 3G went away 54 s into an `OutputSession` run when the
    cards were moved behind a Thunderbolt 5 hub. No removal event came. The guard reported the stall 503 ms after the last
    completion, the re-open answered `0x80FF0001`, and the probe reported the card gone and waited for its arrival. The replug
    itself was not timed.
- **Health check:** `ps -axo comm | grep -c BlackmagicIO.DExt` should equal the number of attached Blackmagic devices. One more
  means an orphan, and a restart of the Mac is due. `dlk-health` does this count. (On 2026-11-18 two DExt processes were seen for one
  UltraStudio HD Mini while its output worked normally, so treat the count as a warning sign, not as proof.)
- **A Recorder's input connector** is taken from the *stored* Desktop Video setting (Video Input), not from the held configuration.
- **Capture the Recorder 3G loop in 2vuy, not BGRA** (2026-11-14, Desktop Video 16.5): asked for BGRA, the Recorder's SDI input
  reported `noInputSource` for every frame (0 of 283) while a known-good signal was on the cable. The same loop captured in 2vuy
  locked at once (376 of 398 frames, no re-arm). A BGRA capture that shows no signal therefore says nothing about the output.
- **The Recorder 3G's SDI input sometimes does not lock for a whole run** (about 1 start in 5). The capture probe re-arms the input
  (`probe_rearm.hpp`); `--no-rearm` switches that off.
- **Read a captured frame's bytes between `StartAccess` and `EndAccess`** (SDK 14 and later). The Recorder 3G hands the bytes out
  without it, which hides the mistake; the UltraStudio HD Mini returns null (found 2026-11-18; the kit does this since before its first public release).
- **A capture pool of 12 is too small** (MK Wall T94, 2026-11-22, Recorder 3G): at 1080p60 and 1080p50 the driver's `AllocateVideoBuffer`
  was refused once per frame (`allocationFailures` rose at the frame rate) while capture itself worked, and a re-enable with the old
  enable's buffers still queued failed with `E_OUTOFMEMORY` (0x80000002). A rising `allocationFailures` at the frame rate means the
  pool is too small. The kit's default is now computed from a byte budget and a re-enable starts a fresh pool.
- **The Recorder 3G's driver keeps 13 capture buffers** (MK Wall with `dlk-probe-pool`, 2026-11-22, 300 s per size, 1080p50 and
  1080p60, 2vuy and v210): pool 12 was refused 60 times a second at 60p (17 880 in 300 s) and 50 at 50p; pools 16, 20 and 24 had 0
  refusals and 0 dropped frames. The kit's default is 20 (16 + 4), never below 16 for any frame size (2160p is not measured: 12
  would be one short if a 4K driver keeps 13 too). Resident memory rose only 4 to 5 MB from 12 to 24 buffers, because
  buffers the driver never touches are not resident. With the probe's sequence (pause, enable the same mode, flush, start) the
  re-enable answered S_OK 20 of 20 at every size, also at 12. MK Wall's E_OUTOFMEMORY came on an enable for a newly detected
  format, which this sequence does not reproduce.
- **The owner and the driver can let go of one capture buffer at the same moment.** The owner releases a picture on its thread while
  the driver drops its last reference on its own; a two-flag handshake (refs, owner) lets both decide to free the buffer, and the
  allocator can hand it out twice. Keep the buffer's state in one atomic word and free it in the operation that drops the last holder
  (fixed in 0.2.0, found by review, not seen on a card).
- **A re-enable with another frame size must not free the old capture pool while a call still uses it.** The driver's allocation,
  the owner's buffer release (render thread, `reclaim`) and the frame callback each load the pool pointer; the owner re-enables on
  another thread after `formatChanged`. Count the calls in flight and free a retired pool only when none is inside; close waits the
  same way (fixed in 0.2.0, found by review, not seen on a card).
- **The Monitor 3G reports its connection as a set** (`0x3`, SDI + HDMI) when the connection key is read. A write always names
  exactly one connector.
- **A short signal gap on an orderly end and on a start** (about 0.45 s) was seen when the held configuration is
  released or the connector is written. The cause is not proven.

## The rules

1. **On air means completions arrive.** Never show on air, fps, late or dropped from the mode constant or from `S_OK` return codes.
   Count them from `ScheduledFrameCompleted`.
2. **Completion watchdog.**
   - The first completion must arrive within preroll + 10 frame periods after `StartScheduledPlayback`, and never sooner than 300 ms.
   - After that, no completion for 25 frame periods (0.5 s at 50p) is a stall.
   - Both bounds are clamped to 0.3 to 1.0 s, so a slow mode (24p) still reacts within about 1 s.
   - Benign callback gaps on the test Mac were 90 to 155 ms, so the margin is about 3x.
   - The watchdog runs only while playing. Off air there are no timed wake-ups.
   - **Detection time = the bound + how often the app looks.** An app whose thread waits for the deadline itself
     (`OutputGuard(wake: .ownDeadline)`) reacts at the bound: 501 ms after a cable pull at 50p was measured. An app that judges on
     an existing 0.5 s tick (`.appTick`) reacts 0.5 to 1.0 s after the last completion (985 ms measured). Both are within the rule.
3. **On a stall:** leave the on-air state, report the age of the last completion and a stall count in diagnostics, log a warning, and
   tell the operator in plain words. The kit's texts (`OperatorText`): **"The output card stopped taking pictures"** and **"Unplug
   the UltraStudio and plug it in again. If that does not help, restart the Mac (the Blackmagic driver is stuck)."**
4. **Re-open once per start.**
   - `StopScheduledPlayback`, `DisableVideoOutput` and the audio output, set the callback to nil, release the output and the device.
   - A fresh `IDeckLinkIterator`, matched by `BMDDeckLinkPersistentID` (never by name or index).
   - Query `IDeckLinkOutput`, re-apply the connector, `EnableVideoOutput`, then the keyer if one is held and the SDI Level (the kit's
     order, see "SDI Level" below), preroll, and `StartScheduledPlayback` with the same route.
   - If that stalls again, stay stalled. No more automatic retries until the operator presses Start or the device arrives again.
5. **Flushed frames or a failing `ScheduleVideoFrame` while playing** mean the device is going away. Treat it like a device loss
   and wait for the arrival, rather than retrying in a loop.
6. **Operator habit** (put it in your app's help): plug the device in before starting the app, do not replug while on air, and close
   Desktop Video Setup before going on air.

Proven on the card on 2026-11-13 (UltraStudio Monitor 3G): cable pull on air, stalled after 501 ms, one re-open, device lost, replug,
on air again with 50 fps confirmed from completions. A second app with a different engine proved the same rule on the same device
with an injected stall.

Proven again for v0.2.0 on 2026-11-22 (UltraStudio Monitor 3G, Desktop Video 16.5, `dlk-probe-keyer --no-keyer`, the kit's own
`OutputSession` and `OutputGuard`): a 20 s run at 50 fps with no late or dropped frames; an injected stall reported after 501 ms and
re-opened in 40 ms; a cable pull on air reported after 500 ms, the re-open answered "no device", no removal event came, the arrival
came at the replug and the output was on air again 68 ms later, then 240 s in all with 0 late and 0 dropped after the replug. The
probe took about 14 % of one core and 76 MB on air (debug build).

## External keyer, fill + key (2026-11-18)

- **The UltraStudio HD Mini keys fill + key into an ATEM downstream key**: the app calls `setKeyer(external, level 255)`
  before `enableVideo(BGRA)` (the kit holds it and writes it right after `EnableVideoOutput`), fill on SDI A, key on SDI B, ATEM Downstream Key with Pre Multiplied Key on. 1080p25 and 1080p50,
  Desktop Video 16.5. Semi-transparent areas keyed correctly.
- The capability snapshot offers only the modes the device reports with `bmdSupportedVideoModeKeying` for BGRA; the keyer was accepted
  on the first open.
- The keyer must be switched off (level 0, Disable) before `DisableVideoOutput`. The kit does this on disable, release and close, and
  tries again there when an earlier `Disable` was refused.
- The kit's rules (v0.2.0): fill + key only from 8-bit BGRA, only in a mode the snapshot reports as keyable; the keyer is written right
  after `EnableVideoOutput` and before the SDI Level; a refused keyer never leaves BGRA fill on air without its key (the output is
  released, or a refused change on a live output goes back to the setting held before).
- Replug with the keyer on: output came back keyed on its own, with no operator action. **A stall with the keyer on has not been
  tested on a card.** `dlk-probe-keyer` runs that session (an injected stall with the device plugged in, one re-open, and a cable
  pull with a replug, all with the keyer on).

## Hot-plug: one discovery for the process (2026-11-20)

- MK Studio crashed (SIGSEGV, `_dispatch_bug_kevent_vanished`) when its hardware watch created and released a DeckLink iterator on a
  timer next to a live output. Since then it holds one `IDeckLinkDiscovery` for the life of the process.
- The kit does the same from v0.2.0: the discovery is installed at first use and kept. Never list devices on a timer either: follow the
  discovery's arrival events (`DeviceWatcher`), and list only on an operator's request or once, with the output closed, when a
  failed re-open must tell whether the device is already back (the keyer probe does that for a fast replug). Do not rely on removal events: a Thunderbolt
  pull sends none (see "What the driver does" above); call `DeviceWatcher.deviceGone` when an open answers "no device".
- Reporting a pull without losing a replug (v0.2.0): read `let s = watcher.arrivalStamp` BEFORE the open or lookup. When it answers
  "no device" (`isNoDevice`, exactly 0x80FF0001, from an open of that card or `OutputGuard.reopen`; not `isDeviceGone`, which also
  takes NO_RUNTIME, and not a NO_DEVICE of another card your own code opened), call `watcher.deviceGone(id, observedBefore: s)`. True: the card was removed, stop. False: if
  `watcher.isReportedGone(id)` is true, an earlier report stands and nothing newer is queued, stop. Otherwise an arrival of the
  card was stamped after `s` (it can be the driver's late first announcement, not proof the card is attached): always schedule a
  retry after a short delay (100 to 250 ms); an `onArrivalEvent` may make it sooner but never replaces it (the event can run
  before the app arms its wait). Each retry reads a fresh stamp and repeats the same kind of lookup: after a failed open, open
  again; `device(_:)` only shows what the watcher listed, and a late announcement lists a card that is already unplugged. After
  the loop stopped, an arrival of the card can still be the old attachment's late announcement: open it before using it, and on
  `isNoDevice` run the loop again with a fresh stamp.
  `arrivalStamp` is the delivered watermark: every arrival stamped at or below it is already in `devices`. Use the identity the card is listed under (its real
  ID, or ID 0 with model and name). An open that answers `isEnumerationFailed` says nothing about the device: do not report it
  gone, try again later. `onArrivalEvent` carries `busy` and the arrival's stamp.
- Busy cards (K14, K15): a `skipBusy` snapshot carries the busy word (bit 0 capture, bit 1 playback) per device and keeps the free
  direction of a full-duplex card busy in one direction. A failed busy probe is `.unknown`, never free. `Listing.busy` and the
  arrival's `busy` still mean "another process uses this card"; read `DeviceCapabilities.busy` and the sides present for the direction.
- The watcher keeps one identity per card: the PersistentID, or for ID 0 the model and display name (compared byte for byte).
  A removal event carries the removal's own read of the PersistentID, else 0 (the kit keeps no memory of arrivals). A removal
  event with ID 0 never removes a card (it is counted in `unmatchedRemovals`); a card whose leaving read fails, and every ID-0
  card, leaves the list only through `deviceGone`. An ID-0 card whose display name cannot be read is never listed (`unidentifiedArrivals`), nor is a card whose
  PersistentID no read gave (`unreadIdentityArrivals`, K13): look again later; never key a card by a 0 that no read gave. A card announced once as
  ID 0 and once with a real ID is two cards to the watcher. `DeviceID` compares model and name by code units too, so two listed
  cards never have equal IDs.
- Open an ID-0 card only through a factory with identity open (`RealOutputBackendFactory`, `FakeDeckLink`); build its `DeviceID`
  with `DeviceID(capabilities)`, which is nil when the card has no safe identity.
- Old and new session during `OutputGuard.reopen`: set the tagged handlers (`onDeviceRemovedTagged`, `onProfileChangingTagged`,
  `onProfileActivatedTagged`) on the guard's session once; the re-open copies them to the new session before its events are
  registered. In each, compare the `generation` argument with `guard.sessionGeneration` read at that moment: different means the old
  session's event during a re-open, drop it. It moves to the new number when `reopen` starts and back if no new session opened.
  A handler only hands the event to the owner's queue: carry the generation with it and compare again on the owner, right before
  acting. A re-open can finish between the handler and the owner's work, and acting on the guard's session then would tear down
  the fresh output.

## SDI Level: what is and is not proven (2026-11-20)

- **Proven:** the Level A/B setting must stay on a HELD `IDeckLinkConfiguration` for as long as the output runs. Released straight
  after `SetFlag`, the card went back to its stored setting and the level never reached it (MK Studio 0.9.145). The kit holds the
  configuration until `close()`.
- **Not proven:** the order. The kit writes the level right after `EnableVideoOutput` (and after a held keyer); MK Studio writes it
  before `EnableVideoOutput` on its held configuration and reads it back after, on air since 0.9.145. Both read back the requested
  level. No device here reports the level it receives (the Recorder 3G accepts both), so neither order has been checked on the
  cable. An app keeps the order it has; a change of order is a card test of its own.

## Testing without a card

- Hardware and driver behaviour is tested on a real device once per Desktop Video version and macOS major version, and written here.
- Each app proves its own use of the watchdog with the fake SDK in `DeckLinkKitTesting`, with a negative control (the same scenario
  with one wrong behaviour switched on must fail). Cases worth covering: no completions ever, completions stopping mid-run, recovery
  on the re-open, bounded retries, and no wake-ups off air. No card is needed.
- On the card, an app then needs only one short smoke check: on air, pull the cable, see the red message, replug, back on air.
