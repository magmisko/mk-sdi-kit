import DeckLinkKitCore
import Foundation

// The engine of dlk-probe-pool (v0.2.0): capture through the kit's own mkdl_input_* C API and measure the capture pool. MK Wall (T94,
// 2026-11-22) saw one refused AllocateVideoBuffer per frame with a pool of 12, and an enable that failed with E_OUTOFMEMORY when the old
// enable's buffers were still queued. This probe reads the bridge's counters once per second (allocation requests and refusals, the
// driver's and the owner's peaks, the pool bytes), then re-enables the SAME mode N times with no disable in between (pause, enable, flush,
// start) and records each answer, so the pool size can be chosen from numbers taken on a card.
//
// Over a real card the engine sleeps between the status lines. Over the bridge's detached input (`simulation`) it models the driver's
// look-ahead (mkdl_input_debug_simulate_driver) and does not sleep: DeckLinkKitCheck runs the same engine without a card, so the
// tool's own logic is proven before it meets one. Whether the model is right is what the card measures.
//
// The frame callback runs on the driver's thread. It takes no allocation, no logging and no wait: a fixed ring of the pictures the
// owner holds (it keeps `ownerKeep`, releasing the older ones at once), one os_unfair_lock that only the driver's two callbacks and
// poolChanged take, and nothing else. The status lines are written by the owner thread, once a second.

public enum PoolProbePixel: String, Sendable {
    case yuv2vuy = "2vuy"
    case v210

    var fourCC: UInt32 { self == .yuv2vuy ? 0x3276_7579 : 0x7632_3130 }
}

/// NEGATIVE CONTROLS for the checks only: each one restores a behaviour the review of v0.2.0 found wrong.
public struct PoolProbeMutation: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// The --out file is created and truncated before the card lock is taken.
    public static let outputBeforeLock = PoolProbeMutation(rawValue: 1)
    /// A re-enable cycle runs every step whatever the answers, and counts OK on the enable alone.
    public static let reenableIgnoresFailedSteps = PoolProbeMutation(rawValue: 2)
    /// The number parsers check the lower bound only (inf and 1e100 pass).
    public static let parserLowerBoundOnly = PoolProbeMutation(rawValue: 4)
    /// The owner's timed wait between status lines does not drain the audio queue.
    public static let waitSkipsAudioDrain = PoolProbeMutation(rawValue: 8)
    /// The drain is called and counted, but it peeks and releases nothing (the queue is never emptied).
    public static let drainConsumesNothing = PoolProbeMutation(rawValue: 16)
}

/// The four steps of one re-enable cycle, in order.
public enum PoolProbeStep: String, Sendable, CaseIterable {
    case pause, enable, flush, start
}

/// The numbers of the two probes' command lines. Pure, so DeckLinkKitCheck can run them: a value that is not finite, or too large to be a
/// time or a count, is refused before any card is opened (`1e100` seconds trapped in `Int(...)` after capture had started; `inf` as a
/// replug wait waited for ever).
public enum ProbeNumber {
    nonisolated(unsafe) public static var mutation: PoolProbeMutation = []
    /// Seven days: longer than any run of these tools.
    public static let maximumSeconds = 604_800.0
    public static let maximumCount = 10_000

    /// A time in seconds from `minimum` (inclusive) to `maximumSeconds`; nil for text that is no finite number in that range.
    public static func seconds(_ text: String, atLeast minimum: Double) -> Double? {
        guard let value = Double(text), value >= minimum else { return nil }
        if mutation.contains(.parserLowerBoundOnly) { return value }
        return value.isFinite && value <= maximumSeconds ? value : nil
    }

    /// A time in seconds above 0 and up to `maximumSeconds`.
    public static func positiveSeconds(_ text: String) -> Double? {
        guard let value = Double(text), value > 0 else { return nil }
        if mutation.contains(.parserLowerBoundOnly) { return value }
        return value.isFinite && value <= maximumSeconds ? value : nil
    }

    /// A whole number from 0 to `maximumCount`.
    public static func count(_ text: String) -> Int? {
        guard let value = Int(text), value >= 0 else { return nil }
        if mutation.contains(.parserLowerBoundOnly) { return value }
        return value <= maximumCount ? value : nil
    }
}

