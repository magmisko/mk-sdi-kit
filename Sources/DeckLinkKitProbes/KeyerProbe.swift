import DeckLinkKit
import Foundation
import Synchronization

// The engine of dlk-probe-keyer (v0.2.0): fill + key on a real card through the kit's own OutputSession and OutputGuard, so a card session
// exercises the code an app runs: the held keyer, the keyer written before the SDI Level, a live level change, disableKeyer's result,
// the watchdog, the one bounded re-open with the keyer written again, and a replug. DeckLinkKitCheck runs the same engine over the fake
// SDK (ProbeChecks), so the tool's own logic is proven before it meets a card.
//
// Owner thread: the caller of `run()`. The completion callback schedules the next frame on the SDK's thread, as an app does. The stall
// report arrives on the guard's thread and is handed to the owner thread through a semaphore: the re-open runs on the owner thread.

public struct KeyerProbeOptions: Sendable {
    public var device: DeviceID
    public var mode: DisplayMode
    /// The keyer level on air (255 = fully keyed).
    public var level: UInt8
    /// Run time; a replug wait extends it so the run ends with a few seconds back on air.
    public var seconds: Double
    /// A live level change at 20 % of the run (to 128) and back at 35 %.
    public var levelSteps: Bool
    /// After this many seconds the probe stops scheduling frames: the card runs dry, the watchdog reports a stall, and the probe re-opens
    /// once (the device stays plugged in). nil: no injected stall.
    public var stallAfter: Double?
    /// `disableKeyer()` on air at 80 % of the run, and its result logged.
    public var disableOnAir: Bool
    /// After a re-open that fails because the device is gone: how long to wait for it to go and to come back, each.
    public var replugWait: Double
    /// false: no keyer at all, for a card that cannot key (an UltraStudio Monitor 3G): the run then proves the rest of the session, the
    /// guard, the re-open and a replug, on that card.
    public var keyer: Bool

    public init(device: DeviceID, mode: DisplayMode = DisplayMode("Hp50"), level: UInt8 = 255, seconds: Double = 20,
                levelSteps: Bool = false, stallAfter: Double? = nil, disableOnAir: Bool = false, replugWait: Double = 60,
                keyer: Bool = true) {
        self.device = device
        self.mode = mode
        self.level = level
        self.seconds = seconds
        self.levelSteps = levelSteps
        self.stallAfter = stallAfter
        self.disableOnAir = disableOnAir
        self.replugWait = replugWait
        self.keyer = keyer
    }
}

/// NEGATIVE CONTROL for the checks only.
public enum KeyerProbeMutation: Sendable {
    case none
    /// The injected stall does not stop scheduling (the card never runs dry, so no stall is ever seen).
    case injectionKeepsFeeding
    /// The pool is filled by acquire, fill, recycle, one frame at a time: slot 0 again and again (the v0.2.0 bug).
    case fillsOneSlotOnly
    /// A start counts completions of the whole run, so a silent replacement card looks alive (the v0.2.0 bug).
    case baselineWholeRun
    /// A stall after the one re-open is only logged (the v0.2.0 bug).
    case toleratesSecondStall
    /// After a re-open that says the device is gone, the probe waits for a removal event before it waits for the arrival. Desktop Video
    /// 16.5 never sends that removal for a Thunderbolt pull, so the replug is missed (the v0.2.0 card finding, 2026-11-22).
    case waitsForRemoval
    /// A device gone by a "no device" re-open is back at any arrival since the start went on air, not only at one after the stall: the
    /// driver's own late arrival for the attached device (a few ms after the discovery is installed) passes for the replug (the second
    /// card run, 2026-11-22).
    case arrivalSinceStart
    /// The device-event sequence "before the re-open" is sampled before the teardown and the open attempt, so an arrival delivered during
    /// the failing open (the driver's late first arrival) passes for the replug (review finding 9).
    case earlyReopenSample
    /// NO_RUNTIME (0x80FF0002, Desktop Video not reachable) is taken for a pulled cable, like NO_DEVICE: the probe waits for a replug.
    case noRuntimeIsGone
    /// The "arrived after the stall" cutoff is sampled after the failed re-open, and a listed device is not looked at: the genuine replug
    /// that arrives inside the failed open becomes the cutoff, and with no further event the probe waits until the time runs out (review 3).
    case cutoffAfterOpen
    /// `run()` does not validate its options (infinite seconds stay on air for ever, a NaN replug wait traps).
    case skipsOptionValidation
    /// The discovery publishes the sequence and the arrival in two steps (separate atomics), and the reader takes them one after the
    /// other: a reader between the two steps sees the new sequence with the old arrival, skips the listing and loses the arrival.
    case twoStepEventPublication
    /// The listing decision reads the arrival again after the open, so an arrival that comes after the open ends also asks for a listing.
    case listsForLaterArrivals
    /// Round 15 (review 14, finding 1): the old rule: a discovery removal with ID 0 counts as the removal of the probe's card (the hub
    /// reports a failed leaving read as 0, so any card's such removal did).
    case zeroRemovalIsOwn
}

