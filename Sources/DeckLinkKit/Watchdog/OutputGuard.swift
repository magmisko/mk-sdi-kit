import Foundation
import Synchronization

// The guard: a session with the watchdog judge, the stall state and the one bounded re-open (docs/SDI-GUIDE.md rules 2 to 5).
//
// THE COMPLETION PATH TAKES NO LOCK. The session reports every completion to the guard on the SDK's thread; the guard only does atomic
// adds and one atomic store there. The judge (a plain value) lives behind a lock that only the judging side takes: the guard's own
// deadline thread, or the app's tick calling `verdict(now:)`.
//
// WAKE
//  - `.ownDeadline` (MK Wall): a kit thread waits for the deadline, and only while playing. Off air it waits without a timeout: no
//    wake-ups. Detection time is the bound.
//  - `.appTick` (MK Studio): no thread. The app calls `verdict(now:)` from its own tick. Detection time is the bound plus the tick.

public enum ReopenPolicy: Sendable, Equatable {
    /// One automatic re-open per operator start or device arrival (the guide).
    case oncePerStart
    /// Never (an app that wants to decide alone).
    case never
}

public enum ReopenResult: Equatable, Sendable {
    case reopened
    case refusedByPolicy
    case failed(DeckLinkError)
}

/// What the guard tells the app when the card is silent.
public struct StallReport: Sendable, Equatable {
    public var kind: StallKind
    public var silence: Duration
    public var stalls: Int
    public var reopens: Int
    /// Whether the policy would allow a re-open now.
    public var reopenAvailable: Bool
}

public final class OutputGuard: OutputSessionObserver, @unchecked Sendable {
    public enum Wake: Sendable { case ownDeadline, appTick }

    public enum Mutation: Sendable {
        case none
        /// `reopen` and `shutdown` are allowed on the guard's own thread (the shutdown then waits on itself, for 0.5 s here).
        case allowsOwnThreadCalls
        /// The deadline thread keeps its id after it has exited.
        case keepsGuardThreadAfterExit
        /// A re-open whose route fails leaves the new card's output enabled (before v0.2.0).
        case failedReopenKeepsOutput
        /// Round 7 (K1): a re-open gives the new session the old one's generation, so the app cannot tell their events apart.
        case reopenKeepsGeneration
        /// Round 8 (K1): a re-open whose open fails leaves the guard on the fresh generation of the session that never came.
        case failedOpenKeepsFreshGeneration
        /// Round 16: a completion is counted before its time is stored (a merge in between judges with the time of no completion).
        case countsBeforeCompletionTime
        /// Round 16 (review 15): the route's NO_DEVICE comes back unchanged, as if the guarded card were gone.
        case routeNoDeviceIsGuardedCard
        /// Round 17: a route's NO_DEVICE is never checked against the guarded card (round 16): a card pulled during the route stays listed.
        case routeNoDeviceSkipsGuardedCheck
        /// Round 17: a merge that records a recovery does not wake the deadline thread (an app reader of `counters` steals the wake).
        case recoveryMergeDoesNotWake
        /// Round 17: the deadline thread samples the judging time after its merge (a delay in between judges new time against old counts).
        case judgesAfterMerge
        /// Round 17: `lastAt` is a plain store (two completion threads can leave the older time).
        case lastCompletionTimeMayGoBack
        /// Round 18: the presence open after a route's NO_DEVICE runs beside the guard's fresh session on the card (still open).
        case presenceCheckBesideOpenSession
        /// Round 18: the deadline thread calls the app's clock with the guard's lock held.
        case clockUnderLock
        /// Round 20 (review 19): after its wake the deadline thread samples the app's clock before it looks at `quitting`.
        case clockBeforeQuitCheck
    }
    /// Checks only (round 20): called on the deadline thread right before it parks with nothing to judge (idle, off air).
    nonisolated(unsafe) public static var threadParkingProbe: (() -> Void)?
    /// Checks only: called inside `reopen`, after the generation moved on and before the old session is closed (its events still arrive).
    nonisolated(unsafe) public static var reopenBeforeCloseProbe: (() -> Void)?
    /// Checks only (round 16): called on the SDK thread inside `sessionDidComplete`, right after the completion was counted.
    nonisolated(unsafe) public static var completionCountedProbe: (() -> Void)?
    /// Checks only (round 17): called on the deadline thread right after its second merge, with `state` HELD (completions take no lock, so
    /// a check may block here while it delivers completions; it must not call back into the guard's locked readers).
    nonisolated(unsafe) public static var threadAfterMergeProbe: (() -> Void)?
    /// Checks only (round 17): called in `sessionDidComplete` after the completion's time was taken and before it is stored.
    nonisolated(unsafe) public static var completionBeforeTimeStoreProbe: ((Completion) -> Void)?
    /// NEGATIVE CONTROL for the checks only.
    nonisolated(unsafe) public static var mutation: Mutation = .none

