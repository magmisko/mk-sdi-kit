# Changelog

All notable changes to MK SDI Kit are written here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versions are git tags. While the version is 0.x, the API may change between minor versions.

## [Unreleased]

- Fixed (2026-11-29): `scripts/test-setup-scripts.sh` read permission bits with the BSD form `stat -f %Lp`, which fails on the
  Linux CI runner (3 of 72 false failures in the hygiene workflow on v0.2.0). It now uses `stat -c %a` on Linux. Test-only.

## [0.2.0] - 2026-11-29

First public release, under the Mozilla Public License 2.0. This repository starts here: earlier versions were private and are not
published.

### What is in it

- `DeckLinkKitCore`: the Objective-C++ bridge to the DeckLink SDK (output, input, capability snapshot, probe engines).
- `DeckLinkKit`: `OutputSession` with a lock-free callback gate, `FramePool`, `CompletionWatchdog`, `StallLedger`, `OutputGuard`
  with one bounded re-open, the hardware keyer for fill + key, `DeviceWatcher`, `StoredSettings`, `Health`, `CodeReadback`,
  `OperatorText`.
- `DeckLinkKitTesting`: a fake SDK with its own callback thread and failure scenarios.
- `DeckLinkKitCheck` (the kit's own checks, each rule with a negative control) and the `dlk-*` command-line tools.
- `docs/SDI-GUIDE.md`: the measured driver behaviour and the rules the kit implements.

### Changed since the private 0.1.6

The keyer was audited before the first public release. Each point has a check with a negative control in `DeckLinkKitCheck`.

- Fixed: a keyer change on a live output that the card refused dropped `heldKeyer` while the card still keyed the old setting, or
  keyed nothing at all (a refused `SetLevel` makes the bridge disable the keyer): fill without key on air, and a re-open without a
  keyer. The old setting is now written again and stays held; if that fails too, the keyer goes off and the output is released.
- Fixed: `disableKeyer()` dropped the card's answer. It now returns a `DeckLinkResult` (`@discardableResult`, so existing calls
  compile unchanged), and the bridge keeps a keyer whose `Disable` was refused marked on, so disable, release and close switch it off
  again before `DisableVideoOutput`.
- Fixed: the keyer was written whatever the pixel format and mode. `setKeyer` and `enableVideo` now refuse with `.unsupported`,
  before the card is touched, a keyer for frames other than 8-bit BGRA, for a mode the capability snapshot does not report as keyable,
  and for a device without that kind of keyer.
- Fixed: `enableVideo` wrote the SDI Level before the keyer, so a refused level write left BGRA fill enabled without its key. The keyer
  now comes first, the order verified on the card.
- Changed: the DeckLink discovery (hot-plug) is installed once, at first use, and kept until the process ends. Before, it was set
  up and torn down as outputs opened and closed, also inside a stall's re-open; MK Studio crashed on that pattern in its own
  engine. `mkdl_discovery_stop` now only removes the host's callbacks.
- Fixed: a `DeviceWatcher` (or any `mkdl_discovery_start`) started while an output was open heard none of the devices already
  attached, because the discovery was installed already. Attached devices now arrive once at every start, as documented.
- Fixed: `dlk-probe-keyer` (new in this release) waited for a replug by listing the devices ten times a second; it follows one
  discovery's events instead.
- Documented: `setKeyer` and `disableKeyer` belong to the owner thread, like the other settings.
- Changed: the default capture pool is computed from a byte budget per input instead of a fixed 12 (MK Wall T94: with 12, the driver's
  `AllocateVideoBuffer` was refused once per frame at 1080p60/50). The count is 20, lowered towards a 160 MB target per input but
  never below 16: 1080p 2vuy and v210 20 buffers, 1080p BGRA 19, 2160p 16 (the floor wins there, so 160 MB is a target, not a cap:
  16 2160p BGRA buffers are 531 MB of address space, of which only the buffers the driver touches become resident). `mkdl_input_set_pool_size` (2 to 64) still overrides it. The numbers are in
  one place (`kCapturePoolDefaultCount`, `kCapturePoolByteBudget`). Measured with `dlk-probe-pool` on a Recorder 3G (2026-11-22,
  300 s per size): the driver holds 13 buffers at 1080p50/60 in 2vuy and v210; 16, 20 and 24 had 0 refusals and 0 dropped frames,
  so the default is 16 + 4. Resident memory rose only 4 to 5 MB from 12 to 24 (untouched buffers are not resident). 2160p is not
  measured; its floor of 16 assumes a 4K driver keeps no more than the 13 a 1080p driver keeps (12 would be one short). `mkdl_input_default_pool_count` reports the computed value.
- Fixed: a same-geometry `mkdl_input_enable` while the driver still holds buffers of the current pool kept that pool, so the enable's
  first allocations met the old queue and failed with `E_OUTOFMEMORY` (0x80000002). It now starts a new pool generation (the old pool
  is retired until the driver releases it) and `poolChanged` fires; an app must fetch its buffers again there, as on a format change.
- Added: `mkdl_input_counters` gains `allocationRequests`, `reenableRefusals`, `poolBytes`, `driverHeldPeak` and `ownerHeldPeak`
  (appended at the end; the old fields are unchanged). They show how many buffers the driver and the owner hold at the peak.
- Added: `InputPoolChecks` (steady capture over a modelled driver look-ahead, re-enable with the old queue held, byte budget), with
  negative controls (an explicit pool of 12, `MKDL_INPUT_MUTATION_NEVER_RECLAIM`, the new `MKDL_INPUT_MUTATION_REENABLE_KEEPS_POOL`).
  The driver's look-ahead is modelled, not measured: the card decides it.
- Added: `scripts/setup-sdk.sh` and `scripts/setup-sdi-kit.sh` for a shared, read-only store of the SDK and of each kit tag
  (`~/Library/Application Support/MK SDI Kit/`), with `scripts/test-setup-scripts.sh` in `verify.sh` and in the hygiene workflow.
- Added: `dlk-probe-keyer`, a card probe that runs fill + key through `OutputSession` and `OutputGuard` (live level steps, an
  injected stall with one re-open, `disableKeyer` on air, a cable pull with a replug). Its engine (`DeckLinkKitProbes.KeyerProbe`)
  is checked over the fake SDK with negative controls before it meets a card.
- Added: `dlk-probe-pool`, a card probe that captures through the kit's own `mkdl_input_*` API and measures the capture pool: one JSON
  line per second with every counter (allocation requests and refusals, the driver's and the owner's peaks, pool bytes), then N
  re-enables of the same mode with no disable in between (MK Wall finding 64) with each HRESULT, a summary, and the card lock
  (`MK Locks/decklink/<persistentID>.lock`, flock) held for the run. Its engine (`DeckLinkKitProbes.PoolProbe`) is checked over the
  bridge's detached input with a modelled driver queue (pool 12 shows refusals, the default does not, re-enables answer S_OK), with
  negative controls. The model is not the driver: the card measures.
