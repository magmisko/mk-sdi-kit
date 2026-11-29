import CoreVideo
import DeckLinkKit
import DeckLinkKitTesting
import Foundation
import Synchronization

// The guard on the fake SDK: the stall of both kinds, device going, the one bounded re-open, recovery, no wake-ups off air, the app's own
// tick. Real threads and real time with the production bounds (300 ms floor).

private func makeGuard(_ rig: Rig, mutation: WatchdogMutation = .none, wake: OutputGuard.Wake = .ownDeadline) -> OutputGuard {
    OutputGuard(session: rig.session, watchdog: fastWatchdog(mutation: mutation, clock: rig.session.clock), wake: wake, factory: rig.fake)
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [StallReport] = []
    private var stamps: [Date] = []
    func add(_ report: StallReport) { lock.lock(); items.append(report); stamps.append(Date()); lock.unlock() }
    var all: [StallReport] { lock.lock(); defer { lock.unlock() }; return items }
    var times: [Date] { lock.lock(); defer { lock.unlock() }; return stamps }
}

// MARK: stalls

private func neverCompletesOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .neverCompletes, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, mutation: mutation)
    defer { guardian.shutdown(); rig.close() }
    let reports = Reports()
    guardian.onStall = { reports.add($0) }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    let begin = Date()
    guard wait(seconds: 3, until: { !reports.all.isEmpty }), let report = reports.all.first, let at = reports.times.first else {
        outcome.expect(false, "no stall was reported in 3 s with a card that takes every call and sends no completion")
        return outcome
    }
    let seconds = at.timeIntervalSince(begin)
    outcome.expect(report.kind == .noFirstCompletion, "the kind is \(report.kind), not noFirstCompletion")
    outcome.expect(seconds >= 0.25 && seconds <= 1.3, "the stall was found after \(String(format: "%.0f", seconds * 1000)) ms, not within 250 to 1300 ms")
    outcome.expect(guardian.isStalled && guardian.stalls == 1, "stalled \(guardian.isStalled), stalls \(guardian.stalls)")
    outcome.expect(guardian.counters.completed == 0, "\(guardian.counters.completed) completions counted on a silent card")
    let verdict = guardian.verdict(now: rig.session.clock.now())
    if case .stalled(let kind, _) = verdict { outcome.expect(kind == .noFirstCompletion, "verdict kind \(kind)") } else { outcome.expect(false, "verdict \(verdict) after the report") }
    return outcome
}

private final class VerdictBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stalled: String?
    private var seen = false
    func set(_ verdict: Verdict) {
        lock.lock(); defer { lock.unlock() }
        seen = true
        if case .stalled(let kind, _) = verdict { stalled = "\(kind)" }
    }
    var result: (seen: Bool, stalled: String?) { lock.lock(); defer { lock.unlock() }; return (seen, stalled) }
}

/// Round 16 (the guard flake diagnosis): a completion counted before its time was stored let a merge in between take the new count with
/// the time of no completion (0 at the first one) and judge a healthy start stalled at once, which spends the one re-open on air.
/// Forced: the probe judges right after the first completion was counted.
private func countBeforeTimeOutcome(_ mutation: OutputGuard.Mutation = .none) -> Outcome {
    var outcome = Outcome()
    OutputGuard.mutation = mutation
    defer { OutputGuard.mutation = .none; OutputGuard.completionCountedProbe = nil }
    guard let rig = Rig(scenario: .healthy) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, wake: .appTick)
    defer { guardian.shutdown(); rig.close() }
    let clock = rig.session.clock
    let box = VerdictBox()
    let probed = Counter()
    OutputGuard.completionCountedProbe = { [weak guardian] in
        guard probed.count == 0, let guardian else { return }
        box.set(guardian.verdict(now: clock.now()))   // recorded BEFORE the count: the owner reads it only once probed.count is 1
        probed.add()
    }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    outcome.expect(wait(seconds: 5, until: { probed.count == 1 }), "not exercised: no completion reached the probe")
    // The probe stays set until the guard is shut down and the rig closed (the defers): the SDK thread never loads it mid-clear.
    let seen = box.result
    outcome.expect(seen.seen, "not exercised: the probe did not judge")
    if let kind = seen.stalled { outcome.expect(false, "a healthy start was judged stalled (\(kind)) at its first completion") }
    return outcome
}

/// The window is long for the kit's run (the check binary runs at background priority while the owner broadcasts: a 3 s window was
/// missed once by starvation, not by the kit, 1 of 4 runs at 85ecda2) and short for the control, whose guard never reports.
private func stopsMidRunOutcome(_ mutation: WatchdogMutation, window: Double = 30) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .stopsAfter(30)) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, mutation: mutation)
    defer { guardian.shutdown(); rig.close() }
    let reports = Reports()
    guardian.onStall = { reports.add($0) }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    outcome.expect(wait(seconds: 2, until: { rig.completions.count >= 30 }), "only \(rig.completions.count) completions came")
    let lastCompletion = Date()
    guard wait(seconds: window, until: { !reports.all.isEmpty }), let report = reports.all.first, let at = reports.times.first else {
        outcome.expect(false, "no stall in \(Int(window)) s after the completions stopped (completions: \(rig.completions.count))")
        return outcome
    }
    let seconds = at.timeIntervalSince(lastCompletion)
    outcome.expect(report.kind == .completionsStopped, "the kind is \(report.kind), not completionsStopped")
    // Never early. Late only by starvation here: the bound itself is judged on a fake clock in the judge checks.
    outcome.expect(seconds >= 0.1 && seconds <= window, "the stall was found \(String(format: "%.0f", seconds * 1000)) ms after the last completion")
    outcome.expect(guardian.counters.completed >= 30, "\(guardian.counters.completed) completions counted")
    return outcome
}

