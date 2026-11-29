import DeckLinkKit
import DeckLinkKitCore
import DeckLinkKitTesting
import Foundation
import Synchronization

// The output session over the fake SDK: the gate, close() under live completions, the pool, the held configuration and its read-back, the
// order of audio preroll and SDI level, release and re-enable, profile changes, busy. REAL threads: the fake SDK thread delivers.

// MARK: close() while completions fire

/// The app's onCompletion takes 25 ms. `close()` is called while one is running: it must wait for it (no use after free), and nothing
/// may start afterwards.
private func closeUnderCompletionsOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    rig.fake.sdkWaitsForCallbacks = false   // a raw SDK: only the session's gate keeps the app safe
    let inside = Atomic<Int>(0)
    let started = Atomic<Bool>(false)
    let after = Counter()
    let closedFlag = Atomic<Bool>(false)
    rig.onEachCompletion = { _ in
        inside.add(1, ordering: .sequentiallyConsistent)
        started.store(true, ordering: .sequentiallyConsistent)
        if closedFlag.load(ordering: .sequentiallyConsistent) { after.add() }
        usleep(25_000)
        inside.subtract(1, ordering: .sequentiallyConsistent)
    }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    guard wait(seconds: 2, until: { started.load(ordering: .sequentiallyConsistent) }) else {
        rig.close()
        return Outcome(problems: ["no completion arrived"])
    }
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        rig.close()
        closedFlag.store(true, ordering: .sequentiallyConsistent)
        done.signal()
    }
    guard done.wait(timeout: .now() + 3) == .success else {
        outcome.expect(false, "close() did not return in 3 s: a deadlock between close() and the running completion")
        return outcome
    }
    outcome.expect(inside.load(ordering: .sequentiallyConsistent) == 0, "close() returned while an onCompletion was still running (\(inside.load(ordering: .sequentiallyConsistent)) inside): the app's objects could be freed under it")
    usleep(120_000)
    outcome.expect(after.count == 0, "\(after.count) completions were delivered after close() returned")
    return outcome
}

// MARK: the app is the clock

private func appClockOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    outcome.expect(wait(seconds: 3, until: { rig.completions.count >= 100 }), "only \(rig.completions.count) completions in 3 s with the app scheduling inside onCompletion")
    outcome.expect(rig.fake.backends.first?.scheduleVideoCount ?? 0 > 100, "the app's schedules from inside onCompletion did not reach the SDK")
    return outcome
}

// MARK: pool, tags, host time

private func poolOutcome() -> Outcome {
    var outcome = Outcome()
    let clock = ManualHostClock()
    guard let rig = Rig(feed: false, clock: clock.hostClock) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        let pool = try rig.session.makeFramePool(count: 3)
        let frames = (0..<3).compactMap { _ in pool.acquire() }
        outcome.expect(frames.count == 3, "only \(frames.count) of 3 frames could be acquired")
        outcome.expect(pool.acquire() == nil, "a 4th frame was handed out of a pool of 3: a frame still in use would be reused")
        pool.recycle(frames[2])
        outcome.expect(pool.acquire() != nil, "a recycled frame is not free again")
        clock.advance(by: .seconds(5))
        frames[0].tag = 0xABCD
        try rig.session.schedule(frames[0], at: 0, duration: 1000, timeScale: 50_000)
        try rig.session.startPlayback(at: 0, timeScale: 50_000)
        outcome.expect(wait(seconds: 2, until: { rig.completions.count >= 1 }), "no completion for the scheduled frame")
        outcome.expect(rig.lastTags.first == 0xABCD, "the completion carries tag \(String(describing: rig.lastTags.first)), not the frame's 0xABCD")
        outcome.expect(pool.acquire() != nil, "a completed frame is not free again")
    } catch {
        outcome.expect(false, "\(error)")
    }
    return outcome
}

private func hostTimeOutcome() -> Outcome {
    var outcome = Outcome()
    let clock = ManualHostClock()
    clock.advance(by: .seconds(5))
    guard let rig = Rig(feed: false, clock: clock.hostClock) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    let stamp = Atomic<UInt64>(0)
    rig.onEachCompletion = { stamp.store($0.hostTime, ordering: .relaxed) }
    do {
        try rig.goOnAir(prerollFrames: 1)
    } catch { return Outcome(problems: ["\(error)"]) }
    outcome.expect(wait(seconds: 2, until: { rig.completions.count >= 1 }), "no completion")
    outcome.expect(stamp.load(ordering: .relaxed) == clock.now, "the completion's host time is \(stamp.load(ordering: .relaxed)), not the clock's \(clock.now)")
    return outcome
}

// MARK: held configuration, read-back, level order

private func readBackOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        let ok = try rig.session.setConnector(.sdi)
        outcome.expect(ok.matches && ok.actual == .sdi, "a healthy driver read back \(String(describing: ok.actual))")
        rig.fake.backends.first?.readBackOverride[0x766F_636E] = VideoConnector.hdmi.bit   // the driver latches HDMI whatever is asked
        let latched = try rig.session.setConnector(.sdi)
        outcome.expect(!latched.matches && latched.actual == .hdmi, "a driver that latches HDMI is reported as matching (actual \(String(describing: latched.actual)))")
    } catch {
        outcome.expect(false, "\(error)")
    }
    return outcome
}

private func levelOrderOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setSDILevel(.b)   // before enableVideo: kept, written after
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        let calls = rig.fake.backends.first?.calls ?? []
        guard let enableAt = calls.firstIndex(of: "EnableVideoOutput"), let flagAt = calls.firstIndex(of: "SetFlag") else {
            outcome.expect(false, "no EnableVideoOutput or SetFlag in \(calls)")
            return outcome
        }
        outcome.expect(enableAt < flagAt, "SetFlag (the level) came before EnableVideoOutput: \(calls)")
        let readBack = rig.session.readBack()
        outcome.expect(readBack.level == .b, "the level on the held configuration is \(String(describing: readBack.level)), not B")
    } catch {
        outcome.expect(false, "\(error)")
    }
    return outcome
}

// MARK: audio preroll: the order is the app's

private func prerollOrderOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        try rig.session.enableAudio(channels: 2)
        try rig.session.beginAudioPreroll()
        let pool = try rig.session.makeFramePool(count: 3)
        if let frame = pool.acquire() { try rig.session.schedule(frame, at: 0, duration: 1000, timeScale: 50_000) }
        try rig.session.startPlayback(at: 0, timeScale: 50_000)
        try rig.session.endAudioPreroll()   // MK Studio's order: committed only after the start succeeded
        let calls = (rig.fake.backends.first?.calls ?? []).filter { ["BeginAudioPreroll", "StartScheduledPlayback", "EndAudioPreroll"].contains($0) }
        outcome.expect(calls == ["BeginAudioPreroll", "StartScheduledPlayback", "EndAudioPreroll"], "the SDK saw \(calls), not the app's order")
    } catch {
        outcome.expect(false, "\(error)")
    }
    return outcome
}

// MARK: releaseOutput keeps the device (clock swap)

private func releaseOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setConnector(.sdi)
        try rig.goOnAir(audio: true)
        outcome.expect(wait(seconds: 2, until: { rig.completions.count >= 5 }), "no completions before the release")
        rig.stopFeeding()
        rig.session.releaseOutput()
        let backend = rig.fake.backends.first
        outcome.expect(backend?.callCount("ReleaseOutput") == 1, "releaseOutput did not reach the SDK layer")
        outcome.expect(!(backend?.isPlaying ?? true), "the output still plays after releaseOutput")
        outcome.expect(rig.session.isOpen && rig.fake.openCount == 1, "releaseOutput closed the device (opens \(rig.fake.openCount))")
        outcome.expect(backend?.heldValue?[0x766F_636E] == VideoConnector.sdi.bit, "the held connector did not survive releaseOutput")
        // Re-enable within a few ms: completions must flow again.
        let before = rig.completions.count
        rig.resumeFeeding()
        try rig.goOnAir()
        outcome.expect(wait(seconds: 2, until: { rig.completions.count >= before + 5 }), "no completions after the re-enable: the gate stayed closed (\(rig.completions.count - before) new)")
    } catch {
        outcome.expect(false, "\(error)")
    }
    return outcome
}