- Added to `DeckLinkKitTesting`: `FakeOutputBackend.failNextKeyerStep(_:hr:)` (a one-shot refusal of Enable, SetLevel or Disable)
  and `isVideoEnabled`.

An independent review of the whole release (Codex, 2026-11-20) found more; each fix again has a check that failed on the old code,
unless noted.

- Fixed: `enableVideo` on an output that is already enabled is refused with `BAD_STATE` before anything is touched (the bridge
  refused it already). The new keyer pre-check had cleared the held keyer there while the card kept keying, so the next re-open would
  have played fill without key.
- Fixed: when `SetLevel` and then the bridge's rollback `Disable` were both refused, the bridge marked the keyer off although the card
  could still be keying; a later disable, release or close now really calls the card.
- Fixed: the replay of attached devices to a late host called a cleared callback when the host stopped the discovery from inside an
  arrival (a crash). A failed `InstallDeviceNotifications` no longer leaves hot-plug off for the rest of the process. The replay runs
  on the calling thread and a device can arrive twice: documented at `mkdl_discovery_start` and `RealDeckLinkHost.startMonitoring`.
- Fixed: `onDeviceRemoved`, `onProfileChanging` and `onProfileActivated` are stored behind a short lock. The app sets them right after
  `open`, and a cable pull in that window read the plain closure on the driver's thread while the owner thread wrote it (a data race;
  `OutputGuard` sets them the same way on every re-open). `onCompletion` and the observer stay lock-free. No API change.
- Fixed: after `disableVideo()` or `releaseOutput()` the session dropped `onProfileActivated` and `onDeviceRemoved` until the next
  `enableVideo`, because the device's events passed the same gate as the frames (since 0.1.0). An app that disabled the output after a
  forced profile change, as it should, waited for the new profile for ever and kept the card. The device's events now have a gate of
  their own that only `close()` shuts. Found by MK Wall's review.
- Fixed: `OutputGuard.reopen(route:)` releases the new card's output when the route throws, instead of returning `.failed` with the
  output still enabled and the card busy (since 0.1.0).
- Fixed: `scripts/setup-sdi-kit.sh` removed a folder named by the caller's `TMP` environment variable, even with `--check`. Both
  setup scripts now use their own `mktemp` folders, rename atomically, check the store's SDK before replacing the kit's copy, check
  that the kit's tree is clean before running any of its scripts, keep the kit read-only on failure, and make a relative
  `MK_SDI_KIT_STORE` absolute.
- Fixed in `dlk-probe-keyer` before its first card session: it filled only one of its pool frames with the test picture; it counted
  a silent card as back on air after a replug; it took any failed re-open for a cable pull and could miss a fast replug; it gave the
  wrong verdict for `--disable-on-air` before a stall and for a second stall; it wrote to standard output from the driver's thread.
  Its discovery handlers no longer reach the probe object (no check could make the old capture fail reliably).
- Added: `dlk-probe-keyer --no-keyer` runs the same session (stall with one re-open, cable pull and replug) on a card that cannot key,
  such as an UltraStudio Monitor 3G.
- Fixed, found on the card (UltraStudio Monitor 3G, Desktop Video 16.5, 2026-11-22): a Thunderbolt cable pull sends no
  `DeckLinkDeviceRemoved` at all, not even to the raw SDK, while the replug sends `DeckLinkDeviceArrived`. `dlk-probe-keyer` waited
  for the removal and missed the replug; it now takes a re-open that answers "no device" as the removal, logs `device-gone` and waits
  only for an arrival after the stall. (The driver also sends its own arrival for each attached device a few milliseconds after the
  discovery is installed, which can come after on-air; the second card run took that one for the replug.)
- Added: `DeviceWatcher.deviceGone(_:)`. Call it when an open or re-open answers "no device" (`isNoDevice`): the device leaves
  `devices` and `onRemoval` runs once. Without it a pulled device stayed listed until the replug, because the driver reports no
  removal. An arrival of a device that is still listed is an update, not proof of a replug (the driver's own first arrival can come
  late). `FakeDiscovery.reportsRemovals` and
  `FakeDeckLink.announcesRemoval` model the silent pull in your own tests.
- Fixed in the checks: the pool stress check waited for a total that was already reached after the first cycle, and the gate-drop
  check needed the driver's thread to win a race; both passed or failed by thread timing. Each cycle now waits for fresh completions
  (with a negative control), and the drop is made deterministic. Added for that: `OutputSession.callbackGateIsOpen` (read-only, for
  checks and diagnostics) and `FakeOutputBackend.deliverOneCompletionNow()`.
- Documented: the bridge takes one short pool mutex per scheduled and per completed frame; there is no Swift-side lock or queue hop.
- Changed: `.claude/` is git-ignored.

A second independent review (Codex, 2026-11-22) covered everything after the first one. Each fix has a check that fails on the old
behaviour (a negative control that switches it back on); races are forced in a fixed order through debug hooks, not left to timing.

- Fixed: a capture buffer could be handed to two frames at once (since 0.1.0). When the owner released a picture at the same moment as
  the driver dropped its last reference, both could decide to free the buffer; the allocator could claim it in between, and the
  second free let it out again. Each pool buffer's state (driver references, owner holds the picture) is now one atomic word, and
  exactly one release frees it. In 0.1.6 the same pair could also miss each other and leave a buffer claimed for good.
- Fixed: the driver's last `Release()` of a buffer read and wrote it after publishing "no references", while a busy re-enable could
  already free that retired pool. The final atomic operation is now the last access. `mkdl_input_counters_get` reads the pool under
  its lock, and an idle retired pool is freed by the owner's next enable, disable or counters call (never from the driver's thread).
- Fixed: `driverHeldPeak` counted only the current pool; it now counts the driver's buffers over the current and the retired pools (a
  sample: when the pool lock is busy, that sample counts the current pool only).
- Fixed in the detached driver model (checks only): the enable's buffers are the simulated driver's queue instead of being counted
  twice, and `mkdl_input_debug_simulate_driver` answers -1 on an input whose first enable failed. Added
  `mkdl_input_debug_release_step`, `mkdl_input_debug_pool_count` and the mutations 6 to 9.
- Fixed: a device event (cable pull, profile change) that a backend delivered after `close()` and the last release of an
  `OutputSession` read the session's gate through the freed session. The event closures now hold the gate themselves. (The real
  bridge unsubscribes in `close()`; the fake SDK did not.)
- Fixed: replacing or clearing `onDeviceRemoved`, `onProfileChanging` or `onProfileActivated` destroyed the old closure under the
  session's internal lock, so an app object whose `deinit` read one of them could trap or hang. The old closure now goes after unlock.
