import DeckLinkKit
import DeckLinkKitTesting
import Foundation
import Synchronization

// v0.1.1: the threading contract of OutputSession after the reviews of the MK Wall lead and MK Studio's lead. Each rule has a NEGATIVE
// CONTROL that mutates kit code. The pure races (info, pool) cannot be seen by a deterministic run, so they have a probe or a source scan
// plus a stress run on the fake SDK.

/// Records what the session tells `misuseHandler`, then puts the default handler back.
private final class Misuse: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    init() { OutputSession.misuseHandler = { [self] message in lock.lock(); items.append(message); lock.unlock() } }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    func restore() { OutputSession.misuseHandler = { message in preconditionFailure("DeckLinkKit: \(message)") } }
}

private let kitRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ relative: String) -> String {
    (try? String(contentsOf: kitRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private func codeOnly(_ text: String) -> String {
    text.components(separatedBy: "\n").map { line -> String in
        if let r = line.range(of: "//") { return String(line[..<r.lowerBound]) }
        return line
    }.joined(separator: "\n")
}

// MARK: 1. info is guarded

private func infoRulesOutcome(_ text: String) -> Outcome {
    var outcome = Outcome()
    let code = codeOnly(text)
    outcome.expect(code.contains("infoBox.withLock"), "OutputSession does not keep its device description in a lock")
    outcome.expect(!code.contains("self.info = ") && !code.contains("private(set) var info"), "a plain, unguarded `info` is written on the driver thread")
    return outcome
}

private func infoStressOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    guard let backend = rig.fake.backends.first else { return Outcome(problems: ["no backend"]) }
    let snapshot = testDevice.snapshot
    let group = DispatchGroup()
    for _ in 0..<4 {
        group.enter()
        DispatchQueue.global().async {
            for _ in 0..<500 { backend.events.profileActivated?(snapshot) }
            group.leave()
        }
    }
    var reads = 0
    while group.wait(timeout: .now()) == .timedOut {
        if rig.session.capabilities.ref.persistentID == 0x1001, rig.session.info.modelName == "UltraStudio Monitor 3G" { reads += 1 }
    }
    outcome.expect(reads > 0 && rig.session.capabilities.ref.persistentID == 0x1001, "the description was unreadable during profile changes")
    return outcome
}

// MARK: 2. the observer cannot be freed under a running callback

/// Holds ONE completion inside the observer until the check releases it (bounded), so the detach always meets an SDK thread that
/// is inside: the outcome does not depend on where between two completions the detach happens to land.
private final class SlowObserver: OutputSessionObserver, @unchecked Sendable {
    let inside = Atomic<Int>(0)
    let entered = Atomic<Bool>(false)
    let holdNext = Atomic<Bool>(true)
    let release = DispatchSemaphore(value: 0)
    let calls = Counter()
    func sessionDidStart(hostTime: UInt64) {}
    func sessionDidStop() {}
    func sessionDidComplete(_ completion: Completion) {
        inside.add(1, ordering: .sequentiallyConsistent)
        calls.add()
        if holdNext.exchange(false, ordering: .sequentiallyConsistent) {
            entered.store(true, ordering: .sequentiallyConsistent)
            _ = release.wait(timeout: .now() + 3)
        }
        inside.subtract(1, ordering: .sequentiallyConsistent)
    }
    func sessionScheduleRefused(_ error: DeckLinkError) {}
}

private func detachOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    let observer = SlowObserver()
    rig.session.observer = observer   // before enableVideo: allowed
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    guard wait(seconds: 3, until: { observer.entered.load(ordering: .sequentiallyConsistent) }) else { return Outcome(problems: ["the observer was never called"]) }
    // An SDK thread is now held inside the observer. A correct detach reaches OutputSession.detachDrainProbe (just before it waits for the
    // drain); one that skips the drain returns instead. The observer stays held until the worker has done one of the two: no timed window.
    let done = DispatchSemaphore(value: 0)
    let reachedDrain = DispatchSemaphore(value: 0)
    let insideAtReturn = Atomic<Int>(-1)
    OutputSession.detachDrainProbe = { reachedDrain.signal() }
    defer { OutputSession.detachDrainProbe = nil }
    DispatchQueue.global().async {
        rig.session.detachObserver()
        insideAtReturn.store(observer.inside.load(ordering: .sequentiallyConsistent), ordering: .sequentiallyConsistent)
        done.signal()
    }
    // Poll both signals with a bounded wait (10 s in all). Neither: the detach never started or hung before the drain.
    var reached = false, returnedWhileHeld = false
    let deadline = DispatchTime.now() + 10
    while DispatchTime.now() < deadline, !reached, !returnedWhileHeld {
        reached = reachedDrain.wait(timeout: .now() + 0.01) == .success
        if !reached { returnedWhileHeld = done.wait(timeout: .now() + 0.01) == .success }
    }
    guard reached || returnedWhileHeld else {
        observer.release.signal()
        outcome.expect(false, "not exercised: detachObserver() neither reached the drain nor returned within 10 s while the observer was held")
        return outcome
    }
    // The correct path reached the drain with the observer still held: give the drain time to return early. A drain that does not wait
    // returns now with `inside == 1` and fails below; a correct one is still waiting when the observer is released.
    if reached { returnedWhileHeld = done.wait(timeout: .now() + 0.3) == .success }
    observer.release.signal()
    if !returnedWhileHeld {
        guard done.wait(timeout: .now() + 3) == .success else {
            outcome.expect(false, "detachObserver() did not return in 3 s after the observer was released")
            return outcome
        }
    }
    outcome.expect(insideAtReturn.load(ordering: .sequentiallyConsistent) == 0,
                   "detachObserver() returned while an SDK thread was still inside the observer (the guard could be freed under it)")
    let calls = observer.calls.count
    // Completions that came while the gate was closed were dropped (documented), and with them the app's next schedules: re-prime.
    if let pool = rig.pool { while let frame = pool.acquire() { rig.scheduleNext(rig.session, frame: frame) } }
    let before = rig.completions.count
    outcome.expect(wait(seconds: 3, until: { rig.completions.count >= before + 5 }), "completions stopped after detachObserver(): the gate was not opened again")
    outcome.expect(observer.calls.count == calls, "the observer was called after it was detached")
    return outcome
}

private func guardUsesDetachOutcome(_ text: String) -> Outcome {
    var outcome = Outcome()
    let code = codeOnly(text)
    outcome.expect(code.contains("session.detachObserver()") && code.contains("old.detachObserver()"), "OutputGuard does not use detachObserver()")
    outcome.expect(!code.contains("observer = nil"), "OutputGuard clears the observer without the gate (`observer = nil`)")
    return outcome
}

// MARK: 3. the pool is published behind the gate

private func poolPublishOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close(); OutputSession.poolStoreProbe = nil }
    let seen = NSLock()
    var gateOpenAtStore: [Bool] = []
    OutputSession.poolStoreProbe = { open in seen.lock(); gateOpenAtStore.append(open); seen.unlock() }
    var created: FramePool?
    do {
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        created = try rig.session.makeFramePool(count: 3)
    } catch { return Outcome(problems: ["\(error)"]) }
    seen.lock()
    outcome.expect(gateOpenAtStore == [false], "the pool was published with the gate open: \(gateOpenAtStore)")
    seen.unlock()
    // The gate is open again afterwards: completions flow.
    do {
        guard let pool = created else { return Outcome(problems: ["no pool"]) }
        rig.resumeFeeding()
        rig.pool = pool
        if let frame = pool.acquire() { rig.scheduleNext(rig.session, frame: frame) }
        try rig.session.startPlayback(at: 0, timeScale: 50_000)
    } catch { return Outcome(problems: ["\(error)"]) }
    outcome.expect(wait(seconds: 3, until: { rig.completions.count >= 5 }), "no completions after the pool was published: the gate stayed closed")
    return outcome
}