/// What the run proved. `exitCode`: 0 every step that was asked for worked, 6 the device is missing or refused the output or the keyer,
/// 7 another error, 8 a step failed (see the log).
public struct KeyerProbeSummary: Sendable, Equatable {
    public var keyedOnAir = false
    public var stalls = 0
    public var reopen: String?
    public var recoveredAfterReopen = false
    public var keyerAfterReopen: KeyerSetting?
    public var levelStepFailures: [String] = []
    public var disableResult: DeckLinkResult?
    public var deviceRemoved = false
    public var backOnAirAfterReplug = false
    public var exitCode: Int32 = 0
}

/// What the device events say, shared with the SDK's and the discovery's threads. A small object that the handlers hold strongly, never
/// the probe: a handler that runs after `run()` returned (a driver thread that was already inside it) touches only this.
/// The owner thread reads it; the handlers only count and set flags.
private final class DeviceEvents: Sendable {
    /// One sequence for the discovery's events: "removed since this start" and "arrived after that removal" survive a fast replug, where
    /// the removal and the arrival both happen before anybody waits. The three numbers change together under one lock and are read
    /// together (`snapshot`): a reader never sees a new sequence with the old arrival.
    struct State: Equatable {
        var sequence = 0
        var removal = 0
        var arrival = 0
    }
    private let state = Mutex(State())
    /// Only for `KeyerProbeMutation.twoStepEventPublication` (the old publication, atomics one after the other).
    private let oldSequence = Atomic<Int>(0)
    private let oldRemoval = Atomic<Int>(0)
    private let oldArrival = Atomic<Int>(0)
    /// The session's `onDeviceRemoved` (the SDK's thread): set here, logged by the owner thread.
    private let sessionRemoved = Atomic<Bool>(false)
    private let removalToLog = Atomic<Bool>(false)

    private var twoStep: Bool { KeyerProbe.mutation == .twoStepEventPublication }

    func snapshot() -> State {
        if twoStep {   // the old reads: the sequence first, then the arrival
            let sequence = oldSequence.load(ordering: .sequentiallyConsistent)
            let removal = oldRemoval.load(ordering: .sequentiallyConsistent)
            return State(sequence: sequence, removal: removal, arrival: oldArrival.load(ordering: .sequentiallyConsistent))
        }
        return state.withLock { $0 }
    }
    var now: Int { snapshot().sequence }
    var lastRemoval: Int { snapshot().removal }
    var lastArrival: Int { snapshot().arrival }
    var removedBySession: Bool { sessionRemoved.load(ordering: .sequentiallyConsistent) }

    func discoveryArrived() {
        if twoStep {
            let n = oldSequence.add(1, ordering: .sequentiallyConsistent).newValue
            KeyerProbe.arrivalGate?(n)   // test hook: the reader can come in between
            oldArrival.store(n, ordering: .sequentiallyConsistent)
            return
        }
        KeyerProbe.arrivalGate?(0)   // test hook, before anything is published (the same point in time for the reader)
        state.withLock {
            $0.sequence += 1
            $0.arrival = $0.sequence
        }
    }

    func discoveryRemoved() {
        if twoStep {
            let n = oldSequence.add(1, ordering: .sequentiallyConsistent).newValue
            oldRemoval.store(n, ordering: .sequentiallyConsistent)
            return
        }
        state.withLock {
            $0.sequence += 1
            $0.removal = $0.sequence
        }
    }

    func sessionReportedRemoval() {
        sessionRemoved.store(true, ordering: .sequentiallyConsistent)
        removalToLog.store(true, ordering: .sequentiallyConsistent)
    }