- Fixed: `DeviceWatcher.deviceGone` was undone by an arrival that was already queued, such as the driver's late first arrival: the
  device came back into `devices` and `onArrival` ran for it. Such an arrival is now ignored; a real replug still lists the device.
- Fixed: a late removal with ID 0 for a device the app had reported gone removed another attached device (the "only device left"
  fallback). `DeviceWatcher.unmatchedRemovals` is read under the lock.
- Fixed in `dlk-probe-pool`: the `--out` file is created only once the card lock is held, so a second run on a busy card (exit 9) no
  longer empties the first run's log; a re-enable cycle stops at its first failed step, logs `failedStep`, and counts as OK only when
  pause, enable, flush and start all succeeded (a refused flush or start gave exit 0 before); the audio queue is drained every 50 ms
  instead of once a second, which dropped about 26 blocks a second on a healthy 50p input.
- Fixed in `dlk-probe-pool` and `dlk-probe-keyer`: `--seconds`, `--stall-after`, `--replug-wait` and `--reenable-count` refuse
  non-finite numbers and anything above 7 days (10,000 for the count) with exit 2. `--seconds 1e100` trapped after capture had
  started, and `--replug-wait inf` waited for ever.
- Fixed in `dlk-probe-keyer`: an arrival delivered while the failing re-open ran was taken for the replug even when the device was
  not back (refined by the third review, below). A re-open that answers NO_RUNTIME (0x80FF0002) is a failure of its own (exit 8)
  instead of a wait for a replug. `DeckLinkError.isDeviceGone` is unchanged.
- Note for C clients: `mkdl_input_counters` grew at its end (0.2.0). Code compiled against an older header and linked to this bridge
  passes a smaller struct; rebuild it from source (SwiftPM does).

A third review (Codex, 2026-11-24) checked those fixes and found more, in the same way verified by checks that fail on the old code.

- Fixed: a retired capture pool could be freed while another thread still used it (since 0.1.0). The driver's allocation, the
  owner's `mkdl_input_buffer_release` (often from a render thread or inside `reclaim`), the pool getters and the frame callback load
  the pool pointer; a re-enable with another frame size (after `formatChanged`) freed the old pool at once. A counter of calls in
  flight now keeps a retired pool until no call is inside; it is then freed by the owner's next enable, disable or counters call.
- Fixed: `mkdl_input_close` could delete the input while a driver allocation had just loaded it. Close now waits until the calls
  already inside have left (they are short). Do not call close from inside an input callback (it was never allowed; refused since the fourth review, below).
- Fixed: the driver's reference count used 16 bits and 65,536 outstanding references carried into the owner's bit. It is 31 bits now.
- Fixed (checks only): `MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE` switched the handshake of every input in the process; it now binds
  only the pools made on that input while it is set. The detached driver model drops the old generation's queue on a re-enable, and
  `mkdl_input_debug_simulate_frame` needs an enabled input. Added pause gates, destroy counters, `mkdl_input_debug_slot` and the
  mutations 10 to 15. `mkdl_input_debug_pool_count` answers 0 for a real handle.
- Fixed: `DeviceWatcher.deviceGone` for a device not listed yet (its first arrival still queued) kept no cutoff, so the queued
  arrival listed the unplugged device. The cutoff is now kept for it too.
- Fixed: `DeviceWatcher.deviceGone` queued `onRemoval` after releasing its lock, so a replug in between reached the app as "arrived,
  removed" while `devices` listed the device. The removal is queued under the lock, and arrivals are stamped and queued in one step:
  callbacks come in the order of the state.
- Fixed: `DeviceWatcher` keyed its gone state by persistent ID only, so two devices with ID 0 shared it. It is keyed like `devices`
  (ID, or model and name for ID 0). A removal with ID 0 while several devices are pending as gone is counted in
  `unmatchedRemovals` and consumes none of them.
- Fixed in `dlk-probe-keyer`: a fast replug whose arrival came while the failing re-open still ran was thrown away, and with no
  further event (Desktop Video 16.5 over Thunderbolt sends only that one arrival) the probe waited out `--replug-wait` with the card present. When an
  arrival came in that window and the device is listed again (one listing, with the output closed), that arrival is the replug.
- Fixed: `KeyerProbe.run()` called directly accepted infinite or NaN times (on air for ever, or a trap); `dlk-probe-output` and
  `dlk-probe-capture` accepted `--seconds inf` and never ended. All refuse with exit 2 now.
- Checks: each owner-side purge (enable, disable, counters) has its own negative control; the dead-session control covers each of
  the three device-event closures; the audio-drain check runs the timed wait; the command-line checks require the parser's own
  message. The 3840x2160 v210 pool size in the header is 354 MB (it said 358).

A fourth review (Codex, 2026-11-24) checked the third round and found more, fixed in the same way.

- Fixed: `mkdl_input_close` called from inside one of the same input's callbacks (frame, reclaim, poolChanged, formatChanged) waited
  for its own call. It is now refused: an os_log fault, and the input stays open for the owner's close. The header states the close
  contract: the owner thread, after every other user of the handle has stopped, never from a callback.
- Fixed: `mkdl_input_debug_checksum` (it accepts a real handle) and the detached simulation calls walked a pool without the in-flight
  guard, so a re-enable could free it under them. `mkdl_input_debug_release_step` decides per requested generation, and
  `mkdl_input_debug_slot` op 3 stops at zero references. Mutations 16 to 19, pause point 4, close counters and a close wait bound
  for the checks.
- Fixed: a repeated `DeviceWatcher.deviceGone` for the same pull moved the cutoff past a replug already queued and lost the only
  arrival. The first cutoff is kept.
- Fixed: `DeviceWatcher.deviceGone` for a device not listed yet left no pending removal, so its late ID-0 removal removed the one
  other listed device. It is pending like a listed one now.
- Fixed: `DeviceWatcher` callbacks kept their order only on a serial queue. They now go through a private serial queue that targets
  the supplied one; the initializer is unchanged.
- Fixed in `dlk-probe-keyer`: the discovery published the event sequence and the arrival in two steps, so a read in between lost the
  only arrival of a fast replug. The three numbers are published and read together, and only an arrival inside the failed re-open
  asks for the listing.
- Checks: the audio drain check feeds audio and requires every block consumed and none dropped; the command-line number checks run
  without `--device`, so a parser regression can never reach a card; the watcher ordering control and the observer detach control
  (v0.1.1) require the bad effect itself, and the detach check holds an SDK thread inside the observer instead of relying on timing.
  The help texts use the placeholder PersistentID 0x12345678.

A fifth review (Codex, 2026-11-24) of the fourth round found three more, fixed in the same way.