private func poolStressOutcome(waitSeconds: Double = 3) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    var starved: [Int] = []
    do {
        for cycle in 0..<25 {
            try rig.goOnAir()
            // Per cycle: the count is cumulative, so a bare `>= 3` is true from the second cycle on and the cycle would be released at once.
            let before = rig.completions.count
            if !wait(seconds: waitSeconds, until: { rig.completions.count >= before + 3 }) { starved.append(cycle) }
            rig.session.releaseOutput()
        }
    } catch { return Outcome(problems: ["\(error)"]) }
    outcome.expect(starved.isEmpty, "cycles without 3 fresh completions (of 25): \(starved)")
    return outcome
}

// MARK: 4. no waiting call inside a callback

private func insideCallbackOutcome() -> Outcome {
    var outcome = Outcome()
    let misuse = Misuse()
    defer { misuse.restore() }
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    let fired = Atomic<Bool>(false)
    rig.onEachCompletion = { _ in
        guard !fired.exchange(true, ordering: .sequentiallyConsistent) else { return }
        rig.session.close()
        rig.session.releaseOutput()
        rig.session.disableVideo()
        _ = try? rig.session.stopPlayback()
        rig.session.detachObserver()
    }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    guard wait(seconds: 3, until: { fired.load(ordering: .sequentiallyConsistent) }), wait(seconds: 2, until: { misuse.all.count >= 5 }) else {
        outcome.expect(false, "the misuse handler heard \(misuse.all.count) of 5 calls inside a callback: \(misuse.all)")
        rig.stopFeeding()
        return outcome
    }
    for name in ["close", "releaseOutput", "disableVideo", "stopPlayback", "detachObserver"] {
        outcome.expect(misuse.all.contains { $0.contains(name) }, "\(name) inside a callback was not reported")
    }
    outcome.expect(rig.session.isOpen, "close() inside a callback went ahead")
    rig.stopFeeding()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { rig.session.close(); done.signal() }   // the owner thread's close works
    outcome.expect(done.wait(timeout: .now() + 3) == .success && !rig.session.isOpen, "close() from the owner thread did not work afterwards")
    return outcome
}