private func deviceGoingFlushOutcome(sessionMutation: OutputSessionMutation, judge: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    OutputSession.mutation = sessionMutation
    defer { OutputSession.mutation = .none }
    guard let rig = Rig(scenario: .flushesThenRemoved(after: 25)) else { return Outcome(problems: ["rig"]) }
    rig.feedsOnFlush = false
    let guardian = makeGuard(rig, mutation: judge)
    defer { guardian.shutdown(); rig.close() }
    let removed = Counter()
    rig.session.onDeviceRemoved = { removed.add() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    var verdict = Verdict.idle
    let found = wait(seconds: 3, until: {
        verdict = guardian.verdict(now: rig.session.clock.now())
        if case .deviceGoing = verdict { return true }
        return false
    })
    outcome.expect(found, "the verdict stays \(verdict) after the card flushed its frames")
    if case .deviceGoing(let flushed, _) = verdict { outcome.expect(flushed >= 1, "deviceGoing without a flushed frame") }
    outcome.expect(wait(seconds: 2, until: { removed.count == 1 }), "the removal never reached the app")
    return outcome
}

private func deviceGoingRefusedOutcome(sessionMutation: OutputSessionMutation) -> Outcome {
    var outcome = Outcome()
    OutputSession.mutation = sessionMutation
    defer { OutputSession.mutation = .none }
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig)
    defer { guardian.shutdown(); rig.close() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    outcome.expect(wait(seconds: 2, until: { rig.completions.count >= 10 }), "no completions before the failure")
    // The cable is pulled: ScheduleVideoFrame now fails 0x80000008 while the pending frames are still coming back.
    rig.fake.setScenario(.failsCall("ScheduleVideoFrame", Int32(bitPattern: 0x8000_0008)))
    var verdict = Verdict.idle
    let found = wait(seconds: 3, until: {
        verdict = guardian.verdict(now: rig.session.clock.now())
        if case .deviceGoing(_, let refused) = verdict { return refused >= 1 }
        return false
    })
    outcome.expect(found, "the verdict stays \(verdict) while ScheduleVideoFrame fails")
    return outcome
}

// MARK: re-open

/// Stall on the first open, healthy after the re-open: the guard re-opens once and the output recovers.
private func recoveryOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .neverCompletes) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, mutation: mutation)
    defer { guardian.shutdown(); rig.close() }
    let results = ResultsBox()
    guardian.onStall = { _ in
        rig.fake.setScenario(.healthy)   // the replug cured it
        DispatchQueue.global().async {   // the owner thread's stand-in: reopen is never called on the guard's own thread
            let result = guardian.reopen {
                rig.session = guardian.session
                try rig.goOnAir()
            }
            results.add(result)
        }
    }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    guard wait(seconds: 6, until: { !results.all.isEmpty }) else {
        outcome.expect(false, "no stall, so no re-open")
        return outcome
    }
    outcome.expect(results.all.first == .reopened, "the re-open answered \(String(describing: results.all.first)), not .reopened")
    outcome.expect(rig.fake.openCount == 2, "the card was opened \(rig.fake.openCount) times, not twice")
    outcome.expect(wait(seconds: 5, until: { rig.completions.count >= 20 && guardian.recoveries >= 1 && !guardian.isStalled }),
                   "no recovery on the re-opened card: completions \(rig.completions.count), recoveries \(guardian.recoveries), stalled \(guardian.isStalled)")
    outcome.expect(guardian.reopens == 1, "reopens \(guardian.reopens)")
    return outcome
}

/// v0.2.0: the re-open's route fails after the new card's output was enabled (here the frame pool cannot be made). The guard must not
/// leave that output enabled: the card would stay busy, holding a black or frozen picture, until the app happens to close it.
private func failedReopenOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .neverCompletes) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig)
    defer { guardian.shutdown(); rig.close() }
    let results = ResultsBox()
    let enabledAfter = ResultsBox()
    guardian.onStall = { _ in
        rig.fake.setScenario(.failsCall("CreateVideoFrame", Int32(bitPattern: 0x8000_4005)))
        DispatchQueue.global().async {
            let result = guardian.reopen {
                rig.session = guardian.session
                try rig.goOnAir()
            }
            // Read before anyone cleans up: what the guard itself left behind.
            enabledAfter.add(rig.fake.backends.last?.isVideoEnabled == true ? .reopened : .refusedByPolicy)
            results.add(result)
        }
    }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    guard wait(seconds: 6, until: { !results.all.isEmpty }) else {
        outcome.expect(false, "no stall, so no re-open")
        return outcome
    }
    rig.fake.setScenario(.healthy)
    if case .failed = results.all.first {} else {
        outcome.expect(false, "the re-open answered \(String(describing: results.all.first)), not .failed")
    }
    outcome.expect(rig.fake.backends.count == 2, "\(rig.fake.backends.count) backends, not 2")
    outcome.expect(enabledAfter.all.first == .refusedByPolicy,
                   "after the failed re-open the new card's output is still enabled (busy, with no pictures scheduled)")
    return outcome
}

private final class ResultsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ReopenResult] = []
    func add(_ r: ReopenResult) { lock.lock(); items.append(r); lock.unlock() }
    var all: [ReopenResult] { lock.lock(); defer { lock.unlock() }; return items }
}

/// A card that stays silent after every re-open: ONE re-open per start, then it stays stalled; the operator's Start allows one more.
private func boundedOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .neverCompletes, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, mutation: mutation)
    defer { guardian.shutdown(); rig.close() }
    let results = ResultsBox()
    guardian.onStall = { _ in
        DispatchQueue.global().async {   // hop to the owner thread's stand-in
            results.add(guardian.reopen {
                rig.session = guardian.session
                try rig.goOnAir()
            })
        }
    }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    _ = wait(seconds: 8, until: { results.all.count >= 2 })
    usleep(250_000)
    outcome.expect(results.all.first == .reopened, "the first stall's re-open answered \(String(describing: results.all.first))")
    outcome.expect(results.all.count >= 2 && results.all[1] == .refusedByPolicy, "the second stall's re-open answered \(results.all.dropFirst().first.map { "\($0)" } ?? "nothing"), not .refusedByPolicy")
    outcome.expect(rig.fake.openCount == 2, "the card was opened \(rig.fake.openCount) times: more than one automatic re-open")
    outcome.expect(guardian.stalls == 2 && guardian.reopens == 1, "stalls \(guardian.stalls), reopens \(guardian.reopens)")
    guardian.operatorStart()
    let again = guardian.reopen {
        rig.session = guardian.session
        try rig.goOnAir()
    }
    outcome.expect(again == .reopened, "after the operator's Start the re-open answered \(again)")
    return outcome
}

// MARK: no wake-ups, fps, tick mode

private func idleWakeUpsOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, mutation: mutation)
    defer { guardian.shutdown(); rig.close() }
    usleep(400_000)
    outcome.expect(guardian.wakeUpCount == 0, "\(guardian.wakeUpCount) wake-ups in 400 ms with nothing on air")
    outcome.expect(guardian.verdict(now: rig.session.clock.now()) == .idle, "the verdict off air is not .idle")
    return outcome
}

private func silentFpsOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .neverCompletes, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, mutation: mutation)
    defer { guardian.shutdown(); rig.close() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    usleep(300_000)
    outcome.expect((guardian.completionFps ?? 0) == 0, "a frame rate of \(String(describing: guardian.completionFps)) is shown while not one completion came")
    return outcome
}

private func healthyFpsOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig() else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig)
    defer { guardian.shutdown(); rig.close() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    outcome.expect(wait(seconds: 4, until: { (guardian.completionFps ?? 0) > 0 }), "no frame rate after 4 s of completions")
    let fps = guardian.completionFps ?? 0
    outcome.expect(fps > 60 && fps < 260, "the frame rate is \(fps) for 5 ms frames")
    outcome.expect(guardian.counters.completed > 100 && guardian.counters.late == 0 && guardian.counters.dropped == 0, "counters \(guardian.counters)")
    return outcome
}