- Fixed: the close guard saw only the innermost callback, so X's close from Y's callback nested under X's proceeded (a self-wait, or
  X freed under its own enable). `mkdl_input_close` is now refused from inside any capture callback of any input. The callback
  scope uses a fixed lock-free table instead of `thread_local`, whose first touch on a new driver thread allocates (against the
  callback rule). `mkdl_input_debug_callback_slots_full` and mutation 20 for the checks. A scope that finds no free slot in
  its one pass (above 32 callbacks at once, or near 31) is counted and not recorded.
- Fixed: a repeated `DeviceWatcher.deviceGone` after the driver's own removal event had consumed the pending entry moved the cutoff
  over a queued replug and lost it. A cutoff alone now marks a pull as already reported.
- Changed: the `DeviceWatcher` callbacks run on a private serial queue that targets the supplied one, so `queue.sync {}` is no
  longer a fence for them, and work the app submits to `queue` itself is not ordered against them. The checks use a package-only
  fence; no public synchronous fence is offered (one called on the target queue, such as the main thread, would never return).
- Fixed (checks): the two watcher ordering checks lost their own failures (a `defer` wrote the outcome after `return` had copied
  it), so they could not fail; their controls now require the check's failure and the overlap that the scenario forces.
- Checks: every bridge, watcher and probe negative control requires the exact bad effect (setup failure, a missed window or a
  missing callback is "not exercised" and fails); check workers are joined before their input is closed; the slot check no longer
  leaks its pool; the observer detach check uses a check-only `OutputSession.detachDrainProbe` instead of a timing window.

Issues found by MK Wall's audits of rc1 (K1 to K12, 2026-11-25), fixed in the same way (a check that fails first, a mutation that
brings the old behaviour back). All new API is additive; the existing calls keep their signatures.

- Fixed (K1): after `OutputGuard.reopen` the fresh session registered its device events before it had the app's handlers, so a
  cable pull or profile change in that window was lost. The handlers are in place before the events are registered.
- Added (K1): during a re-open the old session's events reached the same handlers as the new one's. Every session has a
  process-unique `OutputSession.generation`; `onDeviceRemovedTagged`, `onProfileChangingTagged` and `onProfileActivatedTagged`
  also pass the generation of the session that raised the event, and `OutputGuard.sessionGeneration` (lock-free, safe inside a
  handler) is the session the guard serves. It moves at the start of `reopen`, so an event with another generation is the old
  session's and can be dropped.
- Added (K2, K10): `DeviceWatcher.arrivalStamp` and `deviceGone(_:observedBefore:) -> Bool`. The app reads the stamp before its
  presence lookup; the cutoff is that stamp, never "now", so an arrival stamped after it is never dropped. When an arrival of the
  device stamped after it is queued or delivered, the call is stale, changes nothing and answers false; true means an `onRemoval`
  was queued. `deviceGone(_:)` is unchanged.
- Added (K4, K10): `DeviceWatcher.onArrivalEvent` with `DeviceArrival { info, busy, stamp }`, called right after `onArrival`.
- Fixed (K3): a scoped snapshot with a PersistentID filter dropped a device whose ID read failed, and a failed iterator step ended
  the list as a valid shorter one. The device stays in the document (its `identity.persistentID` a failed query), and an iterator
  failure is an error (`DLKEngineDeviceSnapshotJSONWithStatus`, `MKDL_E_ENUMERATION_FAILED`); the display-mode and profile lists
  become failed queries. `RealDeckLinkHost.devicesResult()` and `outputRefreshResult(...)` return the failure and the entries the
  model cannot decode; `devices()` and `outputRefresh` are unchanged (their limit is documented).
- Fixed (K12): `mkdl_output_open` and `mkdl_input_open` answered `MKDL_E_NO_DEVICE` when the device list could not be read to the
  end, so an app reported an attached card as gone. They answer `MKDL_E_ENUMERATION_FAILED` (`DeckLinkError.isEnumerationFailed`)
  then, and also when a device in the list could not be identified (it may be the one asked for). `NO_DEVICE` only after a complete
  list in which every ID was read. The end of a list is `S_FALSE`, as the SDK documents it.
- Fixed (K5, K11): an arrival read the PersistentID twice (callback and snapshot), and the two could differ. It is read once: the
  snapshot's when readable, else the callback's. The host and the JSON (`identitySource`) get that one ID (the removal reports
  its own read since round 14, see "An eleventh review"). Swift: `startMonitoring(onArrivedDetailed:onRemoved:)`, `RealDeckLinkHost.Arrival`, `ArrivalIdentitySource`.
- Fixed (K6): `mkdl_input_enable` answered `MKDL_E_UNSUPPORTED` on a pulled card. It answers `MKDL_E_NO_DEVICE` when the mode read
  fails and the device no longer answers a read of its own PersistentID, or after the new `mkdl_input_mark_gone`. A mode the card
  does not have stays `UNSUPPORTED`.
- Fixed (K7): `mkdl_input_counters_get` read the audio queue and `audioEnabled` without a lock while enable and disable wrote them.
  Both sides take a new audio lock (not on the frame path).
- Checks (K9): a fake device iterator whose `Next` fails at a chosen step, fake devices whose PersistentID read fails, hub hooks
  for one fake arrival and removal, a detached mode-read failure, pause point 5 and input mutations 21 and 22.

A seventh review (Codex, 2026-11-25) of those fixes found more, fixed in the same way.

- Changed: the round-7 handlers `onArrivalEvent`, `onDeviceRemovedTagged`, `onProfileChangingTagged` and
  `onProfileActivatedTagged` are `@Sendable`, so a Swift 6 app cannot install a main-actor closure that would trap on the driver's
  thread. The released untagged handlers keep their types.
- Fixed: `DeviceWatcher` read `onArrival`, `onRemoval` and `onArrivalEvent` on the delivery queue while the owner could replace
  them. They are stored under a lock and copied before each call; no lock is held while the app's code runs.
- Fixed: a repeated `deviceGone(_:observedBefore:)` for a card that is not listed kept the first cutoff, so a queued arrival of the
  old attachment listed it again. This variant moves the cutoff up to the newer observation.
- Fixed: the staleness test of `deviceGone(_:observedBefore:)` looked only under the key the app used. An arrival is also recorded
  under its model and name, so ID 0 + fallback and the real ID see each other's arrivals; an arrival whose capabilities did not
  decode is still stamped under its callback ID.
- Fixed: `OutputSession.open` by ID 0 + fallback resolved through the lossy `devices()`, so a failed device walk became
  `NO_DEVICE`. It uses the new `OutputBackendFactory.attachedDevicesResult()` (a default wraps `attachedDevices()`): a failed walk,
  or an entry that cannot be identified and may be the card, is `MKDL_E_ENUMERATION_FAILED`.
- Fixed (superseded in round 14: the hub keeps no record): the hub's announced identity did not survive every path. A replay updates it, a successful read of 0 is a read, an
  announcement from a successful read wins over the removal's own read, one from failed reads gives way to it.