// MARK: busy, profile change, unplug

private func busyOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .busy, feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        outcome.expect(false, "enableVideo succeeded on a busy output")
    } catch {
        outcome.expect(error.isBusy && error.call == "EnableVideoOutput", "the error is \(error), not E_ACCESSDENIED from EnableVideoOutput")
        outcome.expect(error.result == .busy(hr: DeckLinkResult.accessDenied), "the error does not map to .busy")
    }
    return outcome
}

private func profileOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .profileChange(after: 3)) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    let changing = Atomic<Bool>(false)
    let activated = Atomic<Bool>(false)
    rig.session.onProfileChanging = { forced in changing.store(forced, ordering: .relaxed) }
    rig.session.onProfileActivated = { _ in activated.store(true, ordering: .relaxed) }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    outcome.expect(wait(seconds: 3, until: { activated.load(ordering: .relaxed) }), "the profile callbacks never arrived")
    outcome.expect(changing.load(ordering: .relaxed), "profileChanging(streamsWillBeForcedToStop: true) was not delivered")
    return outcome
}

private func typedErrorOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .failsCall("StartScheduledPlayback", Int32(bitPattern: 0x8000_4005)), feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        try rig.session.startPlayback(at: 0, timeScale: 50_000)
        outcome.expect(false, "startPlayback hid a failing StartScheduledPlayback")
    } catch {
        outcome.expect(error.call == "StartScheduledPlayback" && error.code == 0x8000_4005, "the error is \(error): not the HRESULT and the call name")
    }
    let unknown = FakeDeckLink(devices: [])
    do {
        _ = try OutputSession.open(DeviceID(persistentID: 0x9999), factory: unknown)
        outcome.expect(false, "an unknown device opened")
    } catch {
        outcome.expect(error.isDeviceGone, "opening an unknown ID says \(error), not 'no device'")
    }
    return outcome
}

/// Round 11: an ID-0 open needs a factory with identity open; the public `FakeDeckLink` has one (the ID-0 entry whose model and
/// display name are equal code unit by code unit, else NO_DEVICE).
private func idZeroOpenOutcome() -> Outcome {
    var outcome = Outcome()
    let zero = FakeDevice.synthetic(persistentID: 0, modelName: "Odd Model", displayName: "Odd Model 1")
    let other = FakeDevice.synthetic(persistentID: 7, modelName: "Odd Model", displayName: "Odd Model 2")
    let fake = FakeDeckLink(devices: [zero, other])  // the public fake has identity open (round 11)
    let byFallback = DeviceID(persistentID: 0, fallback: .init(modelName: "Odd Model", displayName: "Odd Model 1"))
    // PersistentID 0 resolves by the unique model + name, never by guessing.
    if let session = try? OutputSession.open(byFallback, factory: fake) {
        session.close()
        outcome.expect(fake.backends.count == 1, "opened \(fake.backends.count) devices")
    } else {
        outcome.expect(false, "an ID of 0 with a unique fallback did not open")
    }
    let ambiguous = DeviceID(persistentID: 0, fallback: .init(modelName: "Odd Model", displayName: "Nope"))
    outcome.expect((try? OutputSession.open(ambiguous, factory: fake)) == nil, "an ID of 0 with a fallback that matches no device opened one")
    outcome.expect((try? OutputSession.open(DeviceID(persistentID: 0), factory: fake)) == nil, "an ID of 0 with no fallback opened a device")
    return outcome
}

func runSessionChecks() {
    section("Session: close() while the fake SDK thread fires completions")
    var good = closeUnderCompletionsOutcome()
    check("close() waits for the running onCompletion: no deadlock, nothing runs after it returns", good.ok, detail: good.reason)
    OutputSession.mutation = .closeSkipsDrain
    var bad = closeUnderCompletionsOutcome()
    OutputSession.mutation = .none
    negativeControl("a close() that does not drain returns under a running callback", caught: !bad.ok, reason: bad.reason)


    section("Session: the app is the clock")
    good = appClockOutcome()
    check("the app schedules the next frame inside onCompletion on the SDK thread (no hop): 100+ completions", good.ok, detail: good.reason)

    section("Session: frame pool, tags, host time")
    good = poolOutcome()
    check("the pool never hands out a frame in use; recycle and completion free it; the tag comes back", good.ok, detail: good.reason)
    OutputSession.mutation = .completionLosesTag
    bad = poolOutcome()
    OutputSession.mutation = .none
    negativeControl("a completion that loses its frame's tag", caught: !bad.ok, reason: bad.reason)
    good = hostTimeOutcome()
    check("every completion carries the host time of the callback", good.ok, detail: good.reason)

    section("Session: held configuration, read-back, SDI level order")
    good = readBackOutcome()
    check("every set is read back: a driver that latches another connector is reported as a mismatch", good.ok, detail: good.reason)
    OutputSession.mutation = .readBackEchoesRequest
    bad = readBackOutcome()
    OutputSession.mutation = .none
    negativeControl("a read-back that echoes the request", caught: !bad.ok, reason: bad.reason)
    good = levelOrderOutcome()
    check("setSDILevel is written on the held configuration AFTER enableVideo, even when asked before", good.ok, detail: good.reason)
    OutputSession.mutation = .levelWrittenEarly
    bad = levelOrderOutcome()
    OutputSession.mutation = .none
    negativeControl("the level written before the video output is enabled", caught: !bad.ok, reason: bad.reason)

    section("Session: audio preroll order stays the app's")
    good = prerollOrderOutcome()
    check("Begin, Start, End reach the SDK in the app's order (MK Studio commits the preroll after the start)", good.ok, detail: good.reason)
    OutputSession.mutation = .endPrerollBeforeStart
    bad = prerollOrderOutcome()
    OutputSession.mutation = .none
    negativeControl("startPlayback that ends the preroll by itself, first", caught: !bad.ok, reason: bad.reason)

    section("Session: releaseOutput keeps the device and the held configuration")
    good = releaseOutcome()
    check("releaseOutput stops, disables, keeps device and connector; re-enabling delivers completions again", good.ok, detail: good.reason)
    OutputSession.mutation = .enableDoesNotReopenGate
    bad = releaseOutcome()
    OutputSession.mutation = .none
    negativeControl("a gate that stays closed after the release", caught: !bad.ok, reason: bad.reason)

    section("Session: busy, profile change, typed errors, ID 0")
    good = busyOutcome()
    check("EnableVideoOutput answering E_ACCESSDENIED is a typed 'busy' error with the call name", good.ok, detail: good.reason)
    good = profileOutcome()
    check("profileChanging and profileActivated reach the app", good.ok, detail: good.reason)
    good = typedErrorOutcome()
    check("a failing SDK call is an error with its HRESULT and name; an unknown ID is 'no device'", good.ok, detail: good.reason)
    good = idZeroOpenOutcome()
    check("an ID of 0 opens only by a unique model + name", good.ok, detail: good.reason)
    do {
        let noDevice = DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE), call: "open", note: nil)
        let noRuntime = DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_NO_RUNTIME), call: "open", note: nil)
        check("isNoDevice is exactly NO_DEVICE: NO_RUNTIME (a failure to list at all) is no proof a card is gone",
              noDevice.isNoDevice && !noRuntime.isNoDevice && noRuntime.isDeviceGone,
              detail: "NO_DEVICE \(noDevice.isNoDevice), NO_RUNTIME \(noRuntime.isNoDevice)")
    }
    good = fakeUnreadNameOutcome()
    check("FakeDeckLink: an ID-0 card whose display name was not read is unresolved -> ENUMERATION_FAILED, nothing opened", good.ok, detail: good.reason)

    section("Core bridge (C layer): pool bookkeeping, audio span, schedule outcome, COM balance, driver-thread callbacks")
    coreChecks()
    generationChecks()
    handlerTypeChecks()
    openThroughRealFactoryChecks()
    openByIdentityChecks()
    openIdentityRound10Checks()
}