private func tickModeOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    let clock = ManualHostClock()
    guard let rig = Rig(scenario: .neverCompletes, feed: false, clock: clock.hostClock) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, mutation: mutation, wake: .appTick)
    defer { guardian.shutdown(); rig.close() }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["\(error)"]) }
    clock.advance(by: .milliseconds(100))
    if case .waitingForFirst = guardian.verdict(now: clock.now) {} else {
        outcome.expect(false, "100 ms after the start the verdict is \(guardian.verdict(now: clock.now)), not .waitingForFirst (the floor is 300 ms)")
    }
    clock.advance(by: .milliseconds(400))
    for _ in 0..<3 {
        if case .stalled(let kind, _) = guardian.verdict(now: clock.now) {
            outcome.expect(kind == .noFirstCompletion, "kind \(kind)")
        } else {
            outcome.expect(false, "500 ms after the start the verdict is \(guardian.verdict(now: clock.now)), not .stalled")
        }
    }
    outcome.expect(guardian.stalls == 1, "the stall was counted \(guardian.stalls) times for one silence")
    outcome.expect(guardian.wakeUpCount == 0, "the tick mode woke a thread \(guardian.wakeUpCount) times")
    return outcome
}

// MARK: re-open events (round 7, K1)

private final class GenerationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(event: UInt64, guardCurrent: UInt64)] = []
    func add(_ event: UInt64, _ current: UInt64) { lock.lock(); items.append((event, current)); lock.unlock() }
    var all: [(event: UInt64, guardCurrent: UInt64)] { lock.lock(); defer { lock.unlock() }; return items }
}

/// A backend that fires `onRegister` INSIDE `registerEvents()`, after the real registration, as a card does that raises an event while
/// the notification is being installed. Forwards everything else.
private final class FiringBackend: OutputBackend {
    let inner: OutputBackend
    let onRegister: () -> Void
    /// Round 15: when set, `configOpen` answers this instead of the fake's own result.
    var configOpenAnswer: Int32?
    init(_ inner: OutputBackend, onRegister: @escaping () -> Void) { self.inner = inner; self.onRegister = onRegister }
    var events: OutputBackendEvents { inner.events }
    func registerEvents() { inner.registerEvents(); onRegister() }
    func snapshotJSON() -> Data? { inner.snapshotJSON() }
    func busyBits() -> Int64 { inner.busyBits() }
    func currentModeCode() -> Int64 { inner.currentModeCode() }
    func configOpen() -> Int32 { configOpenAnswer ?? inner.configOpen() }
    func configSetFlag(_ id: UInt32, _ value: Int32) -> Int32 { inner.configSetFlag(id, value) }
    func configGetFlag(_ id: UInt32) -> (hr: Int32, value: Int32) { inner.configGetFlag(id) }
    func configSetInt(_ id: UInt32, _ value: Int64) -> Int32 { inner.configSetInt(id, value) }
    func configGetInt(_ id: UInt32) -> (hr: Int32, value: Int64) { inner.configGetInt(id) }
    func configWrite() -> Int32 { inner.configWrite() }
    func configRelease() { inner.configRelease() }
    func enableVideo(mode: UInt32, pixelFormat: UInt32, flags: UInt32) -> Int32 { inner.enableVideo(mode: mode, pixelFormat: pixelFormat, flags: flags) }
    func enableAudio(channels: Int32, sampleBits: Int32, streaming: Int32) -> Int32 { inner.enableAudio(channels: channels, sampleBits: sampleBits, streaming: streaming) }
    func disableAudio() -> Int32 { inner.disableAudio() }
    func audioPrerollBegin() -> Int32 { inner.audioPrerollBegin() }
    func audioPrerollEnd() -> Int32 { inner.audioPrerollEnd() }
    func modeInfo() -> BackendModeInfo? { inner.modeInfo() }
    func createPool(count: Int32) -> Int32 { inner.createPool(count: count) }
    func poolBuffer(_ index: Int32) -> CVPixelBuffer? { inner.poolBuffer(index) }
    func poolAcquire() -> Int32 { inner.poolAcquire() }
    func poolAbandon(_ index: Int32) { inner.poolAbandon(index) }
    func poolReserve(_ index: Int32) -> Bool { inner.poolReserve(index) }
    func scheduleVideo(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64) -> Int32 {
        inner.scheduleVideo(poolIndex: poolIndex, displayTime: displayTime, duration: duration, timeScale: timeScale, tag: tag)
    }
    func scheduleVideoWithAudioSpan(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64,
                                    audio: UnsafePointer<Int32>?, audioFrom: Int64, audioFrames: Int32) -> Int32 {
        inner.scheduleVideoWithAudioSpan(poolIndex: poolIndex, displayTime: displayTime, duration: duration, timeScale: timeScale, tag: tag,
                                         audio: audio, audioFrom: audioFrom, audioFrames: audioFrames)
    }
    func scheduleAudio(samples: UnsafeRawPointer, frames: UInt32, streamTime: Int64, timeScale: Int64) -> (hr: Int32, written: UInt32) {
        inner.scheduleAudio(samples: samples, frames: frames, streamTime: streamTime, timeScale: timeScale)
    }
    func startPlayback(at: Int64, timeScale: Int64, speed: Double) -> Int32 { inner.startPlayback(at: at, timeScale: timeScale, speed: speed) }
    func stopPlayback(at: Int64, timeScale: Int64) -> (hr: Int32, actual: Int64) { inner.stopPlayback(at: at, timeScale: timeScale) }
    func streamTime(timeScale: Int64) -> (hr: Int32, time: Int64, speed: Double) { inner.streamTime(timeScale: timeScale) }
    func hardwareClock(timeScale: Int64) -> (hr: Int32, hardware: Int64, timeInFrame: Int64, ticksPerFrame: Int64) { inner.hardwareClock(timeScale: timeScale) }
    func audioFailures() -> Int32 { inner.audioFailures() }
    func audioWrongSpanBlocks() -> Int32 { inner.audioWrongSpanBlocks() }
    func release() -> Int32 { inner.release() }
    func disable() -> Int32 { inner.disable() }
    func close() { inner.close() }
    func keyerEnable(external: Bool, level: UInt8) -> Int32 { inner.keyerEnable(external: external, level: level) }
    func keyerDisable() -> Int32 { inner.keyerDisable() }
}

/// The fake factory, handing out a `FiringBackend` for the first open made through it (the re-open's; the rig opened its own session
/// on the fake directly).
private final class FiringFactory: OutputBackendFactory {
    let inner: OutputBackendFactory
    let onRegister: () -> Void
    private let opened = Counter()
    /// Round 15: handed to the wrapped backend (see FiringBackend.configOpenAnswer).
    var configOpenAnswer: Int32?
    init(_ inner: OutputBackendFactory, onRegister: @escaping () -> Void) { self.inner = inner; self.onRegister = onRegister }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) {
        let result = inner.openOutput(persistentID: persistentID)
        guard let backend = result.backend else { return result }
        opened.add()
        guard opened.count == 1 else { return result }
        let firing = FiringBackend(backend, onRegister: onRegister)
        firing.configOpenAnswer = configOpenAnswer
        return (firing, result.hr)
    }
    func attachedDevices() -> [DeviceCapabilities] { inner.attachedDevices() }
}