    public private(set) var session: OutputSession
    public let wake: Wake
    public let reopenPolicy: ReopenPolicy
    public let clock: KitClock
    /// Called on the guard's own deadline thread (`.ownDeadline` only) when the card turns out to be silent. The app decides what goes on
    /// air. Do NOT call `reopen(route:)` or `shutdown()` from inside it: they close, open and route on the owner's objects, which belong to
    /// the owner thread, or wait for this very thread. HOP TO THE OWNER THREAD, then call them there. Both report the mistake to
    /// `OutputSession.misuseHandler` and do nothing.
    public var onStall: ((StallReport) -> Void)?

    private let factory: OutputBackendFactory
    private let state = NSLock()
    private var watchdog: CompletionWatchdog
    private var ledger: StallLedger
    /// Read by the app inside the tagged device handlers, on the driver's thread: lock-free.
    private let currentGeneration: Atomic<UInt64>

    // The lock-free mailbox of the SDK thread.
    private let completedCount = Atomic<Int>(0)
    private let lateCount = Atomic<Int>(0)
    private let droppedCount = Atomic<Int>(0)
    private let flushedCount = Atomic<Int>(0)
    private let refusedCount = Atomic<Int>(0)
    /// Set while a stall is reported: a completion then wakes the deadline thread (it sleeps without a timeout while stalled).
    private let stallFlag = Atomic<Bool>(false)
    private let lastAt = Atomic<UInt64>(0)
    private var seen = (completed: 0, late: 0, dropped: 0, flushed: 0, refused: 0)

    // The deadline thread.
    private let wakeSignal = DispatchSemaphore(value: 0)
    private var thread: Thread?
    private var quitting = false
    private let wakeUps = Atomic<Int>(0)
    private var finished = DispatchSemaphore(value: 0)
    private var guardThread: pthread_t?

    /// Create the guard before the first `enableVideo` (or after `releaseOutput`): the session's observer may be set only while no
    /// callback can run.
    public init(session: OutputSession, watchdog: CompletionWatchdog, wake: Wake, reopenPolicy: ReopenPolicy = .oncePerStart,
                factory: OutputBackendFactory = RealOutputBackendFactory.shared) {
        self.session = session
        self.currentGeneration = Atomic<UInt64>(session.generation)
        self.watchdog = watchdog
        self.ledger = StallLedger(mutation: watchdog.mutation)
        self.wake = wake
        self.reopenPolicy = reopenPolicy
        self.clock = session.clock
        self.factory = factory
        session.observer = self
        if wake == .ownDeadline {
            let thread = Thread { [unowned(unsafe) self] in self.threadMain() }
            thread.name = "DeckLinkKit.guard"
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()
        }
    }

    deinit { shutdown() }