private func coreChecks() {
    // Pool states: free -> acquired -> scheduled -> free again only on the completion.
    let pool = mkdl_pool_state_create(2, 0)
    let first = mkdl_pool_state_acquire(pool)
    mkdl_pool_state_scheduled(pool, first, 77)
    let second = mkdl_pool_state_acquire(pool)
    let third = mkdl_pool_state_acquire(pool)
    check("a scheduled slot is not handed out again before its completion", first == 0 && second == 1 && third == -1)
    check("the completion returns the tag and frees the slot", mkdl_pool_state_complete(pool, first) == 77 && mkdl_pool_state_acquire(pool) == first)
    mkdl_pool_state_destroy(pool)
    let wrong = mkdl_pool_state_create(1, 1)
    let slot = mkdl_pool_state_acquire(wrong)
    mkdl_pool_state_scheduled(wrong, slot, 1)
    negativeControl("a slot freed at schedule time is handed out while the card still reads it", caught: mkdl_pool_state_acquire(wrong) == slot,
                    reason: "slot \(slot) is acquired again while scheduled")
    mkdl_pool_state_destroy(wrong)

    // Audio span.
    var from: Int64 = 0
    var count: Int32 = 0
    mkdl_audio_span(0, 1000, 50_000, &from, &count)
    check("the audio span of a 50p frame is 960 samples from 0", from == 0 && count == 960)
    check("a block of the exact span is used; a block of another span is not",
          mkdl_debug_audio_block_usable(1, from, count, from, count, 0) == 1 && mkdl_debug_audio_block_usable(1, from + 1, count, from, count, 0) == 0)
    negativeControl("a bridge that believes any block", caught: mkdl_debug_audio_block_usable(1, from + 1, count, from, count, 1) == 1,
                    reason: "a block that starts one sample late is used")

    // A refused audio schedule must not fail the video frame.
    var increment: Int32 = 0
    let outcome = mkdl_debug_schedule_outcome(0, Int32(bitPattern: 0x8000_4005), 0, &increment)
    check("an audio refusal is counted and the frame still answers OK", outcome == 0 && increment == 1)
    let wrongOutcome = mkdl_debug_schedule_outcome(0, Int32(bitPattern: 0x8000_4005), 1, &increment)
    negativeControl("the old behaviour answers the audio HRESULT and fails a frame that is on the card", caught: wrongOutcome != 0, reason: "the frame call answers \(wrongOutcome)")

    // COM balance.
    let balanced = mkdl_debug_com_selftest(0)
    check("adopting and releasing a COM object leaves the live count at 0", balanced == 0)
    let leaked = mkdl_debug_com_selftest(1)
    mkdl_debug_com_selftest_cleanup()
    negativeControl("a forgotten Release shows in the live count", caught: leaked == 1, reason: "live COM objects: \(leaked)")

    // The real trampolines on a foreign thread: all four results mapped, removal, profile callbacks.
    let backend = RealOutputBackend.detached()
    let seen = Counter()
    let results = NSLock()
    var mapped: [Int32] = []
    backend.events.completion = { _, tag, raw in
        results.lock(); mapped.append(raw); results.unlock()
        if tag >= 100 { seen.add() }
    }
    let removed = Counter()
    backend.events.deviceRemoved = { removed.add() }
    backend.events.profileChanging = { _ in seen.add() }
    backend.events.profileActivated = { _ in seen.add() }
    var table = backend.callbackTable()
    mkdl_debug_fire_callbacks_from_thread(&table)
    check("the driver-thread trampolines deliver 4 completions (0...3), a removal and both profile callbacks off the main thread",
          mapped == [0, 1, 2, 3] && removed.count == 1 && seen.count == 6)
}

/// Round 7 (K1): every session has its own, increasing generation; the tagged handlers pass the generation of the raising session.
private func generationChecks() {
    guard let rigA = Rig(scenario: .healthy, feed: false), let rigB = Rig(scenario: .healthy, feed: false) else {
        check("generation rigs", false, detail: "rig")
        return
    }
    defer { rigA.close(); rigB.close() }
    let a = rigA.session.generation
    let b = rigB.session.generation
    check("every session has its own generation, increasing, never 0", a != 0 && b > a, detail: "a \(a), b \(b)")
    let seen = TaggedLog()
    rigB.session.onDeviceRemovedTagged = { seen.removed($0) }
    rigB.session.onProfileChangingTagged = { seen.changing($0, $1) }
    rigB.session.onProfileActivatedTagged = { _, g in seen.activated(g) }
    let untagged = Counter()
    rigB.session.onDeviceRemoved = { untagged.add() }
    let events = rigB.fake.backends.last?.events
    events?.deviceRemoved?()
    events?.profileChanging?(true)
    events?.profileActivated?(testDevice.snapshot)
    let snapshot = seen.all
    let ok = snapshot.removed == [b] && snapshot.changing.count == 1 && snapshot.changing[0].0 && snapshot.changing[0].1 == b && snapshot.activated == [b]
    let detail = "removed \(snapshot.removed), changing \(snapshot.changing), activated \(snapshot.activated), untagged \(untagged.count)"
    check("the tagged device handlers pass the raising session's generation, next to the untagged ones", ok && untagged.count == 1, detail: detail)
}

private final class TaggedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var removedList: [UInt64] = []
    private var changingList: [(Bool, UInt64)] = []
    private var activatedList: [UInt64] = []
    func removed(_ g: UInt64) { lock.lock(); removedList.append(g); lock.unlock() }
    func changing(_ forced: Bool, _ g: UInt64) { lock.lock(); changingList.append((forced, g)); lock.unlock() }
    func activated(_ g: UInt64) { lock.lock(); activatedList.append(g); lock.unlock() }
    var all: (removed: [UInt64], changing: [(Bool, UInt64)], activated: [UInt64]) {
        lock.lock(); defer { lock.unlock() }
        return (removedList, changingList, activatedList)
    }
}

/// Round 8 (review 7, finding 1): the three tagged handlers are `@Sendable`, so a client in Swift 6 mode cannot install a main-actor
/// closure that inherits its isolation and traps when the driver's thread calls it. The package builds in Swift 5 mode, so the runtime
/// type name stands in for the compile error a Swift 6 client would see. The untagged handlers (released API) keep their types.
private func handlerTypeChecks() {
    guard let rig = Rig(scenario: .healthy, feed: false) else {
        check("handler type rig", false, detail: "rig")
        return
    }
    defer { rig.close() }
    rig.session.onDeviceRemovedTagged = { _ in }
    rig.session.onProfileChangingTagged = { _, _ in }
    rig.session.onProfileActivatedTagged = { _, _ in }
    rig.session.onDeviceRemoved = {}
    let removed = String(reflecting: type(of: rig.session.onDeviceRemovedTagged))
    let changing = String(reflecting: type(of: rig.session.onProfileChangingTagged))
    let activated = String(reflecting: type(of: rig.session.onProfileActivatedTagged))
    let untagged = String(reflecting: type(of: rig.session.onDeviceRemoved))
    check("onDeviceRemovedTagged, onProfileChangingTagged and onProfileActivatedTagged are @Sendable closures",
          removed.contains("@Sendable") && changing.contains("@Sendable") && activated.contains("@Sendable"),
          detail: "\(removed) / \(changing) / \(activated)")
    // The control proves that the probe tells a @Sendable type from a plain one: the released untagged handler is not @Sendable.
    negativeControl("the type probe sees a closure type that is not @Sendable (the released untagged onDeviceRemoved)",
                    caught: !untagged.contains("@Sendable"), reason: "\(untagged) has no @Sendable")
}