// MARK: 5. a stop that failed does not end the watch

private func failedStopOutcome() -> Outcome {
    var outcome = Outcome()
    let clock = ManualHostClock()
    guard let rig = Rig(scenario: .failsCall("StopScheduledPlayback", Int32(bitPattern: 0x8000_4005)), clock: clock.hostClock) else { return Outcome(problems: ["rig"]) }
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(clock: clock.hostClock), wake: .appTick, factory: rig.fake)
    defer { guardian.shutdown(); rig.close() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    outcome.expect(guardian.verdict(now: clock.now) != .idle, "not watching while on air")
    do {
        try rig.session.stopPlayback()
        outcome.expect(false, "a failing StopScheduledPlayback did not throw")
    } catch {
        outcome.expect(error.call == "StopScheduledPlayback", "\(error)")
    }
    outcome.expect(guardian.verdict(now: clock.now) != .idle, "the watch ended although StopScheduledPlayback failed: the device may still be playing and nothing watches it")
    // A stop that works ends the watch.
    rig.fake.setScenario(.healthy)
    _ = try? rig.session.stopPlayback()
    outcome.expect(guardian.verdict(now: clock.now) == .idle, "a successful stop did not end the watch")
    return outcome
}

// MARK: 6. callbacks are set only while nothing can run

private func liveSetOutcome() -> Outcome {
    var outcome = Outcome()
    let misuse = Misuse()
    defer { misuse.restore() }
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    rig.session.onDeviceRemoved = nil   // before enableVideo
    outcome.expect(misuse.all.isEmpty, "setting a callback before enableVideo was reported: \(misuse.all)")
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    rig.session.onDeviceRemoved = nil
    rig.session.onProfileChanging = nil
    rig.session.observer = nil
    outcome.expect(misuse.all.count == 3, "setting callbacks on a live session was reported \(misuse.all.count) times, not 3: \(misuse.all)")
    rig.stopFeeding()
    rig.session.releaseOutput()
    rig.session.onDeviceRemoved = nil   // gate closed: allowed
    outcome.expect(misuse.all.count == 3, "setting a callback after releaseOutput was reported")
    return outcome
}


// MARK: v0.2.0 review: the rare callbacks can be set while the cable is pulled