    /// Stops the deadline thread and detaches from the session (it is not closed). Idempotent. Not from inside a session callback, and not
    /// on the guard's own thread (inside `onStall`): that is reported to `OutputSession.misuseHandler`. With a replaced handler that
    /// returns, such a call returns WITHOUT stopping the thread, and the guard can then be freed under its running thread: that outcome
    /// exists only after a misuse.
    public func shutdown() {
        let onOwnThread = isOnGuardThread
        if onOwnThread, OutputGuard.mutation != .allowsOwnThreadCalls {
            OutputSession.misuseHandler("OutputGuard.shutdown() was called on the guard's own thread (inside onStall, or by the last reference going away there): it would wait for itself; hop to the owner thread")
            return
        }
        state.lock()
        let wasQuitting = quitting
        quitting = true
        state.unlock()
        session.detachObserver()   // behind the gate: an SDK thread inside sessionDidComplete finishes before the guard can go away
        guard !wasQuitting, thread != nil else { return }
        wakeSignal.signal()
        if onOwnThread { _ = finished.wait(timeout: .now() + 0.5) } else { finished.wait() }
    }

    /// Whether the deadline thread is running (false for `.appTick`, and after `shutdown()`).
    public var hasDeadlineThread: Bool {
        state.lock()
        defer { state.unlock() }
        return guardThread != nil
    }

    /// True when the calling thread is this guard's deadline thread.
    private var isOnGuardThread: Bool {
        state.lock()
        defer { state.unlock() }
        guard let guardThread else { return false }
        return pthread_equal(pthread_self(), guardThread) != 0
    }

    // MARK: What the app can read

    /// The generation of the session the guard serves. It moves to the new session's number at the START of `reopen`, before the old
    /// session is closed. A device event (`onDeviceRemovedTagged`, `onProfileChangingTagged`, `onProfileActivatedTagged`) whose
    /// generation differs from this one comes from a session the guard has left: drop it. Read it when the event arrives, not earlier.
    /// Lock-free: safe to read inside a device handler on the driver's thread.
    public var sessionGeneration: UInt64 { currentGeneration.load(ordering: .acquiring) }

    public var counters: WatchdogCounters {
        state.lock()
        defer { state.unlock() }
        mergeLocked()
        return watchdog.counters
    }

    /// Completions per second over the last whole second, from completions only; nil until a window closed and off air.
    public var completionFps: Double? { locked { $0.watchdog.completionFps } }
    public var stalls: Int { locked { $0.ledger.stalls } }
    public var reopens: Int { locked { $0.ledger.reopens } }
    public var recoveries: Int { locked { $0.ledger.recoveries } }
    public var isStalled: Bool { locked { $0.ledger.stalled } }
    /// How often the deadline thread woke up (a check: off air it must stay at 0).
    public var wakeUpCount: Int { wakeUps.load(ordering: .relaxed) }

    private func locked<T>(_ body: (OutputGuard) -> T) -> T {
        state.lock()
        defer { state.unlock() }
        mergeLocked()
        return body(self)
    }

    /// The verdict at `now` (host ticks). With `.appTick` this is the app's call from its own tick. The first time it finds the card
    /// silent it counts the stall in the ledger (once per silence).
    public func verdict(now: UInt64) -> Verdict {
        state.lock()
        defer { state.unlock() }
        mergeLocked()
        let verdict = watchdog.verdict(now: now)
        if case .stalled = verdict, !watchdog.stallReported {
            watchdog.markStallReported()
            _ = ledger.stallFired()
            stallFlag.store(true, ordering: .relaxed)
        }
        return verdict
    }

    // MARK: The operator and the re-open

    /// The operator pressed Start, or the device arrived again: one more automatic re-open is allowed (guide rule 4).
    public func operatorStart() {
        state.lock()
        ledger.rearm()
        state.unlock()
    }