// MARK: Round 8 (review 7, finding 3): an ID-0 open through the real factory

private func withFakeIteratorDevices<T>(devices: Int32, unreadable: UInt32 = 0, failAtStep: Int32 = -1, _ body: () -> T) -> T {
    mkdl_debug_set_no_runtime(0)
    DLKEngineSnapshotFakeIteratorBegin(devices, unreadable, failAtStep)
    defer { DLKEngineSnapshotFakeIteratorEnd() }
    return body()
}

/// Forwards to the real factory and records which open calls were reached (round 9: a control must say whether the open was reached).
private final class CountingRealFactory: OutputBackendFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [Int64] = []
    private var identityCalls = 0
    var askedIDs: [Int64] { lock.lock(); defer { lock.unlock() }; return ids }
    var byIdentity: Int { lock.lock(); defer { lock.unlock() }; return identityCalls }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) {
        lock.lock(); ids.append(persistentID); lock.unlock()
        return RealOutputBackendFactory.shared.openOutput(persistentID: persistentID)
    }
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? {
        lock.lock(); identityCalls += 1; lock.unlock()
        return RealOutputBackendFactory.shared.openOutputByIdentity(modelName: modelName, displayName: displayName)
    }
    func attachedDevices() -> [DeviceCapabilities] { RealOutputBackendFactory.shared.attachedDevices() }
    func attachedDevicesResult() -> Result<RealDeckLinkHost.Listing, DeckLinkError> { RealOutputBackendFactory.shared.attachedDevicesResult() }
}

private func zeroIDOpenError(factory: OutputBackendFactory, model: String = "Fake Device", name: String = "Fake Device") -> DeckLinkError? {
    let id = DeviceID(persistentID: 0, fallback: DeviceID.Fallback(modelName: model, displayName: name))
    do {
        let session = try OutputSession.open(id, factory: factory)
        session.close()
        return nil
    } catch { return error }
}

/// What an ID-0 open through the real bridge must answer, and whether the open of a card was reached: through the ID (the old,
/// listing-resolved path: `idOpens`) or by identity (`identityOpens`).
private struct ZeroIDExpectation {
    var hresult: Int32
    var idOpens: [Int64] = []
    var identityOpens = 1
}

private func hex(_ value: Int32) -> String { String(UInt32(bitPattern: value), radix: 16) }

private func zeroIDOpenOutcome(devices: Int32, unreadable: UInt32 = 0, failAtStep: Int32 = -1, name: String = "Fake Device",
                               expect: ZeroIDExpectation) -> Outcome {
    var outcome = Outcome()
    withFakeIteratorDevices(devices: devices, unreadable: unreadable, failAtStep: failAtStep) {
        let factory = CountingRealFactory()
        guard let error = zeroIDOpenError(factory: factory, name: name) else {
            outcome.expect(false, "the ID-0 open succeeded, not \(hex(expect.hresult))")
            return
        }
        outcome.expect(error.hresult == expect.hresult, "the open answered \(error), not the HRESULT \(hex(expect.hresult))")
        outcome.expect(factory.askedIDs == expect.idOpens, "the open of a card by ID was reached for \(factory.askedIDs), expected \(expect.idOpens)")
        outcome.expect(factory.byIdentity == expect.identityOpens, "the open by identity was reached \(factory.byIdentity) times, expected \(expect.identityOpens)")
    }
    return outcome
}

private let enumerationFailedHR = Int32(truncatingIfNeeded: MKDL_E_ENUMERATION_FAILED)
private let noDeviceHR = Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE)

private func openThroughRealFactoryChecks() {
    section("Open by ID 0 and fallback through the real factory (round 8: a failed device walk is not NO_DEVICE)")
    var good = zeroIDOpenOutcome(devices: 1, failAtStep: 1, expect: ZeroIDExpectation(hresult: enumerationFailedHR))
    check("ID 0 + fallback: the walk fails after the matching card -> ENUMERATION_FAILED, not NO_DEVICE", good.ok, detail: good.reason)
    // The old rule: the failed walk is an empty list, so NO_DEVICE, and no card is opened (round 9: both are required).
    OutputSession.mutation = .openResolvesThroughLossyDevices
    var bad = zeroIDOpenOutcome(devices: 1, failAtStep: 1, expect: ZeroIDExpectation(hresult: enumerationFailedHR))
    var old = zeroIDOpenOutcome(devices: 1, failAtStep: 1, expect: ZeroIDExpectation(hresult: noDeviceHR, idOpens: [], identityOpens: 0))
    OutputSession.mutation = .none
    sessionControl("an open that resolves the fallback through the lossy devices() reads a failed walk as NO_DEVICE", bad, "not the HRESULT")
    negativeControl("the old rule answers exactly NO_DEVICE and never reaches the open of a card", caught: old.ok, reason: old.ok ? "NO_DEVICE, open not reached" : old.reason)
    good = zeroIDOpenOutcome(devices: 2, unreadable: 0b10, expect: ZeroIDExpectation(hresult: enumerationFailedHR))
    check("ID 0 + fallback: a card whose ID cannot be read could be the match -> ENUMERATION_FAILED", good.ok, detail: good.reason)
    // The old rule drops the unreadable card from the list and opens the one readable card (101) by its ID: the fake has no output
    // interface, so the open ends in UNSUPPORTED. Exactly that, and exactly that the open was reached for 101.
    OutputSession.mutation = .openResolvesThroughLossyDevices
    bad = zeroIDOpenOutcome(devices: 2, unreadable: 0b10, expect: ZeroIDExpectation(hresult: enumerationFailedHR))
    old = zeroIDOpenOutcome(devices: 2, unreadable: 0b10,
                            expect: ZeroIDExpectation(hresult: Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED), idOpens: [101], identityOpens: 0))
    OutputSession.mutation = .none
    sessionControl("an open that drops the undecodable card opens another card instead of failing", bad, "not the HRESULT")
    negativeControl("the old rule opens the readable card 101 by ID (UNSUPPORTED, the open reached) although the unreadable card may be the match",
                    caught: old.ok, reason: old.ok ? "UNSUPPORTED after the open of 101" : old.reason)
    good = zeroIDOpenOutcome(devices: 2, expect: ZeroIDExpectation(hresult: noDeviceHR))
    check("ID 0 + fallback: a complete list with no ID-0 card is NO_DEVICE", good.ok, detail: good.reason)
    good = zeroIDOpenOutcome(devices: 2, name: "No Such Card", expect: ZeroIDExpectation(hresult: noDeviceHR))
    check("ID 0 + fallback: a complete list without a match is NO_DEVICE", good.ok, detail: good.reason)
}

// MARK: Round 9 (review 8, findings 1 and 6): an ID-0 open selects the card by identity