/// `open` registers the device events with the gate open, and the app sets `onDeviceRemoved` right after it, before `enableVideo`. A
/// cable pull in that window read the plain closure variable on the driver's thread while the owner thread wrote it (a data race on a
/// two-word value). The check pulls the cable from another thread while the store is in progress: the removal must wait for the store
/// and then reach the new handler, exactly once.
private func rareCallbackStoreOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close(); OutputSession.callbackStoreProbe = nil }
    let heard = Counter()
    let started = DispatchSemaphore(value: 0)
    let removed = DispatchSemaphore(value: 0)
    var removalFinishedDuringStore = false
    OutputSession.callbackStoreProbe = {
        OutputSession.callbackStoreProbe = nil
        Thread.detachNewThread {
            started.signal()
            rig.fake.unplug(persistentID: testDevice.persistentID)
            removed.signal()
        }
        _ = started.wait(timeout: .now() + 3)
        // With the lock the removal waits for this store; without it, it reads the old (nil) handler and returns at once.
        removalFinishedDuringStore = removed.wait(timeout: .now() + 1) == .success
    }
    rig.session.onDeviceRemoved = { heard.add() }
    if !removalFinishedDuringStore { _ = removed.wait(timeout: .now() + 3) }
    outcome.expect(!removalFinishedDuringStore, "a cable pull finished while onDeviceRemoved was being stored: the driver thread read it without a lock")
    outcome.expect(heard.count == 1, "the cable pull during the store reached the new handler \(heard.count) times, not once")
    return outcome
}

// MARK: v0.2.0 review 2 (3): a device event after close() and the last release

/// The fake SDK keeps the backend, and with it the event closures, after the session is closed and gone, and still announces the pull
/// (the real bridge unsubscribes in `close()`). The closure must find its closed gate without touching the session. The old path read
/// the gate through the session: with the mutation the check counts that touch instead of making it.
private func deadSessionEventOutcome() -> Outcome {
    var outcome = Outcome()
    let fake = FakeDeckLink(devices: [testDevice], framePeriod: framePeriod)
    let removed = Counter(), changing = Counter(), activated = Counter()
    OutputSession.deadSessionTouches.withLock { $0 = 0 }
    weak var weakSession: OutputSession?
    do {
        guard let session = try? OutputSession.open(testID, factory: fake) else { return Outcome(problems: ["open"]) }
        weakSession = session
        session.onDeviceRemoved = { removed.add() }
        session.onProfileChanging = { _ in changing.add() }
        session.onProfileActivated = { _ in activated.add() }
        session.close()
    }
    outcome.expect(weakSession == nil, "the session is still alive: the check does not test a dead session")
    guard let events = fake.backends.first?.events else { return Outcome(problems: ["no backend"]) }
    // Each of the three device-event closures on its own, and the touches it made of the dead session.
    func touches() -> Int { OutputSession.deadSessionTouches.withLock { $0 } }
    events.deviceRemoved?()
    outcome.expect(touches() == 0, "the removal event touched the dead session \(touches()) times")
    let afterRemoved = touches()
    events.profileChanging?(true)
    outcome.expect(touches() == afterRemoved, "the profile-changing event touched the dead session \(touches() - afterRemoved) times")
    let afterChanging = touches()
    events.profileActivated?(testDevice.snapshot)
    outcome.expect(touches() == afterChanging, "the profile-activated event touched the dead session \(touches() - afterChanging) times")
    fake.unplug(persistentID: testDevice.persistentID)
    outcome.expect(removed.count == 0 && changing.count == 0 && activated.count == 0,
                   "the app's callbacks ran after close(): removed \(removed.count), changing \(changing.count), activated \(activated.count)")
    return outcome
}

// MARK: v0.2.0 review 2 (4): replacing a rare callback does not run app teardown under the lock

/// An app object whose `deinit` reads a rare callback of the session, held only by the handler that is being replaced.
private final class DeinitReader: @unchecked Sendable {
    weak var session: OutputSession?
    let ran: Counter
    init(_ session: OutputSession, _ ran: Counter) { self.session = session; self.ran = ran }
    deinit {
        _ = session?.onDeviceRemoved
        ran.add()
    }
}

private func rareReplaceOutcome() -> Outcome {
    var outcome = Outcome()
    let fake = FakeDeckLink(devices: [testDevice], framePeriod: framePeriod)
    guard let session = try? OutputSession.open(testID, factory: fake) else { return Outcome(problems: ["open"]) }
    defer { session.close() }
    OutputSession.rareLockReentries.withLock { $0 = 0 }
    let ran = Counter()
    for replacement in [false, true] {
        var reader: DeinitReader? = DeinitReader(session, ran)
        session.onDeviceRemoved = { [reader] in _ = reader }
        reader = nil
        let before = ran.count
        session.onDeviceRemoved = replacement ? { } : nil   // the old handler goes here, and its object with it
        outcome.expect(ran.count == before + 1, "the displaced handler's object was not released (\(ran.count - before))")
    }
    let reentries = OutputSession.rareLockReentries.withLock { $0 }
    outcome.expect(reentries == 0, "the displaced handler was destroyed under rareLock: its deinit re-entered the lock \(reentries) times")
    return outcome
}