    func clearSessionRemoval() { sessionRemoved.store(false, ordering: .sequentiallyConsistent) }

    /// True once per removal the session reported: the owner thread logs it.
    func takeRemovalToLog() -> Bool { removalToLog.exchange(false, ordering: .sequentiallyConsistent) }
}

public final class KeyerProbe: @unchecked Sendable {
    nonisolated(unsafe) public static var mutation: KeyerProbeMutation = .none
    /// Test hook, default nil: called on the discovery's thread when an arrival is delivered, before it is published (with the
    /// two-step mutation: between the sequence and the arrival, with that sequence number). Lets a check force the reader in between.
    nonisolated(unsafe) public static var arrivalGate: (@Sendable (Int) -> Void)?
    /// Counts the pool fills of the process. The stamp goes into the blue channel of the box (1, 2, 3 ...: orange stays orange), so a
    /// check can see that every slot was filled by the same start, and not left with the bytes of an earlier one.
    private static let fills = Atomic<Int>(0)

    /// MKDL_E_NO_RUNTIME: Desktop Video is not installed or not running.
    private static let noRuntimeCode: UInt32 = 0x80FF_0002

    /// An open that answers NO_DEVICE (0x80FF0001) means the device is gone. `DeckLinkError.isDeviceGone` also takes NO_RUNTIME; the
    /// probe does not (a missing Desktop Video is its own failure).
    static func reportsDeviceGone(_ error: DeckLinkError) -> Bool {
        mutation == .noRuntimeIsGone ? error.isDeviceGone : error.code == 0x80FF_0001
    }

    private let options: KeyerProbeOptions
    private let factory: OutputBackendFactory
    private let discovery: DiscoveryBackend
    private let clock: KitClock
    private let log: (String) -> Void
    private let logLock = NSLock()
    private let started = Date()

    // The frame path (SDK thread). Written on the owner thread only before playback starts, or while the session's gate is closed.
    nonisolated(unsafe) private var current: OutputSession?
    nonisolated(unsafe) private var pool: FramePool?
    nonisolated(unsafe) private var frameDuration: Int64 = 1000
    nonisolated(unsafe) private var timeScale: Int64 = 50_000
    private let feeding = Atomic<Bool>(true)
    private let streamTime = Atomic<Int64>(0)
    private let tags = Atomic<UInt64>(1)
    /// Frames that were shown (`completed`, `displayedLate`) over the whole run; a start counts from its own baseline.
    private let shown = Atomic<Int>(0)
    /// The device events, from one discovery for the whole run, never a list on a timer: MK Studio's lesson (its device_enum.cpp):
    /// iterators created and released on a timer next to a live output crashed the app.
    private let deviceEvents = DeviceEvents()
    private var discoveryStarted = false
    /// Owner thread: `shown` when the current start began, and the device-event sequence when the current start went on air.
    private var startBaseline = 0
    private var startSequence = 0
    private var startConfirmed = false
    private var reportedStallAfterReopen = false

    // The guard's thread hands its report to the owner thread.
    private let stallSignal = DispatchSemaphore(value: 0)
    private let stallLock = NSLock()
    private var stallReports: [StallReport] = []

    private var period: Duration = .milliseconds(20)
    private var preroll = DeviceCapabilities.minimumRecommendedPreroll
    private var summary = KeyerProbeSummary()

    public init(options: KeyerProbeOptions, factory: OutputBackendFactory = RealOutputBackendFactory.shared,
                discovery: DiscoveryBackend = RealDiscovery(), clock: KitClock = .mach, log: @escaping (String) -> Void) {
        self.options = options
        self.factory = factory
        self.discovery = discovery
        self.clock = clock
        self.log = log
    }

    // MARK: Run (owner thread)

    /// The times of the options, like the command line's: finite, above 0 and not more than a week. A run that cannot be run (infinite
    /// seconds stay on air for ever, a NaN replug wait traps in `Int(...)`) is refused before the discovery or the card is touched.
    private var optionsAreUsable: Bool {
        func usable(_ value: Double) -> Bool { value.isFinite && value > 0 && value <= ProbeNumber.maximumSeconds }
        return usable(options.seconds) && usable(options.replugWait) && options.stallAfter.map(usable) != false
    }