/// Two outputs that both read PersistentID 0 ("Preview" first, "Program" second). Like the bridge's `openOutput(persistentID: 0)`,
/// `openOutput(persistentID:)` takes the first of them.
private final class TwoZeroIDFactory: OutputBackendFactory, @unchecked Sendable {
    let preview = FakeDeckLink(devices: [FakeDevice.synthetic(persistentID: 0, modelName: "Model M", displayName: "Preview")])
    let program = FakeDeckLink(devices: [FakeDevice.synthetic(persistentID: 0, modelName: "Model M", displayName: "Program")])
    let answersByIdentity: Bool
    /// Answers by identity, but always with the first output (a factory that selects wrongly).
    let selectsWrongCard: Bool
    init(answersByIdentity: Bool, selectsWrongCard: Bool = false) { self.answersByIdentity = answersByIdentity; self.selectsWrongCard = selectsWrongCard }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) { preview.openOutput(persistentID: persistentID) }
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? {
        guard answersByIdentity else { return nil }
        if selectsWrongCard { return preview.openOutput(persistentID: 0) }
        return displayName == "Program" ? program.openOutput(persistentID: 0) : preview.openOutput(persistentID: 0)
    }
    func attachedDevices() -> [DeviceCapabilities] { preview.attachedDevices() + program.attachedDevices() }
}

private let programID = DeviceID(persistentID: 0, fallback: DeviceID.Fallback(modelName: "Model M", displayName: "Program"))

/// A factory that selects by identity: the session it returns must be the Program card, and Preview must not even be opened.
private func zeroIDTwoOutputsOutcome() -> Outcome {
    var outcome = Outcome()
    let factory = TwoZeroIDFactory(answersByIdentity: true)
    do {
        let session = try OutputSession.open(programID, factory: factory)
        defer { session.close() }
        let shown = session.capabilities.ref.displayName
        outcome.expect(shown == "Program", "the open returned a session for \(shown), not Program")
        outcome.expect(factory.preview.openCount == 0, "the Preview output was opened \(factory.preview.openCount) times")
        outcome.expect(factory.program.openCount == 1, "the Program output was opened \(factory.program.openCount) times, not once")
    } catch { outcome.expect(false, "the open failed: \(error)") }
    return outcome
}

/// Round 11 (finding 4): a factory that cannot select by identity is refused BEFORE anything is opened.
private func zeroIDWrongCardOutcome() -> Outcome {
    var outcome = Outcome()
    let factory = TwoZeroIDFactory(answersByIdentity: false)
    do {
        let session = try OutputSession.open(programID, factory: factory)
        outcome.expect(false, "the open returned a session for \(session.capabilities.ref.displayName) although Program was asked for")
        session.close()
    } catch {
        outcome.expect(error.hresult == enumerationFailedHR, "the open without identity open answered \(error), not ENUMERATION_FAILED")
    }
    outcome.expect(factory.preview.openCount == 0 && factory.program.openCount == 0,
                   "the refused open opened \(factory.preview.openCount) Preview and \(factory.program.openCount) Program outputs, not none")
    return outcome
}

/// A factory that selects by identity but hands out the wrong card: the session refuses it and closes it, naming the card.
private func identityWrongCardOutcome() -> Outcome {
    var outcome = Outcome()
    let factory = TwoZeroIDFactory(answersByIdentity: true, selectsWrongCard: true)
    do {
        let session = try OutputSession.open(programID, factory: factory)
        outcome.expect(false, "the open returned a session for \(session.capabilities.ref.displayName) although Program was asked for")
        session.close()
    } catch {
        outcome.expect(error.hresult == enumerationFailedHR, "the open of the wrong card answered \(error), not ENUMERATION_FAILED")
        outcome.expect(factory.preview.openCount == 1, "the wrong card was opened \(factory.preview.openCount) times, not once")
        outcome.expect(factory.preview.backends.first?.callCount("ReleaseOutput") == 1, "the wrong card was not closed (released) exactly once")
    }
    return outcome
}

/// Review 10, finding 4: A is listed as the unique (0, M, Program); B attaches with the same identity before the open and becomes the
/// first ID-0 output. Without identity open nothing may be listed-then-opened: nothing is opened at all.
private final class TwoStageFactory: OutputBackendFactory, @unchecked Sendable {
    let a = FakeDeckLink(devices: [FakeDevice.synthetic(persistentID: 0, modelName: "Model M", displayName: "Program")])
    let b = FakeDeckLink(devices: [FakeDevice.synthetic(persistentID: 0, modelName: "Model M", displayName: "Program")])
    private(set) var consulted = 0
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) { b.openOutput(persistentID: persistentID) }
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? { consulted += 1; return nil }
    func attachedDevices() -> [DeviceCapabilities] { consulted += 1; return a.attachedDevices() }
}

private func twoStageOutcome() -> Outcome {
    var outcome = Outcome()
    let factory = TwoStageFactory()
    do {
        let session = try OutputSession.open(programID, factory: factory)
        outcome.expect(false, "the open returned a session although B attached between the listing and the open")
        session.close()
    } catch {
        outcome.expect(error.hresult == enumerationFailedHR, "the open answered \(error), not ENUMERATION_FAILED")
    }
    outcome.expect(factory.consulted > 0, "the factory was never consulted (not exercised)")
    outcome.expect(factory.a.openCount == 0, "the listed card A was opened \(factory.a.openCount) times, not 0")
    outcome.expect(factory.b.openCount == 0, "the card B that attached in between was opened \(factory.b.openCount) times, not 0")
    return outcome
}

private struct IdentityFake {
    var id: Int64 = 0
    var idFails = false
    var model: String? = "Model M"
    var display: String? = "Program"
}

/// The bridge's selection over invented devices (no card, no runtime): (HRESULT, index of the chosen device).
private func selectIdentity(_ devices: [IdentityFake], failAtStep: Int32 = -1, mutation: Int32 = 0,
                            display: String = "Program") -> (hr: Int32, selected: Int32) {
    var strings: [UnsafeMutablePointer<CChar>] = []
    func copy(_ text: String?) -> UnsafePointer<CChar>? {
        guard let text else { return nil }
        let made = strdup(text)!
        strings.append(made)
        return UnsafePointer(made)
    }
    defer { strings.forEach { free($0) } }
    var raw = devices.map { mkdl_identity_fake(persistentID: $0.id, idReadFails: $0.idFails ? 1 : 0, modelName: copy($0.model), displayName: copy($0.display)) }
    var selected: Int32 = -2
    let hr = mkdl_output_select_identity_fake(&raw, Int32(raw.count), failAtStep, 0, "Model M", display, mutation, &selected)
    return (hr, selected)
}

private func identityOutcome(_ devices: [IdentityFake], failAtStep: Int32 = -1, hr: Int32, selected: Int32, mutation: Int32 = 0,
                             display: String = "Program") -> Outcome {
    var outcome = Outcome()
    let answer = selectIdentity(devices, failAtStep: failAtStep, mutation: mutation, display: display)
    outcome.expect(answer.hr == hr, "the selection answered \(hex(answer.hr)), not \(hex(hr))")
    outcome.expect(answer.selected == selected, "the selection chose device \(answer.selected), not \(selected)")
    return outcome
}

