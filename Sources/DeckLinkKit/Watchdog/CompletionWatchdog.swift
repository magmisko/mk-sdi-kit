import Foundation

// The completion watchdog's judge (docs/SDI-GUIDE.md rules 1, 2 and 5). Pure: no threads, no clock of its own, no timers. The app
// passes host ticks in, and reads a verdict out. Extracted from MK Wall's T56 OutputEngine; MK Studio's card_watchdog.h moves here in step 3.
//
// THE RULE
//  - On air means completions arrive. Nothing is believed from S_OK return codes or from the mode constant.
//  - The first completion must come within preroll + 10 frame periods after StartScheduledPlayback; afterwards no completion for
//    25 frame periods is a stall. Both bounds are clamped to 0.3 - 1.0 s (24p: 25 periods = 1043 ms becomes 1000 ms, a documented change).
//  - Not started means no verdict and no wake-up: `.idle` is an explicit state, never a 0 sentinel.

/// Faults that the checks build into the judge and the stall ledger (NEGATIVE CONTROLS). Production uses `.none`.
public enum WatchdogMutation: Sendable, Equatable {
    case none
    /// The old thread: an untimed wait that nothing ever wakes while the card is silent (no deadline is ever offered).
    case untimedWait
    /// The watchdog watches only until the first completion came.
    case armsOnlyBeforeFirstCompletion
    /// A stall does not open the card again.
    case skipsReopen
    /// Every stall opens the card again, without a limit.
    case retriesEveryStall
    /// A bound of one frame period: normal jitter looks like a stall.
    case tooShortBound
    /// The 0.3 s floor and the 1.0 s ceiling are not applied.
    case noClamp
    /// A flushed or refused frame is not treated as a device going away.
    case ignoresDeviceGoing
    /// A new start keeps the last completion of the previous run (a re-open then reports the wrong kind of stall).
    case startKeepsLastCompletion
    /// The guard's thread wakes every 20 ms while nothing is on air.
    case timedWaitWhileIdle
    /// The frame rate shown is the mode's nominal rate, not what the card confirmed.
    case fpsFromPeriod
}

public enum StallKind: Sendable, Equatable {
    /// Playback started and not one completion ever came (the stuck driver of 2026-11-12).
    case noFirstCompletion
    /// Completions came and then stopped.
    case completionsStopped
}

public enum Verdict: Equatable, Sendable {
    /// Not started: no verdict, no wake-up.
    case idle
    /// Playing, no completion yet; one must come by `deadline` (host ticks).
    case waitingForFirst(deadline: UInt64)
    case healthy(deadline: UInt64)
    case stalled(kind: StallKind, silence: Duration)
    /// Flushed completions or refused schedules while playing: the device is going away (guide rule 5). Wait for the arrival; do not
    /// retry in a loop.
    case deviceGoing(flushed: Int, refusedSchedules: Int)
}

/// Counted from completions only (never from the mode, never from return codes).
public struct WatchdogCounters: Sendable, Equatable {
    public var completed = 0
    public var late = 0
    public var dropped = 0
    public var flushed = 0
    /// Completions per second over the last whole 1 s window; nil before the first window closed.
    public var completionFps: Double?
    public init() {}
}

public struct CompletionWatchdog: Sendable {
    public var framePeriodTicks: UInt64
    public let ticksPerSecond: Double
    public var prerollFrames: Int
    public var stallPeriods: Int
    public var floor: Duration
    public var ceiling: Duration
    public var mutation: WatchdogMutation

    public private(set) var startedAt: UInt64?
    public private(set) var lastCompletionAt: UInt64?
    /// The judge already reported this silence (no second report until a completion or a new start).
    public private(set) var stallReported = false
    public private(set) var counters = WatchdogCounters()
    public private(set) var flushedSinceStart = 0
    public private(set) var refusedSinceStart = 0

    private var fpsWindowStart: UInt64 = 0
    private var fpsWindowCount = 0

    public init(framePeriodTicks: UInt64, ticksPerSecond: Double, prerollFrames: Int, stallPeriods: Int = 25,
                floor: Duration = .milliseconds(300), ceiling: Duration = .seconds(1), mutation: WatchdogMutation = .none) {
        self.framePeriodTicks = framePeriodTicks
        self.ticksPerSecond = ticksPerSecond
        self.prerollFrames = prerollFrames
        self.stallPeriods = stallPeriods
        self.floor = floor
        self.ceiling = ceiling
        self.mutation = mutation
    }