    public func run() -> KeyerProbeSummary {
        if KeyerProbe.mutation != .skipsOptionValidation, !optionsAreUsable {
            func shown(_ value: Double?) -> Any { value.map { $0.isFinite ? $0 : -1 } ?? -1 }
            emit("bad-options", ["seconds": shown(options.seconds), "replugWait": shown(options.replugWait),
                                 "stallAfter": shown(options.stallAfter),
                                 "note": "seconds, the replug wait and the stall time must be finite, above 0 and up to \(Int(ProbeNumber.maximumSeconds))"])
            summary.exitCode = 2
            return summary
        }
        emit("start", ["device": String(format: "0x%llX", options.device.persistentID), "mode": options.mode.fourCC,
                       "level": Int(options.level), "seconds": options.seconds, "levelSteps": options.levelSteps,
                       "stallAfter": options.stallAfter ?? -1, "disableOnAir": options.disableOnAir, "keyer": options.keyer])
        let wanted = options.device.persistentID
        let events = deviceEvents
        let started = discovery.start(onArrived: { id, _, _ in
            if id == wanted { events.discoveryArrived() }
        }, onRemoved: { id in
            // A removal with ID 0 names no card (the hub reports a failed leaving read as 0): it is not this card's (round 15).
            if id == wanted || (id == 0 && KeyerProbe.mutation == .zeroRemovalIsOwn) { events.discoveryRemoved() }
        })
        discoveryStarted = started == .ok
        emit("discovery", ["result": "\(started)"])
        guard var guardian = goOnAir(initial: true) else { return finish(nil) }
        var end = options.seconds
        var levelStep = 0
        var disabled = false
        var injected = false
        var nextStatus = 1.0

        while elapsed() < end {
            logRemoval()
            if stallSignal.wait(timeout: .now() + 0.05) == .success {
                guardian = handleStall(guardian, end: &end)
                continue
            }
            let now = elapsed()
            if options.levelSteps, levelStep == 0, now >= options.seconds * 0.2 {
                levelStep = 1
                changeLevel(guardian.session, to: 128)
            }
            if options.levelSteps, levelStep == 1, now >= options.seconds * 0.35 {
                levelStep = 2
                changeLevel(guardian.session, to: options.level)
            }
            if let after = options.stallAfter, !injected, now >= after {
                injected = true
                if KeyerProbe.mutation != .injectionKeepsFeeding { feeding.store(false, ordering: .relaxed) }
                emit("stall-injected", ["note": "scheduling stopped; the card runs dry and the watchdog must report a stall"])
            }
            if options.disableOnAir, !disabled, now >= options.seconds * 0.8 {
                disabled = true
                let result = guardian.session.disableKeyer()
                summary.disableResult = result
                emit("keyer-disabled", ["result": "\(result)", "note": "on air: the ATEM must now show fill without its key"])
                if result != .ok { fail("disableKeyer answered \(result)") }
            }
            if now >= nextStatus {
                nextStatus += 1
                status(guardian)
            }
        }
        if options.stallAfter != nil, summary.stalls == 0 { fail("the injected stall was not reported by the watchdog") }
        return finish(guardian)
    }

    // MARK: Going on air