/// A pull and a profile event fired by the card INSIDE `registerEvents()` of the fresh session: the app's handlers must already be on the
/// fresh session, or both are lost.
private func eventsAfterRegisterOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    let removed = Counter()
    let changing = Counter()
    let tagged = GenerationLog()
    let fired = Counter()
    let factory = FiringFactory(rig.fake) {
        // Counted only after both handlers actually ran: a nil trampoline fires nothing and earns no credit.
        guard let events = rig.fake.backends.last?.events, let pulled = events.deviceRemoved, let profile = events.profileChanging else { return }
        pulled()
        profile(true)
        fired.add()
    }
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(clock: rig.session.clock), wake: .appTick, factory: factory)
    defer { guardian.shutdown(); rig.close() }
    rig.session.onDeviceRemoved = { removed.add() }
    rig.session.onProfileChanging = { _ in changing.add() }
    rig.session.onDeviceRemovedTagged = { tagged.add($0, 0) }
    let result = guardian.reopen {}
    rig.session = guardian.session
    outcome.expect(result == .reopened, "the re-open answered \(result)")
    outcome.expect(fired.count == 1, "the registration fired \(fired.count) times, not once")
    outcome.expect(rig.fake.backends.count == 2, "\(rig.fake.backends.count) backends, not 2")
    outcome.expect(removed.count == 1, "the pull inside registerEvents reached the handler \(removed.count) times, not once")
    outcome.expect(changing.count == 1, "the profile change inside registerEvents reached the handler \(changing.count) times, not once")
    outcome.expect(tagged.all.map(\.event) == [guardian.sessionGeneration], "the tagged pull carried \(tagged.all.map(\.event)), not the new generation")
    return outcome
}

/// Round 15 (review 14, finding 2): a re-open that opened the attached card and then could not open its configuration (to apply the held
/// connector again) must answer that failure, not NO_DEVICE: an app following the retry contract would report the attached card gone.
private func configFailureNotNoDeviceOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    do { try rig.session.setConnector(.sdi) } catch { rig.close(); return Outcome(problems: ["not exercised: the rig's setConnector failed: \(error)"]) }
    let factory = FiringFactory(rig.fake) {}
    factory.configOpenAnswer = Int32(bitPattern: 0x80FF_0003)   // MKDL_E_UNSUPPORTED
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(clock: rig.session.clock), wake: .appTick, factory: factory)
    defer { guardian.shutdown(); rig.close() }
    let result = guardian.reopen {}
    guard case .failed(let error) = result else {
        outcome.expect(false, "not exercised: the re-open answered \(result), not .failed")
        return outcome
    }
    outcome.expect(rig.fake.backends.count == 2, "not exercised: \(rig.fake.backends.count) backends, not 2 (the re-open did not open the card)")
    outcome.expect(!error.isNoDevice, "the re-open of an attached card whose configuration failed answered NO_DEVICE (\(error))")
    outcome.expect(error.isUnsupported, "the re-open answered \(error), not the configuration's MKDL_E_UNSUPPORTED")
    return outcome
}

/// Round 16 (review 15): the app's route may open other devices. Their NO_DEVICE is no proof that the guarded card is gone: an app that
/// follows the retry contract would report the attached card gone. Forced: the route throws the NO_DEVICE of an absent card B's open.
/// Round 17 (review 16): the guard then checks its own card once; with `pullsGuardedCard` the route pulls the guarded card itself (the
/// route's input side opened it and found it gone), and the guard must answer NO_DEVICE from its own open.
private func routeNoDeviceOutcome(pullsGuardedCard: Bool = false) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, wake: .appTick)
    defer { guardian.shutdown(); rig.close() }
    let routed = Counter()
    let result = guardian.reopen {
        routed.add()
        if pullsGuardedCard { rig.fake.unplug(persistentID: testID.persistentID) }
        throw DeckLinkError(hresult: Int32(bitPattern: 0x80FF_0001), call: "open", note: "card B is absent")   // the route's own open
    }
    rig.session = guardian.session
    outcome.expect(routed.count == 1, "not exercised: the route never ran (\(result))")
    guard case .failed(let error) = result else {
        outcome.expect(false, "not exercised: the re-open answered \(result), not .failed")
        return outcome
    }
    if pullsGuardedCard {
        outcome.expect(error.isNoDevice, "the guarded card was pulled during the route and the re-open answered \(error), not NO_DEVICE from the guard's own open")
    } else {
        outcome.expect(!error.isNoDevice, "the route's NO_DEVICE for another card came back as the guarded card's NO_DEVICE (\(error))")
        outcome.expect(error.code == 0x8000_4005, "the route's NO_DEVICE came back as 0x\(String(error.code, radix: 16)), not E_FAIL 0x80004005 (\(error))")
        outcome.expect(error.call == "re-open route", "the call is \"\(error.call)\", not \"re-open route\"")
        outcome.expect(error.note?.contains("card B is absent") == true, "the note lost the route's original error (\(error.note ?? "nil"))")
    }
    return outcome
}

/// Records, at the second open made through it (the guard's presence open after a failed route), whether the backend of the first (the
/// re-open's fresh session) was closed already.
private final class PresenceWatchFactory: OutputBackendFactory, @unchecked Sendable {
    let inner: FakeDeckLink
    private let lock = NSLock()
    private var opened: [OutputBackend] = []
    private var closedAtProbe: Bool?
    init(_ inner: FakeDeckLink) { self.inner = inner }
    var freshClosedAtProbe: Bool? { lock.lock(); defer { lock.unlock() }; return closedAtProbe }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) {
        lock.lock()
        if opened.count == 1, closedAtProbe == nil { closedAtProbe = (opened[0] as? FakeOutputBackend)?.isClosed }
        lock.unlock()
        let result = inner.openOutput(persistentID: persistentID)
        if let backend = result.backend { lock.lock(); opened.append(backend); lock.unlock() }
        return result
    }
    func attachedDevices() -> [DeviceCapabilities] { inner.attachedDevices() }
}