private func openByIdentityChecks() {
    section("Round 9: an ID-0 open selects by ID and by model and display name (two outputs that both read 0)")
    var good = zeroIDTwoOutputsOutcome()
    check("two ID-0 outputs, Preview first: asking for Program opens Program, Preview is never opened", good.ok, detail: good.reason)
    OutputSession.mutation = .zeroIDOpensByIDOnly
    var bad = zeroIDTwoOutputsOutcome()
    OutputSession.mutation = .none
    sessionControl("an ID-0 open by ID alone returns the first output, Preview", bad, "a session for Preview, not Program")
    good = zeroIDWrongCardOutcome()
    check("a factory that cannot select by identity: an ID-0 open is refused before anything is opened (ENUMERATION_FAILED)", good.ok, detail: good.reason)
    OutputSession.mutation = .zeroIDOpensByIDOnly
    bad = zeroIDWrongCardOutcome()
    OutputSession.mutation = .none
    sessionControl("an ID-0 open through openOutput(persistentID: 0) returns a session for Preview", bad, "the open returned a session for Preview although Program was asked for")
    good = twoStageOutcome()
    check("round 11 (finding 4): lists [A], opens from [B, A]: no identity open -> ENUMERATION_FAILED, neither card opened", good.ok, detail: good.reason)
    OutputSession.mutation = .zeroIDTwoCallFallback
    bad = twoStageOutcome()
    OutputSession.mutation = .none
    sessionControl("the old two-call fallback opens B, the card that attached after the listing", bad, "the card B that attached in between was opened 1 times, not 0")
    good = identityWrongCardOutcome()
    check("a factory that selects the wrong card by identity: the session refuses and closes it (ENUMERATION_FAILED)", good.ok, detail: good.reason)
    OutputSession.mutation = .openSkipsIdentityVerification
    bad = identityWrongCardOutcome()
    OutputSession.mutation = .none
    sessionControl("an open that does not verify the identity of the opened card returns a session for Preview", bad, "a session for Preview although Program was asked for")

    let preview = IdentityFake(display: "Preview")
    let program = IdentityFake(display: "Program")
    good = identityOutcome([preview, program], hr: 0, selected: 1)
    check("C selection: two ID-0 cards, Preview first: Program is chosen (index 1)", good.ok, detail: good.reason)
    bad = identityOutcome([preview, program], hr: 0, selected: 1, mutation: 1)
    sessionControl("C selection by ID alone chooses index 0, the wrong card", bad, "chose device 0, not 1")
    good = identityOutcome([preview, IdentityFake(id: 101, display: "Program"), program], hr: 0, selected: 2)
    check("C selection: a card with another ID and the same names is no candidate", good.ok, detail: good.reason)
    good = identityOutcome([IdentityFake(display: nil), program], hr: enumerationFailedHR, selected: -1)
    check("C selection: an ID-0 card whose display name could not be read is unresolved -> ENUMERATION_FAILED (finding 6)", good.ok, detail: good.reason)
    bad = identityOutcome([IdentityFake(display: nil), program], hr: enumerationFailedHR, selected: -1, mutation: 1)
    sessionControl("C selection that skips the unresolved display name opens index 0", bad, "the selection answered 0, not 80ff0007")
    good = identityOutcome([IdentityFake(model: nil), program], hr: enumerationFailedHR, selected: -1)
    check("C selection: an ID-0 card whose model name could not be read is unresolved -> ENUMERATION_FAILED", good.ok, detail: good.reason)
    good = identityOutcome([IdentityFake(id: 101, model: nil, display: nil), program], hr: 0, selected: 1)
    check("C selection: unreadable names of a card with another ID do not matter", good.ok, detail: good.reason)
    good = identityOutcome([IdentityFake(idFails: true), program], hr: enumerationFailedHR, selected: -1)
    check("C selection: a card whose ID could not be read may be the match -> ENUMERATION_FAILED", good.ok, detail: good.reason)
    good = identityOutcome([program, program], hr: enumerationFailedHR, selected: -1)
    check("C selection: two cards with the same ID and names are ambiguous -> ENUMERATION_FAILED, nothing chosen", good.ok, detail: good.reason)
    bad = identityOutcome([program, program], hr: enumerationFailedHR, selected: -1, mutation: 1)
    sessionControl("C selection by ID alone calls two identical cards one", bad, "the selection answered 0, not 80ff0007")
    good = identityOutcome([preview], hr: noDeviceHR, selected: -1)
    check("C selection: a complete list without the card is NO_DEVICE", good.ok, detail: good.reason)
    good = identityOutcome([program, preview], failAtStep: 1, hr: enumerationFailedHR, selected: -1)
    check("C selection: a failed step after the match is ENUMERATION_FAILED, nothing chosen", good.ok, detail: good.reason)
}

/// A negative control that must fail for ITS reason (the specific problem text), not through a fixture failure.
private func sessionControl(_ name: String, _ bad: Outcome, _ specific: String) {
    let hit = bad.problems.contains { $0.contains(specific) }
    negativeControl(name, caught: hit, reason: hit ? bad.reason : "failed without \"\(specific)\": \(bad.reason)")
}

// MARK: Round 10 (review 9, findings 1 and 6): no substituted name, the same answers on both factory paths

/// The one-device snapshot of a fake with these identity queries failed ("persistentID", "displayName", "modelName").
private func snapshotWithFailedReads(_ data: Data, _ keys: [String]) -> Data {
    guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          var devices = root["devices"] as? [[String: Any]], var device = devices.first,
          var identity = device["identity"] as? [String: Any] else { fatalError("the snapshot of the fake cannot be read") }
    for key in keys { identity[key] = ["ok": false, "hr": "0x80004005"] }
    device["identity"] = identity
    devices[0] = device
    root["devices"] = devices
    return try! JSONSerialization.data(withJSONObject: root)
}

private func fakeDevice(id: Int64, model: String, display: String, failed: [String] = []) -> FakeDevice {
    var device = FakeDevice.synthetic(persistentID: id, modelName: model, displayName: display)
    if !failed.isEmpty {
        device.snapshot = snapshotWithFailedReads(device.snapshot, failed)
        if let capabilities = DeckLinkSnapshotParsing.capabilities(fromJSON: device.snapshot).first { device.capabilities = capabilities }
    }
    return device
}

/// Finding 1: two ID-0 outputs of the model "Model M": "Preview" and one whose display name equals the model name. The factory's
/// identity open hands out Preview (a wrong selection), whose snapshot cannot read its display name (the model name stands
/// in for it). The request is (0, Model M, Model M): the substituted name equals it.
private final class UnreadNameFactory: OutputBackendFactory, @unchecked Sendable {
    let listed = [fakeDevice(id: 0, model: "Model M", display: "Preview"), fakeDevice(id: 0, model: "Model M", display: "Model M")]
    let preview: FakeDeckLink
    init() { preview = FakeDeckLink(devices: [fakeDevice(id: 0, model: "Model M", display: "Preview", failed: ["displayName"])]) }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) { preview.openOutput(persistentID: persistentID) }
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? { preview.openOutput(persistentID: 0) }
    func attachedDevices() -> [DeviceCapabilities] { listed.map(\.capabilities) }
}

/// Round 12: the public fake answers an ID-0 card whose display name was not read like the C selector does: unresolved,
/// ENUMERATION_FAILED, whatever name is asked for, and nothing is opened.
private func fakeUnreadNameOutcome() -> Outcome {
    var outcome = Outcome()
    let fake = FakeDeckLink(devices: [fakeDevice(id: 0, model: "Model M", display: "Preview", failed: ["displayName"])])
    for asked in ["Preview", "Model M", "Program"] {
        let id = DeviceID(persistentID: 0, fallback: DeviceID.Fallback(modelName: "Model M", displayName: asked))
        do {
            let session = try OutputSession.open(id, factory: fake)
            outcome.expect(false, "asking for \(asked) returned a session")
            session.close()
        } catch {
            outcome.expect(error.hresult == enumerationFailedHR, "asking for \(asked) answered \(hex(error.hresult)), not ENUMERATION_FAILED")
        }
    }
    outcome.expect(fake.openCount == 0, "the fake opened \(fake.openCount) outputs, not none")
    return outcome
}