    /// Opens the device, holds the connector and the keyer, creates the guard, and goes on air. nil after a logged failure.
    private func goOnAir(initial: Bool) -> OutputGuard? {
        markStart()
        let session: OutputSession
        do { session = try OutputSession.open(options.device, factory: factory, clock: clock) } catch {
            emit("error", ["step": "open", "error": "\(error)"])
            summary.exitCode = 6
            return nil
        }
        let device = session.capabilities
        guard let modeCapability = device.outputMode(options.mode.fourCC), modeCapability.frameDuration > 0, modeCapability.timeScale > 0 else {
            emit("error", ["step": "mode", "error": "the device does not offer \(options.mode.fourCC)"])
            summary.exitCode = 6
            session.close()
            return nil
        }
        period = .seconds(Double(modeCapability.frameDuration) / Double(modeCapability.timeScale))
        preroll = max(DeviceCapabilities.minimumRecommendedPreroll, device.recommendedPrerollFrames)
        if initial {
            emit("device", ["model": device.ref.modelName, "externalKeying": device.supportsExternalKeying,
                            "keyable": modeCapability.keyingPixelFormats.mapValues { $0.sorted() }.reduce(into: [String: [String]]()) {
                                $0["\($1.key)"] = $1.value
                            }, "preroll": preroll])
        }
        session.onCompletion = { [unowned(unsafe) self] completion in self.completed(completion) }
        // The SDK's thread: set a flag and nothing else; the owner thread logs it (a blocked stdout must never block the driver).
        let events = deviceEvents
        session.onDeviceRemoved = { events.sessionReportedRemoval() }
        let guardian = OutputGuard(session: session, watchdog: CompletionWatchdog(framePeriod: period, prerollFrames: preroll),
                                   wake: .ownDeadline, factory: factory)
        guardian.onStall = { [unowned(unsafe) self] report in
            self.stallLock.lock()
            self.stallReports.append(report)
            self.stallLock.unlock()
            self.stallSignal.signal()
        }
        do {
            if device.outputConnectors.contains(.sdi) { try session.setConnector(.sdi) }
            if options.keyer { try session.setKeyer(KeyerSetting(external: true, level: options.level)) }
            try route(session)
        } catch {
            emit("error", ["step": "go on air", "error": "\(error)"])
            summary.exitCode = error.isUnsupported || error.isDeviceGone ? 6 : 7
            guardian.shutdown()
            session.close()
            return nil
        }
        startConfirmed = waitForCompletions()
        if startConfirmed {
            summary.keyedOnAir = summary.keyedOnAir || (initial && options.keyer)
            emit("on-air", ["keyer": describe(session.heldKeyer), "fps": guardian.completionFps ?? 0,
                            "note": options.keyer ? "check the ATEM: the key must cut the fill" : "check the picture on the SDI output"])
        } else {
            fail("no completion within 2 s of the start")
        }
        return guardian
    }

    /// Enables BGRA (the kit writes the held keyer, then the SDI Level), fills the pool once, schedules the preroll and starts.
    private func route(_ session: OutputSession) throws(DeckLinkError) {
        // Counted per start, and the baseline is taken before anything of this start can complete.
        startBaseline = KeyerProbe.mutation == .baselineWholeRun ? 0 : shown.load(ordering: .sequentiallyConsistent)
        current = session
        try session.enableVideo(mode: options.mode, pixelFormat: .bgra)
        if let info = session.modeInfo {
            frameDuration = info.frameDuration
            timeScale = info.timeScale
        }
        let created = try session.makeFramePool(count: preroll + 4)
        let stamp = UInt8(truncatingIfNeeded: KeyerProbe.fills.add(1, ordering: .relaxed).newValue)
        if KeyerProbe.mutation == .fillsOneSlotOnly {
            for index in 0..<created.count {
                guard let frame = created.acquire() else { break }
                fillPattern(frame, index: index, stamp: stamp)
                created.recycle(frame)
            }
        } else {
            // `acquire` hands out the first free slot: take every frame first, fill each, and only then give them all back.
            var held: [FramePool.Frame] = []
            while held.count < created.count, let frame = created.acquire() { held.append(frame) }
            for (index, frame) in held.enumerated() { fillPattern(frame, index: index, stamp: stamp) }
            for frame in held { created.recycle(frame) }
        }
        pool = created
        streamTime.store(0, ordering: .relaxed)
        feeding.store(true, ordering: .relaxed)
        for _ in 0..<preroll {
            if let frame = created.acquire() { scheduleNext(frame) }
        }
        try session.startPlayback(at: 0, timeScale: timeScale)
    }

    // MARK: The stall, the re-open, the replug (owner thread)