/// Round 18 (review 17, finding 1): the presence open after a route's NO_DEVICE opened a second session on the guarded card while the
/// guard's fresh session on it was still open; the probe's registration and close can clear that session's profile and frame callbacks
/// (a card may share them across handles). The fresh session is closed first.
private func presenceAfterCloseOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    let factory = PresenceWatchFactory(rig.fake)
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(clock: rig.session.clock), wake: .appTick, factory: factory)
    defer { guardian.shutdown(); rig.close() }
    let result = guardian.reopen { throw DeckLinkError(hresult: Int32(bitPattern: 0x80FF_0001), call: "open", note: "card B is absent") }
    rig.session = guardian.session
    if case .failed = result {} else { outcome.expect(false, "not exercised: the re-open answered \(result), not .failed") }
    guard let closed = factory.freshClosedAtProbe else {
        outcome.expect(false, "not exercised: no presence open after the route's NO_DEVICE")
        return outcome
    }
    outcome.expect(closed, "the presence open ran beside the guard's fresh session on the same card, which was still open")
    return outcome
}

private final class LockedClockProbe: @unchecked Sendable {
    private let lock = NSLock()
    weak var guardian: OutputGuard?
    private var armed = true
    private var heldCalls = 0
    private var probes = 0
    var result: (probes: Int, held: Int) { lock.lock(); defer { lock.unlock() }; return (probes, heldCalls) }
    func disarm() { lock.lock(); armed = false; lock.unlock() }
    /// Called inside the app's clock: a reader of `counters` on another thread must get through within 0.5 s, which it cannot while
    /// the caller holds the guard's lock. Only calls made on the deadline thread are probed, at most 3.
    func probe() {
        guard Thread.current.name == "DeckLinkKit.guard" else { return }   // round 20: only the deadline thread's calls are probes
        lock.lock()
        guard armed, probes < 3, let guardian else { lock.unlock(); return }
        probes += 1
        lock.unlock()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { _ = guardian.counters; done.signal() }
        if done.wait(timeout: .now() + 0.5) == .timedOut { lock.lock(); heldCalls += 1; lock.unlock() }
    }
}

/// Round 18 (review 17, finding 2): the deadline thread called the app's clock (`KitClock.now`, public) with the guard's lock held: a
/// clock that reads the guard (`counters`) deadlocked the thread and the owner's shutdown. Observed without a deadlock: a reader on
/// another thread must pass while the clock runs.
private func clockOutsideLockOutcome(_ mutation: OutputGuard.Mutation = .none) -> Outcome {
    var outcome = Outcome()
    OutputGuard.mutation = mutation
    defer { OutputGuard.mutation = .none }
    let probe = LockedClockProbe()
    let mach = KitClock.mach
    let clock = KitClock(now: { probe.probe(); return mach.now() }, ticksPerSecond: mach.ticksPerSecond)
    guard let rig = Rig(scenario: .stopsAfter(10), clock: clock) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig)
    probe.guardian = guardian
    defer { probe.disarm(); guardian.shutdown(); rig.close() }
    let reports = Reports()
    guardian.onStall = { reports.add($0) }
    do { try rig.goOnAir() } catch { return Outcome(problems: ["go on air: \(error)"]) }
    outcome.expect(wait(seconds: 30, until: { !reports.all.isEmpty }), "not exercised: no stall reported")
    probe.disarm()
    let seen = probe.result
    outcome.expect(seen.probes >= 1, "not exercised: the deadline thread never called the clock")
    outcome.expect(seen.held == 0, "the deadline thread called the app's clock with the guard's lock held (\(seen.held) of \(seen.probes) calls)")
    return outcome
}

/// Round 20 (review 19, finding 5): an idle `.ownDeadline` guard's thread, woken by `shutdown()`, called the app's clock before it looked
/// at `quitting`. A clock that waits on the owner (here: a semaphore the owner signals only after `shutdown()` returned) deadlocked both.
/// Everything is bounded: `shutdown()` runs on a helper thread and the check waits at most 5 s for it.
private final class ShutdownClockProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var began = false
    private var calls = 0
    let release = DispatchSemaphore(value: 0)
    func shutdownBegan() { lock.lock(); began = true; lock.unlock() }
    var callsAfterShutdownBegan: Int { lock.lock(); defer { lock.unlock() }; return calls }
    /// The app's clock: on the deadline thread after shutdown began it waits for the owner (at most 30 s, as a safety).
    func clockCalled() {
        guard Thread.current.name == "DeckLinkKit.guard" else { return }
        lock.lock()
        let waits = began
        if waits { calls += 1 }
        lock.unlock()
        if waits { _ = release.wait(timeout: .now() + 30) }
    }
}

private func shutdownWithWaitingClockOutcome(_ mutation: OutputGuard.Mutation = .none) -> Outcome {
    var outcome = Outcome()
    OutputGuard.mutation = mutation
    let parked = DispatchSemaphore(value: 0)
    OutputGuard.threadParkingProbe = { parked.signal() }
    defer { OutputGuard.mutation = .none; OutputGuard.threadParkingProbe = nil }
    let probe = ShutdownClockProbe()
    let mach = KitClock.mach
    let clock = KitClock(now: { probe.clockCalled(); return mach.now() }, ticksPerSecond: mach.ticksPerSecond)
    guard let rig = Rig(scenario: .healthy, feed: false, clock: clock) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig)   // never started: idle, the thread parks without a timeout
    defer { probe.release.signal(); guardian.shutdown(); rig.close() }
    guard parked.wait(timeout: .now() + 5) == .success else {
        outcome.expect(false, "not exercised: the deadline thread never parked")
        return outcome
    }
    probe.shutdownBegan()
    let done = DispatchSemaphore(value: 0)
    let helper = Thread { guardian.shutdown(); done.signal() }
    helper.start()
    if done.wait(timeout: .now() + 5) == .timedOut {
        let inside = probe.callsAfterShutdownBegan
        if inside > 0 {
            outcome.expect(false, "shutdown() did not return within 5 s: the deadline thread called the app's clock after shutdown began (\(inside) calls)")
        } else {
            outcome.expect(false, "not exercised: shutdown() did not return within 5 s but the clock was not called on the deadline thread")
        }
        probe.release.signal()   // the owner's side of the wait: now the thread can go
        _ = done.wait(timeout: .now() + 5)
    } else {
        outcome.expect(probe.callsAfterShutdownBegan == 0, "the deadline thread called the app's clock \(probe.callsAfterShutdownBegan) times after shutdown began")
    }
    return outcome
}

private func hold(_ semaphore: DispatchSemaphore, _ seconds: Double = 30) -> Bool {
    semaphore.wait(timeout: .now() + seconds) == .success
}

private func completion(_ tag: UInt64, at time: UInt64) -> Completion { Completion(tag: tag, result: .completed, hostTime: time) }