private func substitutedNameOutcome() -> Outcome {
    var outcome = Outcome()
    let factory = UnreadNameFactory()
    let id = DeviceID(persistentID: 0, fallback: DeviceID.Fallback(modelName: "Model M", displayName: "Model M"))
    do {
        let session = try OutputSession.open(id, factory: factory)
        outcome.expect(false, "the open returned a session for \(session.capabilities.ref.displayName) (read name: \(session.capabilities.displayNameRead))")
        session.close()
    } catch {
        outcome.expect(error.hresult == enumerationFailedHR, "the open answered \(hex(error.hresult)), not ENUMERATION_FAILED")
    }
    outcome.expect(factory.preview.openCount == 1, "the output with the unread name was opened \(factory.preview.openCount) times, not once (not exercised)")
    outcome.expect(factory.preview.backends.first?.callCount("ReleaseOutput") == 1, "the opened output was not closed (released) exactly once")
    return outcome
}

/// A factory that opens the one deck it holds whatever ID is asked for, and lists `listed`.
private final class OneDeckFactory: OutputBackendFactory, @unchecked Sendable {
    let deck: FakeDeckLink
    let listed: [FakeDevice]
    let deckID: Int64
    init(_ deck: FakeDeckLink, deckID: Int64, listed: [FakeDevice]) { self.deck = deck; self.deckID = deckID; self.listed = listed }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) { deck.openOutput(persistentID: deckID) }
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? { deck.openOutput(persistentID: deckID) }
    func attachedDevices() -> [DeviceCapabilities] { listed.map(\.capabilities) }
}

/// A snapshot whose PersistentID read failed cannot be verified: ENUMERATION_FAILED, closed once, no session. The deck is keyed by a
/// stand-in ID (a failed ID decodes to no capabilities, so the fake is built from a readable twin and the snapshot is replaced).
private func unreadSnapshotIDOutcome(requestID: Int64) -> Outcome {
    var outcome = Outcome()
    var device = fakeDevice(id: requestID, model: "Model M", display: "Program")
    device.snapshot = snapshotWithFailedReads(device.snapshot, ["persistentID"])
    let deck = FakeDeckLink(devices: [device])
    let id = requestID == 0 ? programID : DeviceID(persistentID: requestID)
    let factory = OneDeckFactory(deck, deckID: requestID, listed: [fakeDevice(id: requestID, model: "Model M", display: "Program")])
    do {
        let session = try OutputSession.open(id, factory: factory)
        outcome.expect(false, "the open returned a session although the PersistentID of the opened card could not be read")
        session.close()
    } catch {
        outcome.expect(error.hresult == enumerationFailedHR, "the open answered \(hex(error.hresult)), not ENUMERATION_FAILED")
    }
    outcome.expect(deck.openCount == 1, "the card was opened \(deck.openCount) times, not once (not exercised)")
    outcome.expect(deck.backends.first?.callCount("ReleaseOutput") == 1, "the opened card was not closed (released) exactly once")
    return outcome
}

/// A factory over invented devices: its identity open runs the SAME fixtures through the C selector (`mkdl_output_select_identity_fake`)
/// and opens the card the selector chose, so the session's own identity verification (Swift) runs on what the C selector picked.
private final class ListedFactory: OutputBackendFactory, @unchecked Sendable {
    private let fakes: [IdentityFake]
    private var entries: [(index: Int32, deck: FakeDeckLink)] = []
    private(set) var openedIndex: Int32 = -1
    init(_ fakes: [IdentityFake]) {
        self.fakes = fakes
        for (index, fake) in fakes.enumerated() {
            var failed: [String] = []
            if fake.idFails { failed.append("persistentID") }
            if fake.model == nil { failed.append("modelName") }
            if fake.display == nil { failed.append("displayName") }
            let device = fakeDevice(id: fake.id, model: fake.model ?? "x", display: fake.display ?? "x", failed: failed)
            if DeckLinkSnapshotParsing.capabilities(fromJSON: device.snapshot).first != nil { entries.append((Int32(index), FakeDeckLink(devices: [device]))) }
        }
    }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) { (nil, noDeviceHR) }
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? {
        let chosen = selectIdentity(fakes, display: displayName)
        guard chosen.hr == 0, let entry = entries.first(where: { $0.index == chosen.selected }) else { return (nil, chosen.hr) }
        openedIndex = chosen.selected
        return entry.deck.openOutput(persistentID: fakes[Int(chosen.selected)].id)
    }
    func attachedDevices() -> [DeviceCapabilities] { [] }
}

/// The open over `fakes` through the session: (HRESULT, index of the entry whose card was opened, even when the session refused it).
private func swiftFallback(_ fakes: [IdentityFake], display: String) -> (hr: Int32, selected: Int32) {
    let factory = ListedFactory(fakes)
    let id = DeviceID(persistentID: 0, fallback: DeviceID.Fallback(modelName: "Model M", displayName: display))
    do {
        let session = try OutputSession.open(id, factory: factory)
        session.close()
        return (0, factory.openedIndex)
    } catch { return (error.hresult, factory.openedIndex) }
}

/// The same fixture through both paths: the C selector alone, and the session open over a factory whose identity open uses that
/// selector (the session's Swift identity verification then runs on the chosen card). Both must answer alike.
private func bothPathsOutcome(_ fakes: [IdentityFake], display: String = "Program", hr: Int32, selected: Int32,
                              swiftMutation: OutputSessionMutation = .none, cMutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    let c = selectIdentity(fakes, mutation: cMutation, display: display)
    outcome.expect(c.hr == hr, "the C selector answered \(hex(c.hr)), not \(hex(hr))")
    outcome.expect(c.selected == selected, "the C selector chose device \(c.selected), not \(selected)")
    OutputSession.mutation = swiftMutation
    let swift = swiftFallback(fakes, display: display)
    OutputSession.mutation = .none
    outcome.expect(swift.hr == hr, "the session open answered \(hex(swift.hr)), not \(hex(hr))")
    outcome.expect(swift.selected == selected, "the session open opened device \(swift.selected), not \(selected)")
    return outcome
}