/// A modelled driver (no card): it keeps `lookAhead` buffers queued, as the SDK's capture queue does.
public struct PoolProbeSimulation: Sendable {
    public var lookAhead: Int32
    public var framesPerSecond: Int32
    public var width: Int32
    public var height: Int32
    /// One of MKDL_INPUT_MUTATION_*: the NEGATIVE CONTROLS of the checks only.
    public var mutation: Int32
    /// The checks only: this step of every re-enable cycle is answered E_FAIL without calling the bridge.
    public var refuse: PoolProbeStep?
    /// The checks only: the owner waits in real time between the status lines (and drains the audio queue on the way), as on a card.
    public var timedWait: Bool
    /// The checks only (with `timedWait`): the modelled driver delivers this many audio packets (a frame each) before every drain of the
    /// timed wait, so that the drain has blocks to consume.
    public var audioPacketsPerDrain: Int32
    public init(lookAhead: Int32, framesPerSecond: Int32 = 50, width: Int32 = 320, height: Int32 = 180, mutation: Int32 = 0,
                refuse: PoolProbeStep? = nil, timedWait: Bool = false, audioPacketsPerDrain: Int32 = 0) {
        self.audioPacketsPerDrain = audioPacketsPerDrain
        self.refuse = refuse
        self.timedWait = timedWait
        self.lookAhead = lookAhead
        self.framesPerSecond = framesPerSecond
        self.width = width
        self.height = height
        self.mutation = mutation
    }
}

public struct PoolProbeOptions: Sendable {
    public var persistentID: Int64
    public var pixel: PoolProbePixel
    /// The display mode FourCC, e.g. Hp50.
    public var mode: String
    /// 0: the kit's computed default; else mkdl_input_set_pool_size before the first enable.
    public var pool: Int32
    public var seconds: Double
    public var reenableCount: Int
    /// How many pictures the owner keeps before it gives the older ones back (1 or 2).
    public var ownerKeep: Int
    /// The directory of the card locks (`~/Library/Application Support/MK Locks/decklink`); nil: no lock (the simulation).
    public var lockDirectory: URL?
    public var simulation: PoolProbeSimulation?
    /// The JSON lines go to this file instead of `emit`. It is created (and truncated) only after the card lock is held, so a second run
    /// on a busy card leaves the first run's log alone.
    public var outputPath: String?
    /// The checks only: called with every line, after it was written (the point where a check forces a competing run).
    public var lineObserver: (@Sendable (String) -> Void)?

    public init(persistentID: Int64, pixel: PoolProbePixel = .yuv2vuy, mode: String = "Hp50", pool: Int32 = 0, seconds: Double = 300,
                reenableCount: Int = 20, ownerKeep: Int = 1, lockDirectory: URL? = nil, simulation: PoolProbeSimulation? = nil,
                outputPath: String? = nil) {
        self.outputPath = outputPath
        self.persistentID = persistentID
        self.pixel = pixel
        self.mode = mode
        self.pool = pool
        self.seconds = seconds
        self.reenableCount = reenableCount
        self.ownerKeep = ownerKeep
        self.lockDirectory = lockDirectory
        self.simulation = simulation
    }

    public static var defaultLockDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MK Locks/decklink")
    }
}

/// `exitCode`: 0 done and every re-enable cycle succeeded in every step, 2 the options are not usable (before any card is opened), 5 the
/// device is busy (another capture owns it), 6 device missing or refused, 7 other error (the --out file cannot be written), 8 a re-enable
/// cycle failed in a step (see the reenable lines), 9 the card lock is held by another process.
public struct PoolProbeSummary: Sendable, Equatable {
    public var poolCount: Int32 = 0
    public var poolBytes: Int64 = 0
    public var framesDelivered: Int64 = 0
    public var allocationRequests: Int64 = 0
    public var allocationFailures: Int64 = 0
    public var worstSecond = 0
    public var worstSecondFailures: Int64 = 0
    public var reenableOK = 0
    public var reenableFailed = 0
    /// The step that failed first, over all cycles.
    public var reenableFailedStep: PoolProbeStep?
    public var exitCode: Int32 = 0
    /// How often the owner's timed wait drained the audio queue.
    public var audioDrainsInWait = 0
    /// Over the timed waits: audio blocks the modelled driver queued, blocks the drains consumed, blocks dropped because the queue was full.
    public var audioBlocksQueuedInWait: Int64 = 0
    public var audioBlocksDrainedInWait: Int64 = 0
    public var audioBlocksDroppedInWait: Int64 = 0
    public init() {}
}