/// Round 17 (review 16, finding 2): after a reported stall the deadline thread waits without a timeout and only a completion's signal
/// wakes it. An app reader of `counters` that merges the first returning completion between its count and the flag read clears the flag
/// and no signal comes: the thread sleeps through the resumed playback and the next stall. Forced: the probe reads `counters` right
/// after the first recovery completion was counted. Completions are delivered by hand (the observer API) on the check's thread.
private func recoveryWakeOutcome(_ mutation: OutputGuard.Mutation = .none, window: Double = 30) -> Outcome {
    var outcome = Outcome()
    OutputGuard.mutation = mutation
    defer { OutputGuard.mutation = .none; OutputGuard.completionCountedProbe = nil }
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig)
    defer { guardian.shutdown(); rig.close() }
    let clock = rig.session.clock
    let reports = Reports()
    guardian.onStall = { reports.add($0) }
    let armed = Counter()
    let read = Counter()
    OutputGuard.completionCountedProbe = { [weak guardian] in
        guard armed.count == 1, read.count == 0, let guardian else { return }
        _ = guardian.counters   // the app's diagnostics thread: merges this completion and records the recovery
        read.add()
    }
    guardian.sessionDidStart(hostTime: clock.now())
    for tag in 1...10 { guardian.sessionDidComplete(completion(UInt64(tag), at: clock.now())); usleep(5_000) }
    guard wait(seconds: 30, until: { reports.all.count >= 1 }) else {
        outcome.expect(false, "not exercised: no first stall after the completions stopped")
        return outcome
    }
    armed.add()
    guardian.sessionDidComplete(completion(11, at: clock.now()))
    outcome.expect(read.count == 1, "not exercised: the probe did not read the counters on the first recovery completion")
    outcome.expect(guardian.recoveries == 1, "not exercised: \(guardian.recoveries) recoveries after the first completion, not 1")
    for tag in 12...20 { guardian.sessionDidComplete(completion(UInt64(tag), at: clock.now())); usleep(5_000) }   // playback resumed
    // The completions stop again: a second stall must come.
    outcome.expect(wait(seconds: window, until: { reports.all.count >= 2 }),
                   "no second stall in \(Int(window)) s after playback resumed and stopped again: the recovery merged by an app reader never woke the deadline thread")
    return outcome
}

/// Round 17 (review 16, finding 3): the deadline thread merged and then took the time to judge with. Delayed in between while healthy
/// completions keep coming, it compared the later time against the older merge and reported a stall. Forced: the probe holds the thread
/// right after its merge (the lock is held; completions take none) while healthy completions run for 0.8 s, longer than the bound.
private func staleJudgeOutcome(_ mutation: OutputGuard.Mutation = .none) -> Outcome {
    var outcome = Outcome()
    OutputGuard.mutation = mutation
    defer { OutputGuard.mutation = .none; OutputGuard.threadAfterMergeProbe = nil }
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig)
    defer { guardian.shutdown(); rig.close() }
    let clock = rig.session.clock
    let reports = Reports()
    guardian.onStall = { reports.add($0) }
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let paused = Counter()
    OutputGuard.threadAfterMergeProbe = {
        guard paused.count == 0 else { return }
        paused.add()
        entered.signal()
        _ = release.wait(timeout: .now() + 60)
    }
    guardian.sessionDidStart(hostTime: clock.now())   // wakes the thread: it merges (nothing yet) and stops in the probe
    guard hold(entered) else {
        outcome.expect(false, "not exercised: the deadline thread never reached the probe")
        return outcome
    }
    let begin = clock.now()
    var tag: UInt64 = 0
    while Double(clock.now() &- begin) < 0.8 * clock.ticksPerSecond {   // healthy completions, none of them merged yet
        tag += 1
        guardian.sessionDidComplete(completion(tag, at: clock.now()))
        usleep(5_000)
    }
    release.signal()
    // The completions stop now: the first report of this guard must be the real silence, not the stale judgement.
    guard wait(seconds: 30, until: { !reports.all.isEmpty }), let first = reports.all.first else {
        outcome.expect(false, "no stall was ever reported after the healthy completions stopped")
        return outcome
    }
    outcome.expect(first.kind == .completionsStopped,
                   "a healthy start was judged stalled (\(first.kind)) with a time taken after the thread's merge, while completions kept coming")
    return outcome
}

/// Round 17 (review 16, finding 4): two completion threads of an app-supplied backend. One takes the older time and stops before its
/// store, the other stores the newer time and counts, the first resumes and stored the OLDER time last. The newest time must stay.
private func lastTimeMonotonicOutcome(_ mutation: OutputGuard.Mutation = .none) -> Outcome {
    var outcome = Outcome()
    OutputGuard.mutation = mutation
    defer { OutputGuard.mutation = .none; OutputGuard.completionBeforeTimeStoreProbe = nil }
    let clock = ManualHostClock()
    guard let rig = Rig(scenario: .healthy, feed: false, clock: clock.hostClock) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, wake: .appTick)
    defer { guardian.shutdown(); rig.close() }
    let reached = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    OutputGuard.completionBeforeTimeStoreProbe = { completion in
        guard completion.tag == 1 else { return }
        reached.signal()
        _ = release.wait(timeout: .now() + 60)
    }
    let start = clock.now
    let older = start + 10_000_000      // +10 ms
    let newer = start + 400_000_000     // +400 ms
    guardian.sessionDidStart(hostTime: start)
    DispatchQueue.global().async {
        guardian.sessionDidComplete(completion(1, at: older))
        done.signal()
    }
    guard hold(reached) else {
        outcome.expect(false, "not exercised: the first completion never reached the probe")
        return outcome
    }
    guardian.sessionDidComplete(completion(2, at: newer))   // the newer time is stored and counted while the older one waits
    release.signal()
    guard hold(done) else {
        outcome.expect(false, "not exercised: the first completion never returned")
        return outcome
    }
    // 100 ms after the newer completion: healthy (the bound is at least 300 ms); 490 ms after the older one: stalled.
    let verdict = guardian.verdict(now: newer + 100_000_000)
    if case .stalled = verdict {
        outcome.expect(false, "the older completion time was stored last and moved lastAt backward: the verdict 100 ms after the newer completion is \(verdict)")
    }
    outcome.expect(guardian.counters.completed == 2, "not exercised: \(guardian.counters.completed) completions counted, not 2")
    return outcome
}

/// A re-open whose open fails (the card is gone) leaves the old, closed session in place: the guard's generation goes back to it.
private func failedOpenGenerationOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, wake: .appTick)
    defer { guardian.shutdown(); rig.close() }
    let before = guardian.sessionGeneration
    let oldSession = guardian.session
    rig.fake.unplug(persistentID: testID.persistentID)
    let result = guardian.reopen {}
    if case .failed = result {} else { outcome.expect(false, "the re-open of a card that is gone answered \(result), not .failed") }
    outcome.expect(guardian.session === oldSession, "the guard serves another session after a failed open")
    outcome.expect(guardian.sessionGeneration == before, "after the failed open the guard's generation is \(guardian.sessionGeneration), not the old session's \(before)")
    outcome.expect(guardian.sessionGeneration == guardian.session.generation, "the guard's generation \(guardian.sessionGeneration) is not its session's \(guardian.session.generation)")
    return outcome
}