// MARK: v0.2.0 review (MK Wall): the device's own events still arrive after disableVideo

/// A forced profile change: the app hears `onProfileChanging(true)`, hops to its owner thread and calls `disableVideo()` (as the guide
/// says), then waits for `onProfileActivated`. Before v0.2.0 disable and release closed the one gate that the device events also used,
/// so the activation (and the new device description) and a later cable pull were dropped until the next `enableVideo`: the app waited
/// for the new profile for ever. After `close()` nothing may arrive, and a release from inside such an event is still a misuse.
private func lifecycleAfterDisableOutcome() -> Outcome {
    var outcome = Outcome()
    let misuse = Misuse()
    defer { misuse.restore() }
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    guard let backend = rig.fake.backends.first else { return Outcome(problems: ["no backend"]) }
    let changing = Counter(), activated = Counter(), removed = Counter()
    rig.session.onProfileChanging = { _ in changing.add() }
    rig.session.onProfileActivated = { _ in activated.add() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    backend.events.profileChanging?(true)
    outcome.expect(changing.count == 1, "the forced profile change reached the app \(changing.count) times, not once")
    rig.stopFeeding()
    rig.session.disableVideo()   // the owner thread, after the hop
    backend.events.profileActivated?(testDevice.snapshot)
    outcome.expect(activated.count == 1, "after disableVideo the profile activation reached the app \(activated.count) times, not once: the app waits for it for ever")
    rig.session.onDeviceRemoved = { removed.add(); rig.session.releaseOutput() }   // a release inside the event: reported, not done
    rig.session.releaseOutput()
    backend.events.deviceRemoved?()
    outcome.expect(removed.count == 1, "after releaseOutput a cable pull reached the app \(removed.count) times, not once")
    outcome.expect(misuse.all.count == 1, "releaseOutput inside onDeviceRemoved was reported \(misuse.all.count) times, not once: \(misuse.all)")
    rig.session.close()
    backend.events.profileActivated?(testDevice.snapshot)
    backend.events.deviceRemoved?()
    outcome.expect(activated.count == 1 && removed.count == 1, "device events reached the app after close()")
    return outcome
}

// MARK: v0.1.2 (1): a completion the gate drops cannot leak a pool slot

/// The bridge frees a completed slot BEFORE it calls the completion callback, so whatever the Swift gate drops, the slot is free. The
/// check drops completions behind a closed gate (`detachObserver` waits for a slow observer while the card goes on completing), then
/// every slot must be acquirable. The fake can also model a bridge that frees the slot only when the app acknowledges (after the gate).
/// Blocks the SDK thread inside the observer until the check lets it go: the window in which the gate is closed is then the check's, not
/// a race between the SDK thread and the thread that reopens the gate (which only a throttled process loses).
private final class HeldObserver: OutputSessionObserver, @unchecked Sendable {
    let entered = Atomic<Bool>(false)
    let release = DispatchSemaphore(value: 0)
    private let once = Atomic<Bool>(false)
    func sessionDidStart(hostTime: UInt64) {}
    func sessionDidStop() {}
    func sessionDidComplete(_ completion: Completion) {
        guard !once.exchange(true, ordering: .sequentiallyConsistent) else { return }
        entered.store(true, ordering: .sequentiallyConsistent)
        _ = release.wait(timeout: .now() + 5)
    }
    func sessionScheduleRefused(_ error: DeckLinkError) {}
}

private func gateDropOutcome(freesSlotBeforeCallback: Bool) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    rig.fake.freesSlotBeforeCallback = freesSlotBeforeCallback
    rig.onEachCompletion = { completion in
        // A bridge that frees only after the gate: the app's own callback (which only runs when the gate let the completion through) frees it.
        if !freesSlotBeforeCallback, let frame = completion.frame { rig.fake.backends.first?.freeSlot(frame.index) }
    }
    let observer = HeldObserver()
    rig.session.observer = observer
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    guard wait(seconds: 3, until: { observer.entered.load(ordering: .sequentiallyConsistent) }) else { observer.release.signal(); return Outcome(problems: ["no completion reached the observer"]) }
    // The SDK thread is held inside the observer. detachObserver() closes the gate and drains behind it; a completion that arrives on
    // another SDK thread in that window is dropped by the gate (deterministic, whatever the load).
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { rig.session.detachObserver(); done.signal() }
    guard wait(seconds: 3, until: { !rig.session.callbackGateIsOpen }), let backend = rig.fake.backends.first, let pool = rig.pool else {
        observer.release.signal()
        return Outcome(problems: ["the gate never closed, or no pool"])
    }
    let sent = backend.deliverOneCompletionNow()
    observer.release.signal()
    outcome.expect(done.wait(timeout: .now() + 3) == .success, "detachObserver() did not return")
    rig.stopFeeding()
    usleep(300_000)               // what the card still has in flight completes with the gate open again
    let scheduled = backend.scheduleVideoCount
    let delivered = rig.completions.count
    outcome.expect(sent, "no frame was scheduled to deliver while the gate was closed")
    outcome.expect(scheduled - delivered > 0, "no completion was dropped by the gate (\(scheduled) scheduled, \(delivered) delivered): the check proves nothing")
    var free = 0
    while pool.acquire() != nil { free += 1 }
    outcome.expect(free == pool.count, "\(pool.count - free) of \(pool.count) pool slots are leaked after \(scheduled - delivered) completions were dropped by the gate")
    return outcome
}