// MARK: - The owner (driver thread)

/// The pictures the owner holds. Everything it touches is allocated before the first frame.
private final class PoolOwner: @unchecked Sendable {
    var input: OpaquePointer?
    let keep: Int
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let ring: UnsafeMutablePointer<Int32>   // pairs: generation, index
    private var count = 0
    init(keep: Int) {
        self.keep = max(1, min(keep, 2))
        lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        ring = UnsafeMutablePointer<Int32>.allocate(capacity: 8)
        ring.initialize(repeating: 0, count: 8)
    }
    deinit {
        lock.deallocate()
        ring.deallocate()
    }

    func delivered(generation: Int32, index: Int32) {
        os_unfair_lock_lock(lock)
        if count == keep {
            mkdl_input_buffer_release(input, ring[0], ring[1])
            for i in 0..<(count - 1) {
                ring[2 * i] = ring[2 * (i + 1)]
                ring[2 * i + 1] = ring[2 * (i + 1) + 1]
            }
            count -= 1
        }
        ring[2 * count] = generation
        ring[2 * count + 1] = index
        count += 1
        os_unfair_lock_unlock(lock)
    }

    /// The driver found no free buffer: give back what is not in use. The ring never holds more than `keep` pictures (the ones a screen
    /// would still show), so there is nothing older to give back; the call is still honoured by releasing any excess.
    func reclaimExcess() {
        os_unfair_lock_lock(lock)
        while count > keep {
            mkdl_input_buffer_release(input, ring[0], ring[1])
            for i in 0..<(count - 1) {
                ring[2 * i] = ring[2 * (i + 1)]
                ring[2 * i + 1] = ring[2 * (i + 1) + 1]
            }
            count -= 1
        }
        os_unfair_lock_unlock(lock)
    }

    func poolChanged() {
        os_unfair_lock_lock(lock)
        count = 0
        os_unfair_lock_unlock(lock)
    }
}

private let poolFrame: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<mkdl_input_frame_info>?) -> Void = { context, info in
    guard let context, let info, info.pointee.poolIndex >= 0 else { return }
    Unmanaged<PoolOwner>.fromOpaque(context).takeUnretainedValue().delivered(generation: info.pointee.generation, index: info.pointee.poolIndex)
}
private let poolReclaim: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
    guard let context else { return }
    Unmanaged<PoolOwner>.fromOpaque(context).takeUnretainedValue().reclaimExcess()
}
private let poolPoolChanged: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
    guard let context else { return }
    Unmanaged<PoolOwner>.fromOpaque(context).takeUnretainedValue().poolChanged()
}

// MARK: - The card lock

/// `~/Library/Application Support/MK Locks/decklink/<persistentID decimal>.lock`, held with flock for the whole run.
private final class CardLock {
    private var descriptor: Int32 = -1
    /// nil: acquired. Otherwise the file's content (who holds it), possibly empty.
    var heldBy: String?