- Fixed: `mkdl_debug_hub_fake_device_arrive` / `_remove` do nothing outside fake mode, and the fake removal no longer reads the
  held stand-in as an `Output`. An iterator step that answers `S_FALSE` together with an item releases the item.
- Fixed: after `mkdl_input_mark_gone`, enable answers `NO_DEVICE` before it judges the pixel format; enable no longer holds the
  audio lock across the attribute query and `EnableAudioInput`.
- Added: `DeviceCapabilities.outputModesQueryFailed` / `inputModesQueryFailed` tell a failed display-mode query from a device
  without modes. The arrival document is decoded once on the driver thread.
- Docs: a `false` from `deviceGone(_:observedBefore:)` means look again with a fresh stamp, not "attached"; a handler that defers
  work to the owner carries the generation and compares again right before acting.
- Checks: the K1 events fire inside `registerEvents`; a failed open in `reopen` must restore the old generation; the event-stamp
  check queues two arrivals; display-mode and profile walk failures; every round-7 and round-8 control requires its exact failure.

An eighth review (Codex, 2026-11-25) found more, three of them older than round 7, fixed in the same way.

- Fixed (older): an ID-0 open by model and display name opened the FIRST output that reads ID 0, so with two such outputs the
  program picture could go to the other card. The new `mkdl_output_open_identity` selects by ID, model and display name in one
  complete walk (exactly one match opens; an unreadable name, ID or two matches are `MKDL_E_ENUMERATION_FAILED`); the real factory
  uses it (`OutputBackendFactory.openOutputByIdentity`, default nil), and `OutputSession.open` refuses a session whose identity is not
  the one asked for. `mkdl_output_open` is unchanged.
- Fixed (older): a capture channel change freed audio samples the writer still held from `mkdl_input_audio_peek`, and its
  `mkdl_input_audio_release` consumed the new queue's first block. The replaced queue is retired and freed at disable once no block
  is held; a release applies to the queue the block came from; the frame path, peek and wait load the queue pointer once.
- Fixed: replacing a `DeviceWatcher` handler released the old closure under the handler lock, so a closure whose owner's deinit
  set another handler deadlocked. It is released after the unlock.
- Fixed: a second pull reported with a newer observation recreates the pending removal, so its ID-0 removal no longer evicts
  another card; cutoffs, pending removals and arrivals use one identity (the real ID and the model/name key) everywhere.