// MARK: v0.1.2 (3, 4): onStall must not reopen or shut down on the guard's own thread

private func onGuardThreadOutcome() -> Outcome {
    var outcome = Outcome()
    let misuse = Misuse()
    defer { misuse.restore() }
    guard let rig = Rig(scenario: .neverCompletes, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(), wake: .ownDeadline, factory: rig.fake)
    defer { guardian.shutdown(); rig.close() }
    let shutdownMs = Atomic<Int>(-1)
    guardian.onStall = { _ in
        _ = guardian.reopen { }                            // on the deadline thread: forbidden
        let begin = Date()
        guardian.shutdown()                                // on the deadline thread: forbidden (it would wait for itself)
        shutdownMs.store(Int(Date().timeIntervalSince(begin) * 1000), ordering: .sequentiallyConsistent)
    }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    guard wait(seconds: 4, until: { shutdownMs.load(ordering: .sequentiallyConsistent) >= 0 }) else {
        outcome.expect(false, "onStall never finished: shutdown() on the guard's own thread hung")
        return outcome
    }
    outcome.expect(misuse.all.contains { $0.contains("reopen") }, "reopen on the guard's thread was not reported: \(misuse.all)")
    outcome.expect(misuse.all.contains { $0.contains("shutdown") }, "shutdown on the guard's thread was not reported: \(misuse.all)")
    outcome.expect(rig.fake.openCount == 1, "reopen ran on the guard's thread: the card was opened \(rig.fake.openCount) times")
    outcome.expect(shutdownMs.load(ordering: .sequentiallyConsistent) < 200, "shutdown() on the guard's own thread waited \(shutdownMs.load(ordering: .sequentiallyConsistent)) ms for itself")
    // From the owner thread reopen works.
    rig.fake.setScenario(.healthy)
    let result = guardian.reopen { rig.session = guardian.session; try rig.goOnAir() }
    outcome.expect(result == .reopened || result == .refusedByPolicy, "reopen from the owner thread answered \(result)")
    return outcome
}


// MARK: v0.1.3: the deadline thread's id is forgotten when it exits

private func staleThreadOutcome() -> Outcome {
    var outcome = Outcome()
    let misuse = Misuse()
    defer { misuse.restore() }
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(), wake: .ownDeadline, factory: rig.fake)
    outcome.expect(wait(seconds: 2, until: { guardian.hasDeadlineThread }), "the deadline thread never started")
    guardian.shutdown()
    outcome.expect(!guardian.hasDeadlineThread, "after shutdown() the guard still holds the id of its exited thread (the system may give it to another thread)")
    // A later shutdown (deinit does this) and a reopen from other threads are not the guard's own thread.
    let done = DispatchSemaphore(value: 0)
    for _ in 0..<8 {
        DispatchQueue.global().async { guardian.shutdown(); done.signal() }
    }
    for _ in 0..<8 { _ = done.wait(timeout: .now() + 3) }
    outcome.expect(misuse.all.isEmpty, "a later shutdown() from another thread was reported as misuse: \(misuse.all.first ?? "")")
    return outcome
}