private func openIdentityRound10Checks() {
    section("Round 10 (review 9, findings 1 and 6): a substituted name is no identity; both factory paths answer alike")
    var good = substitutedNameOutcome()
    check("an ID-0 open whose opened card cannot read its display name (the model name stands in) is refused, closed once (ENUMERATION_FAILED)", good.ok, detail: good.reason)
    OutputSession.mutation = .openTrustsSubstitutedName
    var bad = substitutedNameOutcome()
    OutputSession.mutation = .none
    sessionControl("an open that accepts the substituted display name returns a session for the wrong output", bad, "the open returned a session for Model M (read name: false)")

    good = unreadSnapshotIDOutcome(requestID: 101)
    check("a nonzero-ID open whose snapshot ID cannot be read is closed once, ENUMERATION_FAILED (cannot verify), not UNSUPPORTED", good.ok, detail: good.reason)
    OutputSession.mutation = .unreadableSnapshotIDIsUnsupported
    bad = unreadSnapshotIDOutcome(requestID: 101)
    OutputSession.mutation = .none
    sessionControl("an open that reads an unreadable snapshot ID as UNSUPPORTED", bad, "the open answered \(hex(Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED))), not ENUMERATION_FAILED")
    good = unreadSnapshotIDOutcome(requestID: 0)
    check("an ID-0 open whose snapshot ID cannot be read is closed once, ENUMERATION_FAILED", good.ok, detail: good.reason)

    // A DeviceID built from an arrival: ID 0 with a name that was not read is no ID.
    let readable = fakeDevice(id: 0, model: "Model M", display: "Program").capabilities
    let unread = fakeDevice(id: 0, model: "Model M", display: "Program", failed: ["displayName"]).capabilities
    let unreadReal = fakeDevice(id: 101, model: "Model M", display: "Program", failed: ["displayName"]).capabilities
    check("DeviceID(capabilities): a read name gives the fallback ID, an unread name with ID 0 gives nil, a real ID needs no name",
          DeviceID(readable) == programID && readable.displayNameRead && DeviceID(unread) == nil && !unread.displayNameRead
              && DeviceID(unreadReal) == DeviceID(persistentID: 101),
          detail: "\(String(describing: DeviceID(readable))) / \(String(describing: DeviceID(unread))) / \(String(describing: DeviceID(unreadReal)))")
    let without = DeviceID(unread)
    DeviceID.wrongAcceptsUnreadName = true
    let with = DeviceID(unread)
    DeviceID.wrongAcceptsUnreadName = false
    negativeControl("an ID built from an unread display name is accepted (the model name stands in)", caught: without == nil && with != nil,
                    reason: "DeviceID(unread) is \(String(describing: with)) under the old rule, nil with it")

    let program = IdentityFake(display: "Program")
    let programSeven = IdentityFake(id: 7, display: "Program")
    good = bothPathsOutcome([program, programSeven], hr: 0, selected: 0)
    check("both paths: a complete list with (0, M, Program) and (7, M, Program) opens the ID-0 card (index 0)", good.ok, detail: good.reason)
    good = bothPathsOutcome([programSeven, program], hr: 0, selected: 1)
    check("both paths: the same with the ID-7 card first opens the ID-0 card (index 1)", good.ok, detail: good.reason)
    good = bothPathsOutcome([program, program], hr: enumerationFailedHR, selected: -1)
    check("both paths: two ID-0 twins with the same names are ENUMERATION_FAILED, nothing opened", good.ok, detail: good.reason)
    good = bothPathsOutcome([IdentityFake(display: "Preview")], hr: noDeviceHR, selected: -1)
    check("both paths: a complete list without the card is NO_DEVICE", good.ok, detail: good.reason)
    good = bothPathsOutcome([programSeven], hr: noDeviceHR, selected: -1)
    check("both paths: a card with the same names but another ID is no candidate: NO_DEVICE", good.ok, detail: good.reason)
    good = bothPathsOutcome([IdentityFake(display: nil), programSeven], hr: enumerationFailedHR, selected: -1)
    check("both paths: an ID-0 card whose display name could not be read is unresolved: ENUMERATION_FAILED", good.ok, detail: good.reason)
    good = bothPathsOutcome([IdentityFake(model: nil), programSeven], hr: enumerationFailedHR, selected: -1)
    check("both paths: an ID-0 card whose model name could not be read is unresolved: ENUMERATION_FAILED", good.ok, detail: good.reason)
    good = bothPathsOutcome([IdentityFake(idFails: true), program], hr: enumerationFailedHR, selected: -1)
    check("both paths: a card whose ID could not be read may be the match: ENUMERATION_FAILED", good.ok, detail: good.reason)
    good = bothPathsOutcome([IdentityFake(id: 101, model: nil, display: nil), program], hr: 0, selected: 1)
    check("both paths: unreadable names of a card with another ID do not matter", good.ok, detail: good.reason)
    nameRuleChecks()
}

// MARK: Round 11 (review 10, finding 9): names compare code unit by code unit, in C and in Swift

/// A factory whose identity open opens its one deck whatever names were asked for.
private final class IdentityOverAnything: OutputBackendFactory, @unchecked Sendable {
    let deck: FakeDeckLink
    init(_ deck: FakeDeckLink) { self.deck = deck }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) { deck.openOutput(persistentID: persistentID) }
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? { deck.openOutput(persistentID: 0) }
    func attachedDevices() -> [DeviceCapabilities] { deck.attachedDevices() }
}

/// One card named `held`, opened whatever was asked, for the name `asked`: the session's own verification of what was opened.
private func nameVerificationOutcome(held: String, asked: String) -> Outcome {
    var outcome = Outcome()
    let deck = FakeDeckLink(devices: [FakeDevice.synthetic(persistentID: 0, modelName: "Model M", displayName: held)])
    let factory = IdentityOverAnything(deck)
    let id = DeviceID(persistentID: 0, fallback: DeviceID.Fallback(modelName: "Model M", displayName: asked))
    do {
        let session = try OutputSession.open(id, factory: factory)
        let units = session.capabilities.ref.displayName.unicodeScalars.map { String($0.value, radix: 16) }
        outcome.expect(false, "the open returned a session for \(units) although another spelling was asked for")
        session.close()
    } catch {
        outcome.expect(error.hresult == enumerationFailedHR, "the open answered \(hex(error.hresult)), not ENUMERATION_FAILED")
    }
    outcome.expect(deck.openCount == 1, "the card was opened \(deck.openCount) times, not once (not exercised)")
    outcome.expect(deck.backends.first?.callCount("ReleaseOutput") == 1, "the opened card was not closed (released) exactly once")
    return outcome
}

private func nameRuleChecks() {
    section("Round 11 (review 10, finding 9): names are equal only code unit by code unit, in C and in Swift")
    let composedNote = "\u{1D15E}"
    let splitNote = "\u{1D157}\u{1D165}"
    check("fixture: U+1D15E and U+1D157 U+1D165 are equal for Swift String == but differ in their UTF-16 code units",
          composedNote == splitNote && !composedNote.utf16.elementsEqual(splitNote.utf16), detail: "the premise of the two-spelling fixtures does not hold here")
    var good = bothPathsOutcome([IdentityFake(display: splitNote)], display: composedNote, hr: noDeviceHR, selected: -1)
    check("both paths: one card named U+1D157 U+1D165, asked for U+1D15E: distinct names, NO_DEVICE, nothing opened", good.ok, detail: good.reason)
    good = bothPathsOutcome([IdentityFake(display: composedNote), IdentityFake(display: splitNote)], display: composedNote, hr: 0, selected: 0)
    check("both paths: one card of each spelling, U+1D15E asked for: no twins, the first card is the match", good.ok, detail: good.reason)
    good = bothPathsOutcome([IdentityFake(display: composedNote), IdentityFake(display: splitNote)], display: splitNote, hr: 0, selected: 1)
    check("both paths: one card of each spelling, U+1D157 U+1D165 asked for: no cross-match, the second card is the match", good.ok, detail: good.reason)
    good = nameVerificationOutcome(held: splitNote, asked: composedNote)
    check("an opened card whose name is another spelling of the asked name is refused and closed once (ENUMERATION_FAILED)", good.ok, detail: good.reason)
    OutputSession.mutation = .namesCompareCanonically
    var bad = nameVerificationOutcome(held: splitNote, asked: composedNote)
    OutputSession.mutation = .none
    sessionControl("a session that compares names canonically accepts the other spelling of U+1D15E", bad, "the open returned a session for [\"1d157\", \"1d165\"] although another spelling was asked for")

    let precomposed = "R\u{e9}gie"
    let decomposed = "Re\u{301}gie"
    good = bothPathsOutcome([IdentityFake(display: decomposed)], display: precomposed, hr: noDeviceHR, selected: -1)
    check("both paths: composed and decomposed e-acute are two names: NO_DEVICE", good.ok, detail: good.reason)
    bad = bothPathsOutcome([IdentityFake(display: decomposed)], display: precomposed, hr: noDeviceHR, selected: -1, cMutation: 2)
    sessionControl("a C selector that compares canonically reports a different spelling present", bad, "the C selector answered 0, not \(hex(noDeviceHR))")
    good = bothPathsOutcome([IdentityFake(display: precomposed), IdentityFake(display: decomposed)], display: precomposed, hr: 0, selected: 0)
    check("both paths: one card of each e-acute spelling is no twin pair: the asked spelling is chosen", good.ok, detail: good.reason)
    bad = bothPathsOutcome([IdentityFake(display: precomposed), IdentityFake(display: decomposed)], display: precomposed, hr: 0, selected: 0, cMutation: 2)
    sessionControl("a C selector that compares canonically calls two distinct spellings twins", bad, "the C selector answered \(hex(enumerationFailedHR)), not 0")
}