/// The old session's pull while the guard re-opens carries the old generation, which is no longer the guard's; the new session's carries
/// the guard's current one.
private func generationOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .healthy, feed: false) else { return Outcome(problems: ["rig"]) }
    let guardian = makeGuard(rig, wake: .appTick)
    defer { guardian.shutdown(); rig.close() }
    let log = GenerationLog()
    let profile = GenerationLog()
    rig.session.onDeviceRemovedTagged = { generation in log.add(generation, guardian.sessionGeneration) }
    rig.session.onProfileChangingTagged = { _, generation in profile.add(generation, guardian.sessionGeneration) }
    let oldGeneration = rig.session.generation
    outcome.expect(guardian.sessionGeneration == oldGeneration, "before the re-open the guard's generation is \(guardian.sessionGeneration), the session's \(oldGeneration)")
    OutputGuard.reopenBeforeCloseProbe = {
        rig.fake.backends.first?.events.deviceRemoved?()
        rig.fake.backends.first?.events.profileChanging?(false)
    }
    let result = guardian.reopen {}
    OutputGuard.reopenBeforeCloseProbe = nil
    rig.session = guardian.session
    outcome.expect(result == .reopened, "the re-open answered \(result)")
    let newGeneration = guardian.sessionGeneration
    outcome.expect(newGeneration > oldGeneration, "generation after the re-open \(newGeneration), before \(oldGeneration)")
    outcome.expect(guardian.session.generation == newGeneration, "the session's generation \(guardian.session.generation) is not the guard's \(newGeneration)")
    outcome.expect(log.all.count == 1 && log.all[0].event == oldGeneration, "the old pull carried \(log.all.map(\.event)), not \(oldGeneration)")
    outcome.expect(log.all.first.map { $0.event != $0.guardCurrent } == true, "while the guard re-opens, the old session's pull cannot be told from the guard's session")
    outcome.expect(profile.all.count == 1 && profile.all[0].event != profile.all[0].guardCurrent, "the old session's profile event cannot be told from the guard's session")
    // The old session is closed now: its events are gone; the new one's carry the guard's generation.
    rig.fake.backends.first?.events.deviceRemoved?()
    outcome.expect(log.all.count == 1, "the closed old session still delivered an event (\(log.all.count))")
    rig.fake.backends.last?.events.deviceRemoved?()
    outcome.expect(log.all.count == 2 && log.all[1].event == newGeneration && log.all[1].guardCurrent == newGeneration,
                   "the new session's pull is \(log.all.map(\.event)) against the guard's \(newGeneration)")
    return outcome
}