func runThreadingChecks() {
    section("v0.1.1 (1): the device description is guarded")
    var good = infoRulesOutcome(source("Sources/DeckLinkKit/Output/OutputSession.swift"))
    check("`info` lives in a lock (written on the driver thread by a profile change, read on the owner thread)", good.ok, detail: good.reason)
    var bad = infoRulesOutcome(source("Sources/DeckLinkKit/Output/OutputSession.swift").replacingOccurrences(of: "self.infoBox.withLock { $0 = DeviceInfo(capabilities: activated) }", with: "self.info = DeviceInfo(capabilities: activated)"))
    negativeControl("the v0.1.0 line (a plain `self.info = ...` on the driver thread) is found by the scan", caught: !bad.ok, reason: bad.reason)
    good = infoStressOutcome()
    check("stress: 2000 profile changes from 4 threads while the owner reads the description", good.ok, detail: good.reason)

    section("v0.1.1 (2): the observer cannot be freed under a running callback")
    good = detachOutcome()
    check("detachObserver() waits for an SDK thread inside the observer, then opens the gate again", good.ok, detail: good.reason)
    OutputSession.mutation = .detachSkipsDrain
    bad = detachOutcome()
    OutputSession.mutation = .none
    negativeControl("a detach that only clears the observer returns under a running callback",
                    caught: !bad.ok && bad.reason.contains("still inside the observer"), reason: bad.reason)
    let guardText = source("Sources/DeckLinkKit/Watchdog/OutputGuard.swift")
    good = guardUsesDetachOutcome(guardText)
    check("OutputGuard.shutdown() and reopen() remove the observer with detachObserver()", good.ok, detail: good.reason)
    bad = guardUsesDetachOutcome(guardText.replacingOccurrences(of: "session.detachObserver()", with: "session.observer = nil"))
    negativeControl("the v0.1.0 shutdown (`session.observer = nil`) is found by the scan", caught: !bad.ok, reason: bad.reason)

    section("v0.1.1 (3): the pool is published behind the gate")
    good = poolPublishOutcome()
    check("makeFramePool publishes the pool with the gate closed and opens it again", good.ok, detail: good.reason)
    OutputSession.mutation = .poolStoredWhileGateOpen
    bad = poolPublishOutcome()
    OutputSession.mutation = .none
    negativeControl("a pool published while the gate is open (a race with the completion path)", caught: !bad.ok, reason: bad.reason)
    good = poolStressOutcome()
    check("stress: 25 enable / pool / release cycles with completions flowing in every cycle", good.ok, detail: good.reason)
    OutputSession.mutation = .enableDoesNotReopenGate
    bad = poolStressOutcome(waitSeconds: 0.2)
    OutputSession.mutation = .none
    negativeControl("a gate that stays closed after the first release starves every later cycle", caught: !bad.ok, reason: bad.reason)

    section("v0.1.1 (4): close, release, disable, stop and detach are not allowed inside a callback")
    good = insideCallbackOutcome()
    check("each of the five calls inside onCompletion is reported and does nothing; the owner thread's close() still works", good.ok, detail: good.reason)
    OutputSession.mutation = .allowsCallInsideCallback
    bad = insideCallbackOutcome()
    OutputSession.mutation = .none
    negativeControl("the v0.1.0 behaviour: the calls go ahead inside the callback", caught: !bad.ok, reason: bad.reason)

    section("v0.1.1 (5): a failed stop does not end the watch")
    good = failedStopOutcome()
    check("StopScheduledPlayback failing keeps the guard watching; a successful stop ends it", good.ok, detail: good.reason)
    OutputSession.mutation = .stopNotifiesBeforeResult
    bad = failedStopOutcome()
    OutputSession.mutation = .none
    negativeControl("telling the observer before the SDK answered (the v0.1.0 order)", caught: !bad.ok, reason: bad.reason)

    section("v0.1.1 (6): callbacks and the observer are set only while nothing can run")
    good = liveSetOutcome()
    check("setting them before enableVideo or after releaseOutput is fine; on a live session it is reported", good.ok, detail: good.reason)
    OutputSession.mutation = .allowsLiveCallbackSet
    bad = liveSetOutcome()
    OutputSession.mutation = .none
    negativeControl("callbacks that may be changed on a live session", caught: !bad.ok, reason: bad.reason)

    section("v0.2.0 review: onDeviceRemoved and the profile callbacks are stored behind a short lock")
    good = rareCallbackStoreOutcome()
    check("a cable pull while onDeviceRemoved is being set (between open and enableVideo) waits for the store and reaches the new handler", good.ok, detail: good.reason)
    OutputSession.mutation = .rareCallbacksUnlocked
    bad = rareCallbackStoreOutcome()
    OutputSession.mutation = .none
    negativeControl("a driver thread that reads onDeviceRemoved without the lock (before v0.2.0)", caught: !bad.ok, reason: bad.reason)

    section("v0.2.0 review 2 (3): a device event after close() and the last release")
    good = deadSessionEventOutcome()
    check("the SDK announces the pull after the session was closed and freed: no crash, the app is not called, the session is not touched", good.ok, detail: good.reason)
    for (name, mutation) in [("every device event", OutputSessionMutation.deviceEventsReadGateThroughSelf),
                             ("the removal event alone", .removedEventReadsGateThroughSelf),
                             ("the profile-changing event alone", .profileChangingEventReadsGateThroughSelf),
                             ("the profile-activated event alone", .profileActivatedEventReadsGateThroughSelf)] {
        OutputSession.mutation = mutation
        bad = deadSessionEventOutcome()
        OutputSession.mutation = .none
        negativeControl("\(name) reading the gate through the (dead) session", caught: !bad.ok, reason: bad.reason)
    }

    section("v0.2.0 review 2 (4): replacing a rare callback does not run app teardown under rareLock")
    good = rareReplaceOutcome()
    check("a handler whose object reads onDeviceRemoved in its deinit can be replaced and cleared", good.ok, detail: good.reason)
    OutputSession.mutation = .rareStoreReleasesUnderLock
    bad = rareReplaceOutcome()
    OutputSession.mutation = .none
    negativeControl("the displaced handler destroyed under the lock (the deinit would re-enter it)", caught: !bad.ok, reason: bad.reason)

    section("v0.2.0 review: the device's events (cable pull, profile change) reach the app until close()")
    good = lifecycleAfterDisableOutcome()
    check("a forced profile change, disableVideo, then the activation: delivered; a cable pull after releaseOutput too; nothing after close()", good.ok, detail: good.reason)
    OutputSession.mutation = .deviceEventsBehindFrameGate
    bad = lifecycleAfterDisableOutcome()
    OutputSession.mutation = .none
    negativeControl("device events behind the frame gate: dropped after disableVideo until the next enableVideo (before v0.2.0)", caught: !bad.ok, reason: bad.reason)

    section("v0.1.2 (1): a completion that the Swift gate drops cannot leak a pool slot")
    good = gateDropOutcome(freesSlotBeforeCallback: true)
    check("completions dropped behind a closed gate: every pool slot is acquirable again (the bridge frees it before the callback)", good.ok, detail: good.reason)
    bad = gateDropOutcome(freesSlotBeforeCallback: false)
    negativeControl("a bridge that frees the slot only after the gate leaks the slot of every dropped completion", caught: !bad.ok, reason: bad.reason)

    section("v0.1.2 (3, 4): reopen and shutdown are not allowed on the guard's own thread")
    good = onGuardThreadOutcome()
    check("reopen(route:) and shutdown() inside onStall are reported, do nothing and do not hang; from the owner thread reopen works", good.ok, detail: good.reason)
    OutputGuard.mutation = .allowsOwnThreadCalls
    bad = onGuardThreadOutcome()
    OutputGuard.mutation = .none
    negativeControl("the v0.1.1 behaviour: reopen runs on the deadline thread and shutdown waits for itself", caught: !bad.ok, reason: bad.reason)

    section("v0.1.3: the deadline thread's id is forgotten when it exits")
    good = staleThreadOutcome()
    check("after shutdown() the guard holds no thread id; a later shutdown() from any thread is not misuse", good.ok, detail: good.reason)
    OutputGuard.mutation = .keepsGuardThreadAfterExit
    bad = staleThreadOutcome()
    OutputGuard.mutation = .none
    negativeControl("a guard that keeps the id of its exited thread (a recycled id would be reported as misuse)", caught: !bad.ok, reason: bad.reason)
}