- Fixed: the hub replay recorded a device after the host had stopped inside the previous arrival; a removal now forgets every entry
  announced under its ID (one card seen through two interface objects); the fake hooks hold the hub lock from the mode check on and
  never touch a live hub. (The removal's forgetting is moot since round 14.)
- Changed: `DeviceSnapshot.decode` decodes once; `RealDeckLinkHost.Listing` has a public initializer.
- Checks: exact failures everywhere the review named (K1 reopen fired, K12 exact old HRESULT, identity sequences, stamp arrays);
  pause point 7 at the `EnableAudioInput` call; input mutations 25 and 26; failed input-mode fixture.

A ninth review (Codex, 2026-11-25) found the watcher rules still fragile, so the watcher was simplified (owner's decision,
2026-11-26) instead of patched again; the pending-removal rules described in the blocks above no longer exist.

- Changed: `DeviceWatcher` keeps one identity per card (the PersistentID, for ID 0 the model and display name) with two maps: the
  last stamped arrival and the cutoff per card. No pending-removal set and no model/name cross-key matching. An ID-0 removal
  event removes a card only when exactly one listed card has ID 0. `deviceGone(_:observedBefore:)` is stale (false, nothing
  changes) when an arrival of the card was stamped after the observation; otherwise it moves the cutoff up and removes a listed
  card (true). `deviceGone(_:)` keeps the first cutoff on a repeat. `resolveRemoval` is unchanged but no longer used by the watcher.
- Added: `DeviceWatcher.isReportedGone(_:)`: not listed, reported, and no arrival stamped after the report. The app's lookup loop
  stops on a found card, a true `deviceGone(observedBefore:)` or a true `isReportedGone` (SDI-GUIDE "Hot-plug").
- Mutation cases of rules that no longer exist are kept as documented no-ops, so code that names them compiles.
- Fixed (round 10): an ID-0 open accepted a card whose display name could not be read (`DeviceCapabilities` puts the model name
  there): such a card cannot be verified, it is closed and the open answers `MKDL_E_ENUMERATION_FAILED`
  (`DeviceCapabilities.displayNameRead`, `DeviceID.init?(_ capabilities:)`). A snapshot of the opened card whose PersistentID
  cannot be read is `ENUMERATION_FAILED` too (it was `UNSUPPORTED`); a transient read refuses a correct card, a retry works.
- Fixed: the Swift fallback of the ID-0 open (a factory without `openOutputByIdentity`) answers like the C selector: only ID-0
  entries are candidates, twins and unresolved entries are `ENUMERATION_FAILED`. Names compare canonically in C and Swift (a
  composed and a decomposed "é" are the same name).
- Fixed (older): capture audio queues are reference counted: `mkdl_input_audio_peek` holds its queue until release,
  `mkdl_input_audio_wait` for its whole sleep, the frame push while it pushes; a replaced queue is freed when its last reference
  goes. The frame path stays lock-free. Pause points 8 to 10, input mutation 27.
- Fixed (records superseded in round 14): the hub remembers what it announced by COM identity (`QueryInterface(IUnknown)`), a failed read never replaces a
  successful announcement, and a fresh arrival of an ID drops older entries of it. No public debug hook or mutation alters a hub
  with a live discovery.
- Checks: the C K12 controls require the exact old `NO_DEVICE`; hub controls require their arrival prerequisite and never credit a
  timeout; the K1 control counts an event only after the handler ran.

A tenth review (Codex, 2026-11-26) still found unsafe paths; round 11 removes them instead of patching them (owner: "fix
everything", 2026-11-26).

- Changed: `DeviceWatcher` never lists or announces an ID-0 arrival whose display name was not read (the model name that stands
  in for it can be another card's real name); it is counted in `unidentifiedArrivals`, an undecodable arrival in
  `undecodedArrivals`, and neither is stamped. `DeviceInfo.id` is an identity only when `DeviceID(capabilities)` is non-nil.
- Changed: an ID-0 removal event never removes a card (it cannot be attributed); it is counted in `unmatchedRemovals`. An ID-0
  card leaves the list through `deviceGone` or a removal with its real ID.
- Changed: `device(_:)`, `deviceGone`, `isReportedGone` and the stored state use one key; an ID-0 request never returns a card
  with a real ID. `deviceGone(_:observedBefore:)` is also stale while an arrival of the card is stamped but not delivered yet.
- Changed: an ID-0 output opens only through the identity selector, which holds the selected object through the open. A factory
  without `openOutputByIdentity` refuses an ID-0 request (`MKDL_E_ENUMERATION_FAILED`) before it opens anything; the Swift
  two-call fallback is removed. `FakeDeckLink` has an identity open for its ID-0 device.
- Changed: names compare byte-literally (UTF-16 code units) in C (`CFStringCompare` without flags) and Swift: two canonically
  equivalent spellings are two names (no twins, no cross-match). This replaces the canonical rule of round 10.
- Fixed (superseded in round 14: no records, no held objects): the hub owns a reference on the `IUnknown` it keys each announced card by (taken when stored, released when the entry is
  dropped), so a freed card's address cannot be reused by another card that is then reported under the old ID.
- Changed: one process-wide latch (undecided, check, real, set by one compare-and-swap) replaces the per-hook live-hub guards.
  The first hub debug hook (`mkdl_debug_*` hub hooks, `DLKEngineSnapshotSetMutation`, `DLKEngineSnapshotFakeIteratorBegin`) puts
  the process in check mode; a real discovery puts it in real mode, where every such hook does nothing. In check mode
  `mkdl_discovery_start` answers `MKDL_E_BAD_STATE`. `mkdl_debug_hub_simulate_live(2)` and `mkdl_debug_hub_end_stand_in_live`
  are retired (the symbols stay).
- Fixed: a second `mkdl_input_audio_peek` while a block is held returns that same block again, so the first samples stay valid
  until `mkdl_input_audio_release` (input mutation 28). The current audio queue is published `memory_order_seq_cst`.
- Checks: watcher removal controls count the removal event; selector controls report the index really opened; hub controls
  count the removal, require the final re-arrival, use the semaphore result, and run each live-guard control in a fresh process
  (the check binary re-runs itself for the latch checks).

An eleventh review (Codex, 2026-11-26) found three production defects left; round 12 fixes them, and rounds 13 and 14 fix what
the twelfth and thirteenth reviews found in those fixes.

- Changed: `DeviceWatcher.arrivalStamp` is the delivered watermark: the stamp of the latest arrival already applied to `devices`
  and `device(_:)` (set before the handlers run, also for an arrival the cutoff drops; inside `onArrival` / `onArrivalEvent` it
  equals the arrival's stamp). `deviceGone(_:observedBefore:)` is stale (false, nothing changes) exactly when the card's latest
  stamped arrival is above the app's stamp, so an arrival delivered between the app's lookup and its report is never removed. The
  round-11 per-card delivered stamps are gone. Retry (round 13): on false with `isReportedGone` false, always schedule a retry
  after a short delay (an `onArrivalEvent` may only make it sooner) and repeat the same kind of lookup (after a failed open, open
  again: `device(_:)` can list a card the driver announced late although it is unplugged). Added `DeckLinkError.isNoDevice`
  (exactly `MKDL_E_NO_DEVICE`): use it before `deviceGone`, not `isDeviceGone`, which also takes `MKDL_E_NO_RUNTIME` (a failure
  to list at all). A listed card is never proof of presence: an arrival after the loop stopped can be the old attachment's late
  announcement, so open the card before using it and, when that open answers `isNoDevice`, run the loop again with a fresh stamp.
- Fixed: `DeviceID.Fallback` (and so `DeviceID`) compares and hashes model and display name by UTF-16 code units, so two cards the
  watcher lists separately never have equal IDs. This changes released equality only for canonically equal but different spellings.
- Changed (round 14 replaces the hub records of rounds 8 to 13, each of which a later review showed could report a removal under
  the wrong card or lose it): the hub keeps no record of what an arrival announced and holds no device object. A removal reports
  its own read of the device's PersistentID, else 0; outputs still match by COM identity or by that ID. The watcher never removes
  on 0, so a card whose leaving read fails stays listed until the app reports it gone (`deviceGone`). Displaced references were the
  only releases deferred past the hub lock; temporary references and the C discovery callbacks still run under it, as documented.
- Fixed (round 15, a fourteenth review): `OutputSession.setConnector` and the SDI level write threw `MKDL_E_NO_DEVICE` for any
  failed configuration open, so a guard re-open that opened an attached card and then failed to apply its held connector read as
  "no device". They throw the bridge's own answer (`MKDL_E_BAD_STATE` for a closed session). `dlk-probe-keyer` no longer takes a
  removal with ID 0 for its card's (it names no card). `OutputSessionMutation.configFailureIsNoDevice` and
  `KeyerProbeMutation.zeroRemovalIsOwn` restore the old rules for the checks.
- Fixed (round 16, a fifteenth review and a diagnosis): `OutputGuard.reopen` returned a NO_DEVICE thrown by the app's route (for
  another device it opened) unchanged, so an app following the retry contract reported the attached card gone; it comes back as
  `E_FAIL` (call "re-open route", the original in the note). `OutputGuard` counted a completion before it stored its time, so a judge
  in between could take a healthy start's first completion with the time 0 and report a false `completionsStopped` (spending the one
  re-open on air); the time is stored first and the counts are published and read with release/acquire. The guard check of a stop
  waits 30 s instead of 3 s (a 3 s window was missed once by starvation at background priority, 1 of 4 runs; two diagnoses agreed the
  guard stayed armed). New check hooks `OutputGuard.completionCountedProbe`, mutations `countsBeforeCompletionTime`,
  `routeNoDeviceIsGuardedCard`.
- Fixed (round 17, a sixteenth review): after a route's NO_DEVICE the guard opens its own card once by identity; when that open
  answers NO_DEVICE, `.failed` carries it, so a guarded card pulled during the route is not left listed (otherwise the round-16
  `E_FAIL`). A merge that records a recovery wakes the `.ownDeadline` thread, so an app reading `counters` can no longer make it
  sleep through resumed playback and the next stall. The deadline thread takes its judging time before its merge, so a delay in
  between cannot report a healthy output stalled. The last completion time only moves forward, for backends whose completion
  callbacks are not serialized. Check hooks `threadAfterMergeProbe`, `completionBeforeTimeStoreProbe`; mutations
  `routeNoDeviceSkipsGuardedCheck`, `recoveryMergeDoesNotWake`, `judgesAfterMerge`, `lastCompletionTimeMayGoBack`.
- Fixed (round 18, a seventeenth review): the guard's presence open after a route's NO_DEVICE ran beside its fresh session on the
  same card, whose profile and frame callbacks the probe's registration and close could clear; the fresh session is closed first
  (`session` is then closed, as after a failed open). The deadline thread called the app's `KitClock.now` with the guard's lock
  held, so a clock that read the guard deadlocked it and the owner's shutdown; the clock is read before the lock. Mutations
  `presenceCheckBesideOpenSession`, `clockUnderLock`; `FakeOutputBackend.isClosed`.
- Fixed (K13, MK Wall): an arrival whose PersistentID no read gave (identity source "none"; the snapshot then carries 0) was listed
  by `DeviceWatcher` under ID 0, so a later `deviceGone` for its real ID could not remove it and the card could be listed twice. It
  is no longer listed, announced or stamped; the new `DeviceWatcher.unreadIdentityArrivals` counts it, so the app can look again. A
  card whose ID was READ as 0 keeps the round-11 rule. `DiscoveryBackend` gains `start(onArrivedDetailed:onRemoved:)` (with a
  default that forwards to the old `start`, source nil, old behaviour); `FakeDiscovery.plug` takes an optional `identitySource`;
  mutation `listsUnreadIdentityAsZero`.
- Changed (K14, MK Wall): a `skipBusy` snapshot says which direction another process uses and keeps the free one. Each device
  carries `busy`, the probe as a query (word 0 to 3: bit 0 capture, bit 1 playback). Busy in capture only keeps the output side
  (attributes, display modes, keyer); busy in playback only keeps the input side (never under `outputOnly`); busy in both is
  identity and busy word only, as before; a direction is kept only on a card that reports full duplex (round 20). Profiles,
  configuration and the rest of the status stay unread on any busy device. `Listing.busy`, `outputRefresh`'s busy set and the
  arrival's `busy` keep their released meaning, "another process uses this card" (any busy state but free, round 20): read
  `DeviceCapabilities.busy` and the sides present for the direction. Only bits 0 and 1 of the word are video (the SDK's serial-port
  bit 4 is ignored); `DeviceCapabilities.busyWord` keeps the raw word. Swift: `DeviceBusyState`, `DeviceSnapshot.Device.busy` / `.busyState`, `DeviceCapabilities.busy`.
- Fixed (K15, MK Wall): a failed busy probe (status interface refused or the busy read failed) in a `skipBusy` snapshot gave the
  full row, like a free card. It reads as `.unknown`: identity only, no output-mode matrix, listed in `Listing.busy` and
  `outputRefresh`'s busy set; `DeviceCapabilities.busy == .unknown` tells it from a really busy card. Mutations
  `DLK_SNAPSHOT_MUTATION_BUSY_DROPS_ALL` (512), `DLK_SNAPSHOT_MUTATION_FAILED_PROBE_IS_FREE` (1024); check hook
  `DLKEngineDeviceSnapshotFakeBusyJSON`.
- Fixed (round 20, an eighteenth review): K13's counter missed the real bridge arrival (its capabilities do not decode, so it was
  counted as undecoded): the identity source is checked first. The K14 changes to the released busy flag, half-duplex cards and the
  serial bit are folded into the K14 entry above. `OutputGuard`'s deadline thread honours a shutdown that woke it before it calls the
  app's `KitClock` (round 21 makes the general rule a contract: `KitClock.now` must not wait for another thread). `FakeDiscovery.plug(_:busy:)` is back as its own
  method. Mutations `checksDecodeBeforeIdentity`, `clockBeforeQuitCheck`, `RealDeckLinkHost.wrongBusyFollowsKeptSide`,
  `DeviceBusyState.wrongSerialBitIsVideo`, `DLK_SNAPSHOT_MUTATION_IGNORES_DUPLEX` (2048), `DLK_SNAPSHOT_MUTATION_SERIAL_BIT_IS_VIDEO`
  (4096); check hooks `DLKEngineDeviceSnapshotFakeBusyJSON2`, `OutputGuard.threadParkingProbe`.
- Fixed (round 21, a nineteenth review): a busy arrival of a card the watcher lists kept the cached busy state, so `device(id)` said
  free while the event said another process captures; the busy state and word now follow the latest arrival (the rest of the cached
  capabilities stays), both as they came, nil included (a backend without the probe, round 22), so a busy card is never left `.free`.
  `DeviceCapabilities.busy` / `busyWord` are `var`. Documented: `KitClock.now` must return without waiting for
  another thread, because `OutputGuard` calls it on the deadline thread that `shutdown()` waits for. Mutation
  `busyArrivalKeepsStaleState`; `FakeDevice.init(capabilities:snapshot:)`.
- Fixed (2026-11-29): `dlk-probe-output` ran late to the end of most card runs (4 of 5, from about 27 s) while the kit's
  `OutputSession` under the same load stayed on time. With the Monitor 3G's minimum preroll of 1 it kept only 2 frames ahead (40 ms
  at 50p) and never re-timed, so one hiccup left every later frame late. It now keeps at least 3 (the kit's rule) and, after a late or
  dropped completion, schedules the next frame `depth` frames after the card's playback time (`retime` event); the silence follows
  the frame's display time. Checks: a modelled schedule with a 5-frame stall, negative controls for the old depth and no re-timing.
  Reviewed by Codex (27, approved). Card run 2026-11-29: 63 s, 3149 completed, 0 late, 0 dropped, 0 retimes.
- Fixed (2026-11-29, card run 2026-11-28): after a same-mode re-enable of a running input with no disable, every captured frame was
  foreign and none reached the owner (Recorder 3G: 243 in 5 s; 960 in 20 s on 2026-11-22). Such a re-enable starts a new pool
  generation (MK Wall finding 64), but the driver keeps filling the buffers it took from the retired pool. The frame callback and
  `mkdl_input_buffer_release` now also find a buffer of a retired pool with the current geometry (up to 32 pools are kept for this
  lookup; a pool that does not fit is added when an entry is free). Such a frame comes with the RETIRED generation and its own
  `buffer`: `mkdl_input_buffer(poolIndex)` is current-pool only. The purge takes a pool out of the lookup before it may be freed and
  allocates nothing. Checks: a driver model that keeps and cycles its buffers (`mkdl_input_debug_set_driver_recycles`), negative
  controls 29 (current pool only) and 30 (release ignores a retired generation); mutation 14 now models the real driver and is a check,
  not a negative control. Reviewed by Codex in four rounds (23-26).
- Fixed (2026-11-29): the probe command-line checks read a tool's standard error only after it exited; a tool blocked in `write()`
  of its usage text, and 18 checks timed out at 10 s. Standard error is now read while the tool runs.
- Fixed (2026-11-29, found by MK Wall): `scripts/check-decklink-sdk.sh` reported pinned SDK files as "unexpected file not in the
  pin". Under `pipefail`, `printf … | grep -q` returned the writer's SIGPIPE (141) when grep exited at its first match (100 of 100
  runs here, a different set each run). The check, `setup-sdk.sh` and the script tests now use herestrings (0 of 50 after).