func runGuardChecks() {
    section("Guard: the card takes every call and sends no completion (both stall kinds, own deadline thread)")
    var good = neverCompletesOutcome(.none)
    check("no first completion: stalled(noFirstCompletion) found at the bound, counters show 0 completions", good.ok, detail: good.reason)
    var bad = neverCompletesOutcome(.untimedWait)
    negativeControl("an untimed wait never finds the silent card", caught: !bad.ok, reason: bad.reason)

    good = stopsMidRunOutcome(.none)
    check("completions that stop: stalled(completionsStopped) within the bound after the last one", good.ok, detail: good.reason)
    bad = stopsMidRunOutcome(.armsOnlyBeforeFirstCompletion, window: 3)
    negativeControl("watching only until the first completion misses the stop", caught: !bad.ok, reason: bad.reason)
    good = countBeforeTimeOutcome()
    check("a judge right after a start's first completion was counted sees that completion's time (no false stall at the start)", good.ok, detail: good.reason)
    bad = countBeforeTimeOutcome(.countsBeforeCompletionTime)
    guardControl("a completion counted before its time is stored (before round 16)", bad, "judged stalled")

    section("Guard: flushed frames and refused schedules mean the device is going (guide rule 5)")
    good = deviceGoingFlushOutcome(sessionMutation: .none, judge: .none)
    check("flushed completions and then a removal: .deviceGoing(flushed >= 1) and the removal reaches the app", good.ok, detail: good.reason)
    bad = deviceGoingFlushOutcome(sessionMutation: .flushedNotCounted, judge: .none)
    negativeControl("flushed results that the session does not report", caught: !bad.ok, reason: bad.reason)
    bad = deviceGoingFlushOutcome(sessionMutation: .none, judge: .ignoresDeviceGoing)
    negativeControl("a judge that ignores flushes", caught: !bad.ok, reason: bad.reason)
    good = deviceGoingRefusedOutcome(sessionMutation: .none)
    check("ScheduleVideoFrame failing with 0x80000008 while playing: .deviceGoing(refusedSchedules >= 1)", good.ok, detail: good.reason)
    bad = deviceGoingRefusedOutcome(sessionMutation: .refusedNotCounted)
    negativeControl("refused schedules that the session does not report", caught: !bad.ok, reason: bad.reason)

    section("Guard: one re-open, recovery, bounded retries")
    good = recoveryOutcome(.none)
    check("a stall, one re-open by ID with the same route, then completions again and a counted recovery", good.ok, detail: good.reason)
    bad = recoveryOutcome(.skipsReopen)
    negativeControl("a stall that does not open the card again", caught: !bad.ok, reason: bad.reason)
    good = boundedOutcome(.none)
    check("a card that stays silent: exactly one automatic re-open, then .refusedByPolicy; the operator's Start allows one more", good.ok, detail: good.reason)
    bad = boundedOutcome(.retriesEveryStall)
    negativeControl("retrying every stall without a limit", caught: !bad.ok, reason: bad.reason)
    good = failedReopenOutcome()
    check("a re-open whose route fails after the enable releases the new card's output (v0.2.0)", good.ok, detail: good.reason)
    OutputGuard.mutation = .failedReopenKeepsOutput
    bad = failedReopenOutcome()
    OutputGuard.mutation = .none
    negativeControl("a failed re-open that leaves the new card's output enabled", caught: !bad.ok, reason: bad.reason)

    section("Guard: no wake-ups off air, counters from completions only, the app's own tick")
    good = idleWakeUpsOutcome(.none)
    check("nothing on air: the deadline thread never wakes, the verdict is .idle", good.ok, detail: good.reason)
    bad = idleWakeUpsOutcome(.timedWaitWhileIdle)
    negativeControl("a timed wait while nothing is on air", caught: !bad.ok, reason: bad.reason)
    good = silentFpsOutcome(.none)
    check("no frame rate while not one completion came (return codes alone prove nothing)", good.ok, detail: good.reason)
    bad = silentFpsOutcome(.fpsFromPeriod)
    negativeControl("a frame rate from the mode constant", caught: !bad.ok, reason: bad.reason)
    good = healthyFpsOutcome()
    check("a healthy card: the frame rate and the counters come from its completions", good.ok, detail: good.reason)
    good = tickModeOutcome(.none)
    check("wake: .appTick has no thread; verdict(now:) judges on the app's tick and counts one silence once", good.ok, detail: good.reason)
    bad = tickModeOutcome(.tooShortBound)
    negativeControl("a one-period bound stalls a start that is still inside its floor", caught: !bad.ok, reason: bad.reason)

    section("Guard: re-open events (round 7, K1; round 8: fired inside registerEvents, failed open)")
    good = eventsAfterRegisterOutcome()
    check("a pull and a profile change fired inside the fresh session's registerEvents reach the app's handlers", good.ok, detail: good.reason)
    OutputSession.mutation = .inheritsHandlersAfterRegister
    bad = eventsAfterRegisterOutcome()
    OutputSession.mutation = .none
    reopenedAndFiredControl("handlers copied after the events are registered lose that pull", bad)
    OutputSession.mutation = .inheritsHandlersBetweenRegisterAndProbe
    bad = eventsAfterRegisterOutcome()
    OutputSession.mutation = .none
    reopenedAndFiredControl("handlers copied right after registerEvents returns still lose a pull raised inside it", bad)
    good = generationOutcome()
    check("the old session's events during a re-open carry the old generation; the guard's current one is the new session's", good.ok, detail: good.reason)
    OutputGuard.mutation = .reopenKeepsGeneration
    bad = generationOutcome()
    OutputGuard.mutation = .none
    guardControl("a re-open that keeps the generation cannot tell old from new", bad, "generation after the re-open")
    good = failedOpenGenerationOutcome()
    check("a re-open whose open fails gives the guard's generation back to the old session", good.ok, detail: good.reason)
    OutputGuard.mutation = .failedOpenKeepsFreshGeneration
    bad = failedOpenGenerationOutcome()
    OutputGuard.mutation = .none
    guardControl("a failed open that leaves the fresh generation makes the old session's events look foreign", bad, "after the failed open the guard's generation")
    good = routeNoDeviceOutcome()
    check("a re-open whose route answers NO_DEVICE (for another card it opened) does not answer NO_DEVICE for the guarded card",
          good.ok, detail: good.reason)
    OutputGuard.mutation = .routeNoDeviceIsGuardedCard
    bad = routeNoDeviceOutcome()
    OutputGuard.mutation = .none
    guardControl("a route's NO_DEVICE returned unchanged (before round 16)", bad, "came back as the guarded card's NO_DEVICE")
    good = presenceAfterCloseOutcome()
    check("the presence open after a route's NO_DEVICE runs only after the guard's fresh session on that card is closed", good.ok, detail: good.reason)
    OutputGuard.mutation = .presenceCheckBesideOpenSession
    bad = presenceAfterCloseOutcome()
    OutputGuard.mutation = .none
    guardControl("a presence open beside the guard's still open session on the card (round 17)", bad, "which was still open")
    good = clockOutsideLockOutcome()
    check("the deadline thread calls the app's clock without the guard's lock (a clock that reads the guard cannot deadlock it)", good.ok, detail: good.reason)
    bad = clockOutsideLockOutcome(.clockUnderLock)
    guardControl("a deadline thread that calls the app's clock under the guard's lock (before round 18)", bad, "with the guard's lock held")
    good = shutdownWithWaitingClockOutcome()
    check("shutdown() of an idle .ownDeadline guard returns although the app's clock waits on the owner: the thread ends before it calls the clock", good.ok, detail: good.reason)
    bad = shutdownWithWaitingClockOutcome(.clockBeforeQuitCheck)
    guardControl("a deadline thread that samples the app's clock before it checks for shutdown (before round 20)", bad, "did not return within 5 s: the deadline thread called the app's clock after shutdown began")
    good = routeNoDeviceOutcome(pullsGuardedCard: true)
    check("a re-open whose route answers NO_DEVICE after the guarded card itself was pulled answers NO_DEVICE from the guard's own open (round 17)",
          good.ok, detail: good.reason)
    OutputGuard.mutation = .routeNoDeviceSkipsGuardedCheck
    bad = routeNoDeviceOutcome(pullsGuardedCard: true)
    OutputGuard.mutation = .none
    guardControl("a route's NO_DEVICE that never checks the guarded card leaves a pulled card listed (round 16 rule)", bad,
                 "pulled during the route and the re-open answered")

    section("Guard: the deadline thread's wake, its judging time and the last completion time (round 17)")
    good = recoveryWakeOutcome()
    check("a recovery merged by an app reader of counters still wakes the deadline thread: the next stall is found", good.ok, detail: good.reason)
    bad = recoveryWakeOutcome(.recoveryMergeDoesNotWake, window: 3)
    guardControl("a recovery merge that does not wake the thread sleeps through the next stall", bad, "no second stall")
    good = staleJudgeOutcome()
    check("a deadline thread delayed after its merge, with healthy completions meanwhile, does not report a stall (the judging time is taken before the merge)",
          good.ok, detail: good.reason)
    bad = staleJudgeOutcome(.judgesAfterMerge)
    guardControl("a judging time taken after the merge reports a stall on a healthy output", bad, "judged stalled")
    good = lastTimeMonotonicOutcome()
    check("two completion threads that store out of order leave the newest completion time (lastAt never goes back)", good.ok, detail: good.reason)
    bad = lastTimeMonotonicOutcome(.lastCompletionTimeMayGoBack)
    guardControl("a plain store of the completion time lets the older one win", bad, "moved lastAt backward")
    good = configFailureNotNoDeviceOutcome()
    check("a re-open whose card opened but whose configuration failed answers that failure, not NO_DEVICE (the attached card is not reported gone)",
          good.ok, detail: good.reason)
    OutputSession.mutation = .configFailureIsNoDevice
    bad = configFailureNotNoDeviceOutcome()
    OutputSession.mutation = .none
    guardControl("a configuration failure thrown as NO_DEVICE whatever the bridge answered (before round 15)", bad, "answered NO_DEVICE")
}

/// A negative control that must fail for ITS reason: the named problem text has to be among the problems, so a fixture failure
/// (a rig that did not open, a missing backend) cannot pass for the wrong behaviour being caught.
private func guardControl(_ name: String, _ bad: Outcome, _ specific: String) {
    let hit = bad.problems.contains { $0.contains(specific) }
    negativeControl(name, caught: hit, reason: hit ? bad.reason : "failed without \"\(specific)\": \(bad.reason)")
}

/// Round 9 (K1): "the handler heard it 0 times" is credited only when the re-open itself succeeded and the event really fired inside
/// the registration. A re-open that failed before the registration also leaves the handler at 0 and must not pass for the old rule.
private func reopenedAndFiredControl(_ name: String, _ bad: Outcome) {
    let notReached = ["the re-open answered", "the registration fired", "backends, not 2"]
    let fixtureFault = bad.problems.first { problem in notReached.contains { problem.contains($0) } }
    let hit = fixtureFault == nil && bad.problems.contains { $0.contains("the pull inside registerEvents reached the handler 0 times") }
    negativeControl(name, caught: hit,
                    reason: hit ? bad.reason : "not exercised or not the old rule: \(fixtureFault ?? bad.reason)")
}