    /// With the frame period as a duration and the mach clock.
    public init(framePeriod: Duration, prerollFrames: Int, stallPeriods: Int = 25, floor: Duration = .milliseconds(300),
                ceiling: Duration = .seconds(1), clock: KitClock = .mach, mutation: WatchdogMutation = .none) {
        let ticks = UInt64(max(1, CompletionWatchdog.seconds(framePeriod) * clock.ticksPerSecond))
        self.init(framePeriodTicks: ticks, ticksPerSecond: clock.ticksPerSecond, prerollFrames: prerollFrames, stallPeriods: stallPeriods,
                  floor: floor, ceiling: ceiling, mutation: mutation)
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    // MARK: Input

    /// StartScheduledPlayback succeeded (or the output is on air): the watch begins; counters and the silence start over.
    public mutating func started(at hostTime: UInt64) {
        startedAt = hostTime
        if mutation != .startKeepsLastCompletion { lastCompletionAt = nil }
        stallReported = false
        counters = WatchdogCounters()
        flushedSinceStart = 0
        refusedSinceStart = 0
        fpsWindowStart = 0
        fpsWindowCount = 0
    }

    /// Playback stopped, or the session is gone: back to `.idle`.
    public mutating func stopped() {
        startedAt = nil
        lastCompletionAt = nil
        stallReported = false
        counters.completionFps = nil
        fpsWindowStart = 0
        fpsWindowCount = 0
    }

    public mutating func completed(_ completion: Completion) { completed(at: completion.hostTime, result: completion.result) }

    /// One completion from the card: the proof that the output runs. Every result counts as proof of life (a flushed frame is the card
    /// answering) and into the frame rate window; the per-result counters keep them apart.
    public mutating func completed(at hostTime: UInt64, result: FrameResult) {
        lastCompletionAt = hostTime
        stallReported = false
        switch result {
        case .completed: counters.completed += 1
        case .displayedLate: counters.late += 1
        case .dropped: counters.dropped += 1
        case .flushed:
            counters.flushed += 1
            flushedSinceStart += 1
        }
        fpsWindowCount += 1
        if fpsWindowStart == 0 {
            fpsWindowStart = hostTime
        } else if Double(hostTime &- fpsWindowStart) >= ticksPerSecond {
            counters.completionFps = Double(fpsWindowCount) * ticksPerSecond / Double(hostTime &- fpsWindowStart)
            fpsWindowStart = hostTime
            fpsWindowCount = 0
        }
    }

    /// A `ScheduleVideoFrame` that failed while playing (guide rule 5).
    public mutating func scheduleRefused() { refusedSinceStart += 1 }

    /// Completions that a lock-free feeder collected between two looks: counts since the last look and the time of the latest one.
    /// Used by `OutputGuard`; an app that sees every completion calls `completed(_:)` instead.
    mutating func absorb(completed: Int, late: Int, dropped: Int, flushed: Int, refused: Int, lastAt: UInt64?) {
        guard let lastAt else {
            refusedSinceStart += refused
            return
        }
        counters.completed += completed
        counters.late += late
        counters.dropped += dropped
        counters.flushed += flushed
        flushedSinceStart += flushed
        refusedSinceStart += refused
        let total = completed + late + dropped + flushed
        if total > 0 {
            lastCompletionAt = lastAt
            stallReported = false
            fpsWindowCount += total
            if fpsWindowStart == 0 {
                fpsWindowStart = lastAt
            } else if Double(lastAt &- fpsWindowStart) >= ticksPerSecond {
                counters.completionFps = Double(fpsWindowCount) * ticksPerSecond / Double(lastAt &- fpsWindowStart)
                fpsWindowStart = lastAt
                fpsWindowCount = 0
            }
        }
    }

    /// The judge has reported this silence: no deadline is offered until a completion or a new start.
    /// A reported stall also shows 0 frames per second until a whole window of completions has closed again.
    public mutating func markStallReported() {
        stallReported = true
        counters.completionFps = 0
    }

    // MARK: Judgement

    /// Completions per second over the last whole second; from completions only (nil until the first window closed, and off air).
    public var completionFps: Double? {
        if mutation == .fpsFromPeriod, startedAt != nil { return ticksPerSecond / Double(max(1, framePeriodTicks)) }
        return counters.completionFps
    }

    /// The longest the card may stay silent, in host ticks. Before the first completion: the preroll plus 10 frame periods;
    /// afterwards `stallPeriods` (25). Clamped to the floor and the ceiling (0.3 - 1.0 s).
    public func bound(afterFirstCompletion: Bool) -> UInt64 {
        if mutation == .tooShortBound { return max(1, framePeriodTicks) }
        let period = Double(framePeriodTicks) / ticksPerSecond
        let frames = afterFirstCompletion ? Double(stallPeriods) : Double(prerollFrames) + 10
        var seconds = frames * period
        if mutation != .noClamp { seconds = min(CompletionWatchdog.seconds(ceiling), max(CompletionWatchdog.seconds(floor), seconds)) }
        return UInt64(seconds * ticksPerSecond)
    }

    /// The host time by which the next completion must have come, nil when nothing is watched (not started, already reported).
    /// This is the only thing a wait loop needs: nil means wait without a timeout (no wake-ups off air).
    public var deadline: UInt64? {
        guard let startedAt, !stallReported, mutation != .untimedWait else { return nil }
        if mutation == .armsOnlyBeforeFirstCompletion, lastCompletionAt != nil { return nil }
        let base = lastCompletionAt ?? startedAt
        return base &+ bound(afterFirstCompletion: lastCompletionAt != nil)
    }

    /// True when the card has been silent past its bound and the silence was not reported yet.
    public func hasExpired(now: UInt64) -> Bool {
        guard let deadline else { return false }
        return now >= deadline
    }

    /// Host ticks since the last completion, or since the start before the first one; 0 when not started.
    public func silenceTicks(now: UInt64) -> UInt64 {
        guard let base = lastCompletionAt ?? startedAt else { return 0 }
        return now &- base
    }

    public func silence(now: UInt64) -> Duration {
        .nanoseconds(Int64(Double(silenceTicks(now: now)) / ticksPerSecond * 1e9))
    }

    public var stallKind: StallKind { lastCompletionAt == nil ? .noFirstCompletion : .completionsStopped }

    public func verdict(now: UInt64) -> Verdict {
        guard let startedAt else { return .idle }
        if mutation != .ignoresDeviceGoing, flushedSinceStart > 0 || refusedSinceStart > 0 {
            return .deviceGoing(flushed: flushedSinceStart, refusedSchedules: refusedSinceStart)
        }
        let afterFirst = lastCompletionAt != nil
        let base = lastCompletionAt ?? startedAt
        let limit = base &+ bound(afterFirstCompletion: afterFirst)
        if stallReported || now >= limit {
            return .stalled(kind: stallKind, silence: silence(now: now))
        }
        return afterFirst ? .healthy(deadline: limit) : .waitingForFirst(deadline: limit)
    }
}

/// The stall state around the judge: one automatic re-open per operator start or device arrival, the counters the daemon reports, and
/// whether the output is currently stalled. Pure, like the judge. MK Wall's engine and `OutputGuard` both use it.
public struct StallLedger: Sendable {
    public private(set) var stalls = 0
    public private(set) var reopens = 0
    public private(set) var recoveries = 0
    public private(set) var stalled = false
    /// One re-open per operator start or device arrival.
    public private(set) var reopenAvailable = true
    public var mutation: WatchdogMutation

    public init(mutation: WatchdogMutation = .none) { self.mutation = mutation }

    /// The judge found the card silent. Returns whether the app should open the card again. Call `reopenStarted()` when it does.
    public mutating func stallFired() -> Bool {
        stalled = true
        stalls += 1
        return mutation == .retriesEveryStall || (reopenAvailable && mutation != .skipsReopen)
    }

    public mutating func reopenStarted() {
        reopenAvailable = false
        reopens += 1
    }

    /// A completion arrived. True when this ends a stall (the card confirms pictures again).
    public mutating func completionArrived() -> Bool {
        guard stalled else { return false }
        stalled = false
        recoveries += 1
        return true
    }

    /// The operator pressed Start, or the device arrived again: one more automatic re-open is allowed.
    public mutating func rearm() { reopenAvailable = true }

    /// The output left the air: the stalled state ends with it.
    public mutating func offAir() { stalled = false }
}

/// The words every app says about a stalled card (guide rule 3).
public enum OperatorText {
    public static let stalledTitle = "The output card stopped taking pictures"
    public static let stalledStep = "Unplug the UltraStudio and plug it in again. If that does not help, restart the Mac (the Blackmagic driver is stuck)."
}