- Checks: the install gate is exercised through `mkdl_discovery_start` itself (with SDK discovery forbidden); the counted fake never
  reuses an owned slot. New check-only hooks `mkdl_debug_hub_lock_held`, `mkdl_debug_hub_forbid_sdk_discovery`;
  `mkdl_debug_hub_counts(2)` and `(10)` answer 0 since round 14 (no records); the hook mutation bits that acted on records are
  documented no-ops.
- Fixed: `FakeDeckLink`'s identity open answers an ID-0 card with an unread display name with `MKDL_E_ENUMERATION_FAILED`, like the
  C selector. `OutputSessionMutation.fallbackMatchesNamesOnly` is back as a documented no-op.

### Known limits

- A Swift capture session, `OutputSession.warmUp` and the stored input connector are not built yet (they answer `.unsupported`).
- Internal keying, keyer level ramps, and a stall with the keyer on have not been tested on a card.
- Tested on three UltraStudio models only; see "Tested hardware" in the README.
- `DeviceWatcher`: a removal event for a device's previous attachment that arrives after the same device was plugged in again
  removes the replugged device (same ID). An ID-0 removal event never removes a card, so a card whose removal reads ID 0 stays
  listed until the app reports it gone. An ID-0 card whose display name cannot be read is never listed. A card announced once as ID 0
  and once with a real ID is two cards. Desktop Video 16.5 sends no removal for a Thunderbolt pull, so none of these has been seen
  on a card.