    private func handleStall(_ guardian: OutputGuard, end: inout Double) -> OutputGuard {
        stallLock.lock()
        let reports = stallReports
        stallReports = []
        stallLock.unlock()
        guard let report = reports.last else { return guardian }
        summary.stalls += reports.count
        logRemoval()
        let keyerAtStall = guardian.session.heldKeyer   // what the card was keying when the stall was reported
        emit("stall", ["kind": "\(report.kind)", "silenceMs": Int(report.silence.components.seconds * 1000
                        + report.silence.components.attoseconds / 1_000_000_000_000_000),
                       "reopenAvailable": report.reopenAvailable, "deviceRemoved": deviceEvents.removedBySession,
                       "operatorText": OperatorText.stalledTitle])
        guard report.reopenAvailable, summary.reopen == nil else {
            emit("stalled", ["note": "no more automatic re-opens; the operator decides"])
            if summary.reopen != nil, !reportedStallAfterReopen, KeyerProbe.mutation != .toleratesSecondStall {
                reportedStallAfterReopen = true
                fail("the card stalled again after the re-open; the one automatic re-open did not hold")
            }
            return guardian
        }
        // Every discovery event up to here is from before the re-open: the driver's own late arrival for the attached device (a few ms
        // after the discovery is installed, on its thread) can come after on-air, and must not pass for the replug.
        let beforeOpen = deviceEvents.now
        let result = guardian.reopen { try self.route(guardian.session) }
        // An arrival delivered while the open fails is either that late arrival of the driver (the device is not available: it is not
        // listed) or the genuine replug of a fast one (the device is available again, and on Desktop Video 16.5 over Thunderbolt no
        // further event follows). One listing of the attached devices tells them apart, only in that window, and with the output closed.
        // The cutoff is the sample before the open when the device is listed again, else the sample after it.
        let afterEvents = deviceEvents.snapshot()   // one coherent read: the sequence and the arrival it belongs to
        let afterOpen = afterEvents.sequence
        let beforeReplug: Int
        switch KeyerProbe.mutation {
        case .earlyReopenSample: beforeReplug = beforeOpen
        case .cutoffAfterOpen: beforeReplug = afterOpen
        default: beforeReplug = -1   // decided below, once the output is closed
        }
        summary.reopen = "\(result)"
        emit("reopen", ["result": "\(result)", "keyerHeld": describe(guardian.session.heldKeyer)])
        if result == .reopened {
            markStart()
            if waitForCompletions() {
                summary.recoveredAfterReopen = true
                summary.keyerAfterReopen = guardian.session.heldKeyer
                emit("recovered", ["keyer": describe(guardian.session.heldKeyer), "fps": guardian.completionFps ?? 0,
                                   "note": options.keyer ? "check the ATEM: the key must be back without any operator action"
                                                         : "check the picture: back without any operator action"])
                if guardian.session.heldKeyer != keyerAtStall {
                    fail("the re-opened output keys \(describe(guardian.session.heldKeyer)), not \(describe(keyerAtStall)) as before the stall")
                }
            } else {
                fail("no completion within 2 s of the re-open")
            }
            return guardian
        }
        guardian.shutdown()
        guardian.session.close()
        // NO_RUNTIME says Desktop Video is not running or not reachable: that is no cable pull and a replug will not fix it.
        if case .failed(let error) = result, error.code == KeyerProbe.noRuntimeCode, KeyerProbe.mutation != .noRuntimeIsGone {
            emit("error", ["step": "re-open", "error": "\(error)", "noRuntime": true])
            fail("the re-open failed because Desktop Video is not running or not reachable (NO_RUNTIME 0x80FF0002), not because the cable was pulled")
            end = elapsed()
            return guardian
        }
        // A failed re-open is a cable pull only when the device went: the discovery or the session reported the removal since this start,
        // or the open itself says the device is gone. On a card that is still there it is a failure of the step, not a reason to wait.
        var gone = deviceEvents.lastRemoval > startSequence || deviceEvents.removedBySession
        if case .failed(let error) = result, KeyerProbe.reportsDeviceGone(error) { gone = true }
        guard gone else {
            fail("the re-open failed while the device is still present and no removal was seen: \(result)")
            end = elapsed()
            return guardian
        }
        summary.deviceRemoved = true
        guard discoveryStarted else {
            fail("the device is gone, but the discovery did not start, so its return cannot be seen")
            end = elapsed()
            return guardian
        }
        // Wait for it to come back (events counted since this start, so a replug that is already over still counts), then go on air as
        // an operator would. Desktop Video 16.5 sends NO removal for a Thunderbolt pull, not even to the raw SDK (measured on the
        // Monitor 3G, 2026-11-22), only the arrival at the replug: a failed open that says "no device" is the removal, and the probe
        // waits for a removal event only when it has none of that.
        var backCutoff = beforeReplug
        if backCutoff < 0 {
            backCutoff = afterOpen
            // Only an arrival inside the open (after beforeOpen, up to afterOpen) asks for the listing: one after afterOpen is accepted
            // by the wait as it is.
            let decisive = KeyerProbe.mutation == .listsForLaterArrivals ? deviceEvents.snapshot() : afterEvents
            if decisive.arrival > beforeOpen, decisive.arrival > decisive.removal,
               factory.attachedDevices().contains(where: { $0.ref.persistentID == options.device.persistentID }) {
                backCutoff = beforeOpen
                emit("device-listed", ["note": "an arrival came inside the failed re-open and the device is listed again: that is the replug"])
            }
        }
        let since = startSequence
        let removalSeen = deviceEvents.lastRemoval > since
        let goneByOpen: Bool
        if case .failed(let error) = result, KeyerProbe.reportsDeviceGone(error) { goneByOpen = true } else { goneByOpen = false }
        if !removalSeen, goneByOpen {
            emit("device-gone", ["by": "the re-open: no device", "note": "the driver sent no removal; waiting for the arrival"])
        }
        let needsRemoval = KeyerProbe.mutation == .waitsForRemoval || !goneByOpen
        // Gone by the open alone: back is an arrival after the stall, not one since the start went on air.
        let backAfter = needsRemoval || KeyerProbe.mutation == .arrivalSinceStart ? since : max(since, backCutoff)
        guard !needsRemoval || waitForDevice(present: false, since: since), waitForDevice(present: true, since: backAfter) else {
            fail("the device did not come back within \(Int(options.replugWait)) s")
            end = elapsed()
            return guardian
        }
        guard let fresh = goOnAir(initial: false) else {
            fail("back after the replug, but not on air")
            end = elapsed()
            return guardian
        }
        guard startConfirmed else {   // goOnAir logged the failure: the card takes frames and completes none
            end = elapsed()
            return fresh
        }
        summary.backOnAirAfterReplug = true
        emit("replugged", ["keyer": describe(fresh.session.heldKeyer),
                           "note": options.keyer ? "check the ATEM: keyed again" : "check the picture: on air again"])
        end = max(end, elapsed() + 5)
        return fresh
    }