    /// Closes the session, opens the device again by ID (a fresh iterator), applies the held connector, calls `route` (the app enables
    /// the output with the new `session`, schedules the preroll and starts playback, in its own order) and watches the new start.
    /// The held SDI Level is written by `enableVideo` right after the video output is enabled (the kit's order).
    /// One re-open per start: the policy answers `.refusedByPolicy` otherwise, and the card stays stalled.
    /// When the route throws (v0.2.0), the new session's output is released before `.failed` is returned: the card is free again, the
    /// device and its held configuration stay with `session`, and the app closes it as usual. A NO_DEVICE thrown by the route comes back
    /// as `E_FAIL` (call "re-open route", the original in the note): `isNoDevice` on `.failed` comes only from the guard's own open and
    /// held settings of this card (round 16). Round 17: after a route's NO_DEVICE the guard opens its own card once more by identity; if that
    /// open answers NO_DEVICE, `.failed` carries THAT error (the card is gone), otherwise the E_FAIL. Round 18: before that open the guard
    /// closes its fresh session (as after a failed open, `session` is then a closed session the app closes again as usual).
    public func reopen(route: () throws -> Void) -> ReopenResult {
        if isOnGuardThread, OutputGuard.mutation != .allowsOwnThreadCalls {
            let message = "OutputGuard.reopen(route:) was called on the guard's deadline thread (inside onStall): it closes, opens and routes the owner's objects; hop to the owner thread"
            OutputSession.misuseHandler(message)
            return .failed(DeckLinkError(hresult: Int32(truncatingIfNeeded: 0x80FF_0005), call: "reopen", note: message))
        }
        state.lock()
        let allowed = reopenPolicy == .oncePerStart && ledger.mutation != .skipsReopen
            && (ledger.reopenAvailable || ledger.mutation == .retriesEveryStall)
        if allowed { ledger.reopenStarted() }
        state.unlock()
        guard allowed else { return .refusedByPolicy }

        let old = session
        let id = old.id
        let connector = old.heldConnector
        let level = old.heldLevel
        let keyer = old.heldKeyer
        let freshGeneration = OutputGuard.mutation == .reopenKeepsGeneration ? old.generation : OutputSession.reserveGeneration()
        currentGeneration.store(freshGeneration, ordering: .releasing)
        old.detachObserver()
        OutputGuard.reopenBeforeCloseProbe?()
        old.close()
        var installed = false
        var routeAnsweredNoDevice = false
        do {
            // The fresh session takes the handlers before it registers the device events (a pull in between must reach the app).
            let fresh = try OutputSession.open(id, factory: factory, clock: clock, generation: freshGeneration, inheriting: old)
            if let connector { try fresh.setConnector(connector) }
            if let level { try fresh.setSDILevel(level) }
            if let keyer { try fresh.setKeyer(keyer) }  // held; written by the route's enableVideo
            state.lock()
            session = fresh
            installed = true
            watchdog.stopped()
            state.unlock()
            fresh.observer = self
            do {
                try route()
            } catch let error as DeckLinkError where error.isNoDevice && OutputGuard.mutation != .routeNoDeviceIsGuardedCard {
                // Round 16 (review 15): the route may open other devices; its NO_DEVICE is no proof that THIS card is gone (an app would
                // report the attached card gone). Whether THIS card is gone is asked once, after the release (below).
                routeAnsweredNoDevice = true
                throw DeckLinkError(hresult: Int32(truncatingIfNeeded: 0x8000_4005), call: "re-open route",
                                    note: "the route answered \(error); NO_DEVICE from the route is not proof that the guarded card is gone")
            }
            return .reopened
        } catch let error as DeckLinkError {
            restoreGeneration(old, installed: installed)
            releaseAfterFailedReopen()
            // Round 17: the guarded card itself may be the one the route found gone (its input side): ask its own open, once.
            if routeAnsweredNoDevice, OutputGuard.mutation != .routeNoDeviceSkipsGuardedCheck {
                // Round 18 (review 17): close the guard's fresh session on this card first, so the presence open's registration and
                // close cannot clear that session's profile or frame callbacks (a card may share them across handles).
                if OutputGuard.mutation != .presenceCheckBesideOpenSession { closeCurrentSession() }
                if let gone = guardedCardGone(id) { return .failed(gone) }
            }
            return .failed(error)
        } catch {
            restoreGeneration(old, installed: installed)
            releaseAfterFailedReopen()
            return .failed(DeckLinkError(hresult: Int32(truncatingIfNeeded: 0x8000_4005), call: "re-open route", note: "\(error)"))
        }
    }

    private func closeCurrentSession() {
        state.lock()
        let current = session
        state.unlock()
        current.close()
    }