    init(directory: URL, persistentID: Int64) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("\(persistentID).lock").path
        let fd = open(path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else {
            heldBy = "cannot open \(path): errno \(errno)"
            return
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            var buffer = [UInt8](repeating: 0, count: 256)
            let n = pread(fd, &buffer, buffer.count, 0)
            heldBy = n > 0 ? String(decoding: buffer.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            close(fd)
            return
        }
        descriptor = fd
        ftruncate(fd, 0)
        let text = "dlk-probe-pool (pid \(getpid()))"
        _ = text.withCString { pwrite(fd, $0, strlen($0), 0) }
    }

    func release() {
        guard descriptor >= 0 else { return }
        ftruncate(descriptor, 0)
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}

// MARK: - The engine

public final class PoolProbe {
    nonisolated(unsafe) public static var mutation: PoolProbeMutation = []
    /// The owner thread drains the audio queue at least this often (seconds). The input's audio queue holds 24 blocks; at 60p one block
    /// comes per frame, so a drain once per second dropped about 26 blocks a second on a healthy input.
    public static let audioDrainInterval = 0.05

    private var sink: FileHandle?
    private let options: PoolProbeOptions
    private let emit: (String) -> Void
    private var summary = PoolProbeSummary()
    private var second = 0
    private var audioPacketsFed: Int64 = 0
    private var previous = mkdl_input_counters()
    private var startTime = Date()
    private let simulated: Bool

    /// `emit` gets one JSON object per call (no newline).
    public init(options: PoolProbeOptions, emit: @escaping (String) -> Void) {
        self.options = options
        self.emit = emit
        simulated = options.simulation != nil
    }

    private func hex(_ hr: Int32) -> String { String(format: "0x%08X", UInt32(bitPattern: hr)) }

    private func line(_ event: String, _ fields: [String: Any]) {
        var all = fields
        all["event"] = event
        let data = (try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        if let sink { sink.write(Data((text + "\n").utf8)) } else { emit(text) }
        options.lineObserver?(text)
    }

    /// Creates the --out file (truncating it). Only after the card lock is held.
    private func openSink() -> Bool {
        guard let path = options.outputPath else { return true }
        guard FileManager.default.createFile(atPath: path, contents: nil), let handle = FileHandle(forWritingAtPath: path) else {
            line("output-failed", ["path": path])
            summary.exitCode = 7
            return false
        }
        sink = handle
        return true
    }

    private func counters(_ input: OpaquePointer?) -> mkdl_input_counters {
        var value = mkdl_input_counters()
        mkdl_input_counters_get(input, &value)
        return value
    }

    private func counterFields(_ c: mkdl_input_counters) -> [String: Any] {
        [
            "framesDelivered": c.framesDelivered, "framesNoSignal": c.framesNoSignal, "foreignFrames": c.foreignFrames,
            "allocationFailures": c.allocationFailures, "allocationRequests": c.allocationRequests,
            "audioBlocksQueued": c.audioBlocksQueued, "audioBlocksDropped": c.audioBlocksDropped,
            "poolGeneration": c.poolGeneration, "poolCount": c.poolCount, "poolBytes": c.poolBytes,
            "audioChannels": c.audioChannels, "audioEnabled": c.audioEnabled,
            "driverHeldPeak": c.driverHeldPeak, "ownerHeldPeak": c.ownerHeldPeak, "reenableRefusals": c.reenableRefusals,
        ]
    }

    /// One status line: every counter, and what changed since the last one.
    private func status(_ input: OpaquePointer?, simulatedRefusals: Int32? = nil) {
        let c = counters(input)
        second += 1
        var fields = counterFields(c)
        fields["t"] = second
        let failures = c.allocationFailures - previous.allocationFailures
        fields["framesDeliveredDelta"] = c.framesDelivered - previous.framesDelivered
        fields["allocationFailuresDelta"] = failures
        fields["allocationRequestsDelta"] = c.allocationRequests - previous.allocationRequests
        if let simulatedRefusals { fields["simulatedRefusals"] = simulatedRefusals }
        line("status", fields)
        if failures > summary.worstSecondFailures {
            summary.worstSecondFailures = failures
            summary.worstSecond = second
        }
        previous = c
    }

    private func drainAudio(_ input: OpaquePointer?, inWait: Bool = false) {
        if inWait { summary.audioDrainsInWait += 1 }
        if PoolProbe.mutation.contains(.drainConsumesNothing) { return }
        var block = mkdl_input_audio_block()
        while mkdl_input_audio_peek(input, &block) == 1 {
            mkdl_input_audio_release(input)
            if inWait { summary.audioBlocksDrainedInWait += 1 }
        }
    }

    /// The modelled driver's audio packets for one drain period (the checks only), counted by the bridge's own counters.
    private func feedAudio(_ input: OpaquePointer?) {
        guard let packets = options.simulation?.audioPacketsPerDrain, packets > 0 else { return }
        let before = counters(input)
        for _ in 0..<packets {
            audioPacketsFed += 1
            _ = mkdl_input_debug_simulate_frame(input, 0, 0, audioPacketsFed, -1, 480, 0, audioPacketsFed * 960)
        }
        let after = counters(input)
        summary.audioBlocksQueuedInWait += after.audioBlocksQueued - before.audioBlocksQueued
        summary.audioBlocksDroppedInWait += after.audioBlocksDropped - before.audioBlocksDropped
    }

    /// The owner thread's wait until the next whole second of the run (a real card), or nothing (the model). It drains the audio queue
    /// every `audioDrainInterval` on the way.
    private func wait(untilSecond n: Int, input: OpaquePointer?) {
        guard !simulated || options.simulation?.timedWait == true else { return }
        let deadline = startTime.addingTimeInterval(Double(n))
        while true {
            let interval = deadline.timeIntervalSinceNow
            if interval <= 0 { break }
            Thread.sleep(forTimeInterval: min(interval, PoolProbe.audioDrainInterval))
            feedAudio(input)
            if !PoolProbe.mutation.contains(.waitSkipsAudioDrain) { drainAudio(input, inWait: true) }
        }
    }

    private func perform(_ step: PoolProbeStep, _ input: OpaquePointer?, mode: UInt32) -> Int32 {
        if options.simulation?.refuse == step { return Int32(bitPattern: 0x8000_4005) }
        switch step {
        case .pause: return mkdl_input_pause(input)
        case .enable: return mkdl_input_enable(input, mode, options.pixel.fourCC, 0, 2)
        case .flush: return mkdl_input_flush(input)
        case .start: return mkdl_input_start(input)
        }
    }

    public func run() -> PoolProbeSummary {
        defer {
            try? sink?.close()
            sink = nil
        }
        // A time or a count that cannot be run is refused before any card or file is touched.
        guard options.seconds.isFinite, options.seconds >= 1, options.seconds <= ProbeNumber.maximumSeconds,
              options.reenableCount >= 0, options.reenableCount <= ProbeNumber.maximumCount else {
            line("bad-options", ["seconds": options.seconds.isFinite ? options.seconds : -1, "reenableCount": options.reenableCount,
                                 "note": "seconds must be 1 to \(Int(ProbeNumber.maximumSeconds)), the re-enable count 0 to \(ProbeNumber.maximumCount)"])
            summary.exitCode = 2
            return summary
        }
        if PoolProbe.mutation.contains(.outputBeforeLock), !openSink() { return summary }
        var lock: CardLock?
        if let directory = options.lockDirectory {
            let taken = CardLock(directory: directory, persistentID: options.persistentID)
            if let holder = taken.heldBy {
                line("card-locked", ["persistentID": options.persistentID, "heldBy": holder.isEmpty ? "(nobody wrote its name)" : holder,
                                     "lockFile": directory.appendingPathComponent("\(options.persistentID).lock").path])
                summary.exitCode = 9
                return summary
            }
            lock = taken
        }
        defer { lock?.release() }
        if sink == nil, !openSink() { return summary }

        var made: OpaquePointer?
        var hr: Int32
        if let simulation = options.simulation {
            hr = mkdl_input_open_detached(&made)
            if hr == 0, let made {
                mkdl_input_debug_set_mode(made, simulation.width, simulation.height, 1, Int64(simulation.framesPerSecond), 0x7072_6F67)
                if simulation.mutation != 0 { mkdl_input_set_mutation(made, simulation.mutation) }
            }
        } else {
            hr = mkdl_input_open(options.persistentID, &made)
        }
        guard hr == 0, let input = made else {
            line("open-failed", ["persistentID": options.persistentID, "hresult": hex(hr)])
            summary.exitCode = 6
            return summary
        }
        defer { mkdl_input_close(input) }

        if !simulated {
            let busy = mkdl_input_busy(input)
            if busy > 0, busy & 1 != 0 {
                line("device-busy", ["persistentID": options.persistentID, "busy": busy])
                summary.exitCode = 5
                return summary
            }
        }

        let owner = PoolOwner(keep: options.ownerKeep)
        owner.input = input
        var callbacks = mkdl_input_callbacks(context: Unmanaged.passUnretained(owner).toOpaque(), frame: poolFrame, formatChanged: nil,
                                             reclaim: poolReclaim, poolChanged: poolPoolChanged)
        mkdl_input_set_callbacks(input, &callbacks)
        if options.pool > 0 { mkdl_input_set_pool_size(input, options.pool) }

        let modeBytes = Array(options.mode.utf8)
        let mode = modeBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        hr = mkdl_input_enable(input, mode, options.pixel.fourCC, 0, 2)
        guard hr == 0 else {
            line("enable-failed", ["hresult": hex(hr), "mode": options.mode, "pixel": options.pixel.rawValue, "persistentID": options.persistentID])
            summary.exitCode = 6
            return summary
        }
        hr = mkdl_input_start(input)
        guard hr == 0 else {
            line("start-failed", ["hresult": hex(hr)])
            mkdl_input_disable(input)
            summary.exitCode = 6
            return summary
        }
        defer { mkdl_input_disable(input) }

        let first = counters(input)
        line("start", ["persistentID": options.persistentID, "pixel": options.pixel.rawValue, "mode": options.mode,
                       "pool": options.pool, "seconds": options.seconds, "reenableCount": options.reenableCount,
                       "ownerKeep": owner.keep, "simulated": simulated, "pid": getpid(),
                       "poolCount": first.poolCount, "poolBytes": first.poolBytes])
        previous = first
        startTime = Date()

        // Phase 1: capture; one status line per second.
        let total = max(1, Int(options.seconds.rounded()))
        for n in 1...total {
            var refused: Int32?
            if let simulation = options.simulation {
                refused = mkdl_input_debug_simulate_driver(input, simulation.lookAhead, simulation.framesPerSecond)
            }
            wait(untilSecond: n, input: input)
            drainAudio(input)
            status(input, simulatedRefusals: refused)
        }

        // Phase 2: the re-enable of MK Wall's finding 64. The same mode, no disable in between: the old enable's buffers are still queued.
        if let simulation = options.simulation { mkdl_input_debug_set_enable_allocations(input, simulation.lookAhead) }
        for i in 1...max(1, options.reenableCount) where options.reenableCount > 0 {
            let before = counters(input).reenableRefusals
            // Stops at the first step that failed: a flush or a start after a failed enable says nothing about the pool.
            var answers: [PoolProbeStep: Int32] = [:]
            var failed: PoolProbeStep?
            for step in PoolProbeStep.allCases {
                let answer = perform(step, input, mode: mode)
                answers[step] = answer
                if answer != 0, failed == nil {
                    failed = step
                    if !PoolProbe.mutation.contains(.reenableIgnoresFailedSteps) { break }
                }
            }
            let after = counters(input)
            func shown(_ step: PoolProbeStep) -> String { answers[step].map(hex) ?? "notRun" }
            let succeeded = PoolProbe.mutation.contains(.reenableIgnoresFailedSteps) ? answers[.enable] == 0 : failed == nil
            line("reenable", ["n": i, "pauseHresult": shown(.pause), "enableHresult": shown(.enable), "flushHresult": shown(.flush),
                              "startHresult": shown(.start), "failedStep": failed?.rawValue ?? "none", "ok": succeeded,
                              "reenableRefusals": after.reenableRefusals,
                              "refusedThisTime": after.reenableRefusals - before, "poolGeneration": after.poolGeneration,
                              "poolCount": after.poolCount, "poolBytes": after.poolBytes])
            if succeeded { summary.reenableOK += 1 } else { summary.reenableFailed += 1 }
            if let failed, summary.reenableFailedStep == nil { summary.reenableFailedStep = failed }
            wait(untilSecond: total + i, input: input)
            drainAudio(input)
            status(input)
        }

        let last = counters(input)
        summary.poolCount = last.poolCount
        summary.poolBytes = last.poolBytes
        summary.framesDelivered = last.framesDelivered
        summary.allocationRequests = last.allocationRequests
        summary.allocationFailures = last.allocationFailures
        summary.exitCode = summary.reenableFailed > 0 ? 8 : 0
        var fields = counterFields(last)
        fields["seconds"] = second
        fields["worstSecond"] = summary.worstSecond
        fields["worstSecondAllocationFailures"] = summary.worstSecondFailures
        fields["reenableOK"] = summary.reenableOK
        fields["reenableFailed"] = summary.reenableFailed
        fields["reenableFailedStep"] = summary.reenableFailedStep?.rawValue ?? "none"
        fields["exitCode"] = summary.exitCode
        line("summary", fields)
        return summary
    }
}