    /// Waits for the discovery to report the device gone (`present: false`) or back (`present: true`) after the sequence number `since`.
    /// Back is an arrival after `since` and after the last removal, if one came: a removal is not required (Desktop Video 16.5 sends none).
    private func waitForDevice(present: Bool, since: Int) -> Bool {
        func reached() -> Bool {
            let events = deviceEvents.snapshot()
            let removal = events.removal
            guard present else { return removal > since }
            if KeyerProbe.mutation == .waitsForRemoval { return removal > since && events.arrival > removal }
            return events.arrival > max(since, removal)
        }
        if !reached() {
            emit("waiting", ["for": present ? "the device to come back" : "the device to go"])
            let limit = elapsed() + options.replugWait
            while elapsed() < limit, !reached() {
                logRemoval()
                usleep(100_000)
            }
            guard reached() else { return false }
        }
        emit(present ? "device-present" : "device-absent", [:])
        return true
    }

    /// The owner thread logs what the SDK's thread only flagged.
    private func logRemoval() {
        if deviceEvents.takeRemovalToLog() { emit("device-removed", [:]) }
    }

    /// A start begins: the removal flag of an earlier start is over, and the discovery's events count from here.
    private func markStart() {
        deviceEvents.clearSessionRemoval()
        startSequence = deviceEvents.now
    }

    // MARK: Steps and status

    private func changeLevel(_ session: OutputSession, to level: UInt8) {
        do {
            try session.setKeyer(KeyerSetting(external: true, level: level))
            emit("keyer-level", ["level": Int(level), "result": "ok", "held": describe(session.heldKeyer)])
        } catch {
            summary.levelStepFailures.append("\(level): \(error)")
            emit("keyer-level", ["level": Int(level), "result": "\(error)", "held": describe(session.heldKeyer)])
            fail("the live level change to \(level) was refused")
        }
    }

    private func status(_ guardian: OutputGuard) {
        let counters = guardian.counters
        emit("status", ["fps": guardian.completionFps ?? 0, "completed": counters.completed, "late": counters.late,
                        "dropped": counters.dropped, "flushed": counters.flushed, "stalled": guardian.isStalled,
                        "keyer": describe(guardian.session.heldKeyer)])
    }