    /// One identity open of the guarded card after a route's NO_DEVICE (the fresh output is released already): NO_DEVICE from this card's
    /// own open is the answer; any other answer (a card that opens, enumeration failed, busy) is no proof and returns nil. The probe
    /// session is closed at once and never installed.
    private func guardedCardGone(_ id: DeviceID) -> DeckLinkError? {
        do {
            let probe = try OutputSession.open(id, factory: factory, clock: clock)
            probe.close()
            return nil
        } catch {
            return error.isNoDevice ? error : nil
        }
    }

    /// The new session never came: the guard still serves the old (closed) one.
    private func restoreGeneration(_ old: OutputSession, installed: Bool) {
        guard !installed, OutputGuard.mutation != .failedOpenKeepsFreshGeneration else { return }
        currentGeneration.store(old.generation, ordering: .releasing)
    }

    /// The route failed part-way: an output it enabled must not stay enabled with nothing scheduled. Owner thread (inside `reopen`).
    /// The old session is closed already, so this is a no-op when the failure came before the new session was installed.
    private func releaseAfterFailedReopen() {
        guard OutputGuard.mutation != .failedReopenKeepsOutput else { return }
        state.lock()
        let current = session
        state.unlock()
        current.releaseOutput()
    }

    // MARK: OutputSessionObserver (SDK thread: atomics only)

    public func sessionDidStart(hostTime: UInt64) {
        state.lock()
        watchdog.started(at: hostTime)
        seen = (completedCount.load(ordering: .relaxed), lateCount.load(ordering: .relaxed), droppedCount.load(ordering: .relaxed),
                flushedCount.load(ordering: .relaxed), refusedCount.load(ordering: .relaxed))
        state.unlock()
        if wake == .ownDeadline { wakeSignal.signal() }
    }

    public func sessionDidStop() {
        state.lock()
        watchdog.stopped()
        ledger.offAir()
        state.unlock()
        if wake == .ownDeadline { wakeSignal.signal() }
    }

    public func sessionDidComplete(_ completion: Completion) {
        // Round 16: the time first, then the count (releasing; the merge loads the counts acquiring), so a merge that sees the new count
        // also sees this completion's time, never the 0 of a start without completions (a false completionsStopped).
        let oldOrder = OutputGuard.mutation == .countsBeforeCompletionTime
        OutputGuard.completionBeforeTimeStoreProbe?(completion)
        if !oldOrder { storeLastAt(completion.hostTime) }
        switch completion.result {
        case .completed: completedCount.add(1, ordering: .releasing)
        case .displayedLate: lateCount.add(1, ordering: .releasing)
        case .dropped: droppedCount.add(1, ordering: .releasing)
        case .flushed: flushedCount.add(1, ordering: .releasing)
        }
        OutputGuard.completionCountedProbe?()
        if oldOrder { storeLastAt(completion.hostTime) }
        if stallFlag.load(ordering: .relaxed) { wakeSignal.signal() }
    }

    /// Round 17: the newest time wins (`OutputBackendEvents` does not promise serialized completions: two threads can store out of order).
    private func storeLastAt(_ time: UInt64) {
        if OutputGuard.mutation == .lastCompletionTimeMayGoBack { lastAt.store(time, ordering: .relaxed); return }
        var current = lastAt.load(ordering: .relaxed)
        while time > current {
            let result = lastAt.compareExchange(expected: current, desired: time, ordering: .relaxed)
            if result.exchanged { return }
            current = result.original
        }
    }

    public func sessionScheduleRefused(_ error: DeckLinkError) { refusedCount.add(1, ordering: .relaxed) }

    // MARK: Judging side