- A pool the driver still holds a buffer of when the input is closed is left allocated rather than freed under the driver.
- A retired capture pool lives until the owner's next enable, disable or counters call finds no call in flight. The frame callback
  holds that guard across the app's own frame function, so no time bound is promised, and a long call pins every pool retired meanwhile.
- One allocator object serves every capture geometry: an allocation that started for the old geometry and loads the pool after a
  re-enable published a smaller one gets a buffer of the new size. Inherited since 0.1.0, not seen on a card, to be tested on one.
- 2160p capture pool size is not measured (no 4K capture card here).
- Not tested on a card (round 7): that a pulled card fails the PersistentID read `mkdl_input_enable` uses to answer "gone" (K6);
  the driver's real `Next` answers at the end of a list and on a failure (K3, K12); what Desktop Video sends on a Thunderbolt pull
  and replug with the new watcher stamps (K2, K10). A device whose PersistentID can never be read makes every open of an absent
  card answer `MKDL_E_ENUMERATION_FAILED`, never `NO_DEVICE`.
- `DeviceWatcher.onArrival` / `onRemoval` and the untagged `OutputSession` device handlers are released API with plain closure
  types: a Swift 6 app must make the closures it assigns `@Sendable` (or nonisolated) itself. The staleness test treats any
  arrival of the same model and name as the same card, so two identical cards can make a report stale (the card stays listed; it is
  never removed wrongly). An app factory without `openOutputByIdentity` cannot open ID-0 cards.
- Two cards with the same model and display name share the watcher's model/name key: a report of one can drop an arrival of the
  other that was in flight in the same window (fail-safe for removal, not for listing). An ID-0 open finds only a card that reads ID
  0: a saved ID-0 + name entry for a card that now reads a real ID answers `NO_DEVICE`; use the real ID. A retired capture audio
  queue lives until the next disable with no block held.
- Card run 2026-11-28 (Monitor 3G -> Recorder 3G loop, `f297b7b`, see `docs/SDI-GUIDE.md`): Desktop Video gives each iterator pass
  and the discovery a distinct object with a distinct COM identity for one card, so a removal matches an output by its own
  PersistentID read only. AddressSanitizer runs of the capture audio paths (`mkdl_input` with audio, and the capture probe) had 0
  reports; the `seq_cst` publication of the audio queue has no runtime check.
- Card run 2026-11-28 (fixed 2026-11-29; re-run on the card 2026-11-29: `foreignFrames` 0 after 5 re-enables, ASan 0): after a same-mode re-enable with no disable the driver keeps
  filling the retired pool's buffers; those frames now reach the owner with the retired generation. The driver also refills the
  buffers it holds without asking the allocator, so an owner's hold does not protect a picture from being overwritten: use or copy a
  picture before the driver comes round to that buffer again (about its queue depth; not measured with a changing input). Each busy
  re-enable keeps another pool alive while the driver holds its buffers: disable before re-enabling where you can.
- The diagnostic tool `dlk-probe-output` ran late to the end in 4 of 5 card runs (the kit's `OutputSession` under the same load:
  60 s, 0 late, 0 dropped); fixed 2026-11-29 (a 2-frame lead with no re-timing); re-run on the card: 63 s with 0 late and 0 dropped.
- Round 14: a removal whose own PersistentID read fails reports 0, so the card stays listed until the app reports it gone; a
  leaving card that read a different ID would be reported under that ID (not seen on a card). A card whose opened snapshot never reads its PersistentID cannot be verified and is refused
  (`MKDL_E_ENUMERATION_FAILED`) on every retry. A process that calls a hub debug hook before its first discovery can never install
  a real discovery (by design: debug hooks are for check binaries).
- K14 and K15 on a card (2026-11-28): the busy read of a busy simplex card answers the direction (2 playback, 1 capture) and does not
  disturb its owner. Not tested: the free side of a full-duplex card, and a failed busy read.
- Open points of the sixth review, in the checks only (the kit's behaviour is not affected): a check worker that times out at pause
  point 1 is not waited for before the counters purge; some negative controls (nested close, re-enable, keyer publication, skipped
  audio drain) can still be credited by a run that did not reach its scenario; mutation 19's own run abandons its pool; the observer
  detach check does not prove the observer was still held when a very late worker arrived.

## Before 0.2.0 (private)

The kit was developed and used privately as versions 0.1.0 to 0.1.6 (2026-11-13 to 2026-11-18). Those versions are not published.
What they brought, in short:

- 0.1.0: the SDK bridge, the output session, the completion watchdog, the guard, the fake SDK and the checks.
- 0.1.1 to 0.1.3: the threading contract. Stopping, releasing or closing inside a callback is reported as a misuse; callbacks may
  be set only while none can run; the guard's own thread may not re-open or shut down; a reused thread id no longer looks like a
  misuse; a dropped completion cannot leak a frame-pool slot.
- 0.1.5: the hardware keyer for fill + key, verified on an UltraStudio HD Mini into an ATEM downstream key. A refused keyer
  releases the output and is not kept for a re-open.
- 0.1.6: captured frame bytes are read between `StartAccess` and `EndAccess` (the UltraStudio HD Mini returns none otherwise).

For users of the private versions: 0.2.0 keeps every module, product and public name of 0.1.6 and only adds to the API; the keyer
behaves as listed under "Changed since the private 0.1.6" above. `scripts/setup-decklink-sdk.sh` now needs the SDK root as its
argument or in `DECKLINK_SDK_ROOT`.

[Unreleased]: https://github.com/magmisko/mk-sdi-kit/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/magmisko/mk-sdi-kit/releases/tag/v0.2.0