    private func finish(_ guardian: OutputGuard?) -> KeyerProbeSummary {
        if let guardian {
            guardian.shutdown()
            guardian.session.close()   // the kit switches the keyer off before the output
        }
        discovery.stop()
        logRemoval()
        emit("summary", ["keyedOnAir": summary.keyedOnAir, "stalls": summary.stalls, "reopen": summary.reopen ?? "none",
                         "recoveredAfterReopen": summary.recoveredAfterReopen, "keyerAfterReopen": describe(summary.keyerAfterReopen),
                         "disableResult": summary.disableResult.map { "\($0)" } ?? "none", "deviceRemoved": summary.deviceRemoved,
                         "backOnAirAfterReplug": summary.backOnAirAfterReplug, "exitCode": Int(summary.exitCode)])
        return summary
    }

    private func fail(_ message: String) {
        emit("step-failed", ["what": message])
        if summary.exitCode == 0 { summary.exitCode = 8 }
    }

    /// Whether the current start shows a frame within 2 s: `completed` or `displayedLate` after this start's baseline (a dropped or a
    /// flushed frame is the card in trouble, not on air).
    private func waitForCompletions() -> Bool {
        let limit = elapsed() + 2
        while elapsed() < limit {
            logRemoval()
            if shown.load(ordering: .relaxed) > startBaseline { return true }
            usleep(5_000)
        }
        return false
    }

    // MARK: Frame path (SDK thread)

    private func completed(_ completion: Completion) {
        if completion.result == .completed || completion.result == .displayedLate { shown.add(1, ordering: .relaxed) }
        guard feeding.load(ordering: .relaxed), completion.result != .flushed, let frame = completion.frame,
              pool?.reserve(frame) == true else { return }
        scheduleNext(frame)
    }

    private func scheduleNext(_ frame: FramePool.Frame) {
        guard let session = current else { return }
        let time = streamTime.add(frameDuration, ordering: .relaxed).newValue - frameDuration
        frame.tag = tags.add(1, ordering: .relaxed).oldValue
        do { try session.schedule(frame, at: time, duration: frameDuration, timeScale: timeScale) } catch { pool?.recycle(frame) }
    }

    /// Premultiplied BGRA (the ATEM's Pre Multiplied Key): the top half is white with alpha ramping from 0 at the left to 255 at the
    /// right (semi-transparent keying); the bottom half is transparent with one opaque orange box whose position depends on the pool slot,
    /// so the box steps across the screen while frames cycle (motion = completions arriving).
    private func fillPattern(_ frame: FramePool.Frame, index: Int, stamp: UInt8) {
        _ = frame.withBytes { bytes, rowBytes in
            let width = frame.width, height = frame.height
            let box = max(16, height / 6)
            let boxX = (index * box) % max(1, width - box)
            // Three row templates, copied row by row (a pool is filled once per start; no per-frame work).
            var ramp = [UInt8](repeating: 0, count: width * 4)
            var boxRow = [UInt8](repeating: 0, count: width * 4)
            let clear = [UInt8](repeating: 0, count: width * 4)
            for x in 0..<width {
                let alpha = UInt8(x * 255 / max(1, width - 1))
                ramp[x * 4] = alpha; ramp[x * 4 + 1] = alpha; ramp[x * 4 + 2] = alpha; ramp[x * 4 + 3] = alpha
            }
            for x in boxX..<min(width, boxX + box) {
                boxRow[x * 4] = stamp; boxRow[x * 4 + 1] = 128; boxRow[x * 4 + 2] = 255; boxRow[x * 4 + 3] = 255
            }
            for y in 0..<height {
                let source = y < height / 2 ? ramp : (y >= height * 2 / 3 && y < height * 2 / 3 + box ? boxRow : clear)
                source.withUnsafeBytes { (bytes + y * rowBytes).copyMemory(from: $0.baseAddress!, byteCount: width * 4) }
            }
        }
    }

    // MARK: Log

    private func elapsed() -> Double { Date().timeIntervalSince(started) }

    private func describe(_ keyer: KeyerSetting?) -> String {
        guard let keyer else { return "none" }
        return "\(keyer.external ? "external" : "internal") \(keyer.level)"
    }

    /// One JSON line per event, from any thread.
    private func emit(_ event: String, _ fields: [String: Any]) {
        var object = fields
        object["event"] = event
        object["ms"] = Int((elapsed() * 1000).rounded())   // milliseconds since the start
        let line: String
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) {
            line = text
        } else {
            line = "{\"event\":\"\(event)\",\"error\":\"unserializable fields\"}"
        }
        logLock.lock()
        log(line)
        logLock.unlock()
    }
}