    /// Merges what the SDK thread collected into the judge. Caller holds `state`.
    private func mergeLocked() {
        let now = (completed: completedCount.load(ordering: .acquiring), late: lateCount.load(ordering: .acquiring),
                   dropped: droppedCount.load(ordering: .acquiring), flushed: flushedCount.load(ordering: .acquiring),
                   refused: refusedCount.load(ordering: .relaxed))
        let delta = (completed: now.completed - seen.completed, late: now.late - seen.late, dropped: now.dropped - seen.dropped,
                     flushed: now.flushed - seen.flushed, refused: now.refused - seen.refused)
        guard delta.completed + delta.late + delta.dropped + delta.flushed + delta.refused > 0 else { return }
        seen = now
        guard watchdog.startedAt != nil else { return }
        let total = delta.completed + delta.late + delta.dropped + delta.flushed
        watchdog.absorb(completed: delta.completed, late: delta.late, dropped: delta.dropped, flushed: delta.flushed,
                        refused: delta.refused, lastAt: total > 0 ? lastAt.load(ordering: .relaxed) : nil)
        if total > 0, ledger.completionArrived() {   // the card confirms pictures again
            stallFlag.store(false, ordering: .relaxed)
            // An app reader can win this merge before the SDK thread reads the flag (no signal then): wake the thread, which sleeps
            // without a timeout while stalled, so it re-reads its deadline.
            if wake == .ownDeadline, OutputGuard.mutation != .recoveryMergeDoesNotWake { wakeSignal.signal() }
        }
    }

    private func threadMain() {
        state.lock()
        guardThread = pthread_self()
        state.unlock()
        while true {
            state.lock()
            if quitting {
                // The thread is about to end: forget its id, which the system may give to another thread (a stale id would make
                // `isOnGuardThread` report a later, innocent caller as the guard's own thread).
                if OutputGuard.mutation != .keepsGuardThreadAfterExit { guardThread = nil }
                state.unlock()
                finished.signal()
                return
            }
            mergeLocked()
            let deadline = watchdog.deadline
            state.unlock()

            if let deadline {
                let now = clock.now()
                let seconds = deadline > now ? Double(deadline - now) / clock.ticksPerSecond : 0.001
                _ = wakeSignal.wait(timeout: .now() + max(0.001, seconds))
            } else if watchdog.mutation == .timedWaitWhileIdle {
                _ = wakeSignal.wait(timeout: .now() + .milliseconds(20))
            } else {
                OutputGuard.threadParkingProbe?()
                wakeSignal.wait()  // off air, or already reported: no timed wake-up
            }
            wakeUps.add(1, ordering: .relaxed)

            // Round 18 (review 17): the app's clock (public `KitClock.now`) is called WITHOUT the guard's lock, so a clock that reads the
            // guard cannot deadlock this thread; still taken before the merge (round 17).
            // Round 20: a shutdown that woke the thread is honoured BEFORE the app's clock runs: a clock that waits on the owner's queue
            // must not meet a thread the owner's shutdown() is waiting for.
            if OutputGuard.mutation != .clockBeforeQuitCheck {
                state.lock()
                let quit = quitting
                state.unlock()
                if quit { continue }   // the top of the loop ends the thread
            }
            let sampledOutside = clock.now()
            state.lock()
            if quitting {
                // The thread is about to end: forget its id, which the system may give to another thread (a stale id would make
                // `isOnGuardThread` report a later, innocent caller as the guard's own thread).
                if OutputGuard.mutation != .keepsGuardThreadAfterExit { guardThread = nil }
                state.unlock()
                finished.signal()
                return
            }
            // Round 17: the time to judge with is taken BEFORE the merge: a delay after it must not judge later time against older counts.
            let sampled = OutputGuard.mutation == .clockUnderLock ? clock.now() : sampledOutside
            mergeLocked()
            OutputGuard.threadAfterMergeProbe?()
            let now = OutputGuard.mutation == .judgesAfterMerge ? clock.now() : sampled
            var report: StallReport?
            if watchdog.hasExpired(now: now) {
                let kind = watchdog.stallKind
                let silence = watchdog.silence(now: now)
                watchdog.markStallReported()
                _ = ledger.stallFired()
                stallFlag.store(true, ordering: .relaxed)
                report = StallReport(kind: kind, silence: silence, stalls: ledger.stalls, reopens: ledger.reopens,
                                     reopenAvailable: reopenPolicy == .oncePerStart && ledger.reopenAvailable)
            }
            state.unlock()
            if let report { onStall?(report) }
        }
    }
}
