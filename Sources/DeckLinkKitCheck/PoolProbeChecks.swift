import DeckLinkKitCore
import DeckLinkKitProbes
import Foundation

// v0.2.0, after the review: dlk-probe-pool's and dlk-probe-keyer's command-line numbers, the --out file against the card lock, and the
// re-enable cycle that stops at its first failed step. Everything runs over the detached input and the pure parsers: no card is opened.

private let hrFail = "0x80004005"

private func temporaryDirectory(_ tag: String) -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dlk-pool-check-\(tag)-\(getpid())")
    try? FileManager.default.removeItem(at: directory)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func parse(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

// MARK: - Finding 6: numbers that cannot be run

/// The values the review named, and their neighbours. A refused value is no number, not finite, or out of range.
private func parserOutcome() -> Outcome {
    var outcome = Outcome()
    for text in ["1e100", "inf", "-inf", "+inf", "infinity", "nan", "0", "0.5", "-3", "604801", ""] {
        outcome.expect(ProbeNumber.seconds(text, atLeast: 1) == nil, "--seconds accepted \"\(text)\"")
    }
    for text in ["1", "300", "2.5", "604800"] {
        outcome.expect(ProbeNumber.seconds(text, atLeast: 1) != nil, "--seconds refused \"\(text)\"")
    }
    for text in ["1e100", "inf", "-inf", "nan", "0", "-1", "604801", ""] {
        outcome.expect(ProbeNumber.positiveSeconds(text) == nil, "a positive time accepted \"\(text)\"")
    }
    for text in ["0.001", "5", "60", "604800"] {
        outcome.expect(ProbeNumber.positiveSeconds(text) != nil, "a positive time refused \"\(text)\"")
    }
    for text in ["-1", "10001", "9223372036854775807", "1.5", "inf", ""] {
        outcome.expect(ProbeNumber.count(text) == nil, "--reenable-count accepted \"\(text)\"")
    }
    for text in ["0", "20", "10000"] {
        outcome.expect(ProbeNumber.count(text) != nil, "--reenable-count refused \"\(text)\"")
    }
    return outcome
}

/// The engine itself refuses an unusable time or count before it opens a card or a file (`Int(1e100.rounded())` trapped).
private func engineRefusesOutcome() -> Outcome {
    var outcome = Outcome()
    for (seconds, count) in [(Double.infinity, 3), (1e100, 3), (Double.nan, 3), (5, ProbeNumber.maximumCount + 1), (5, -1)] {
        var lines: [String] = []
        let options = PoolProbeOptions(persistentID: 0x1234, seconds: seconds, reenableCount: count,
                                       simulation: PoolProbeSimulation(lookAhead: 11))
        let summary = PoolProbe(options: options) { lines.append($0) }.run()
        outcome.expect(summary.exitCode == 2, "seconds \(seconds), count \(count): exit \(summary.exitCode), not 2")
        outcome.expect(!lines.contains { ($0.contains("\"event\":\"start\"")) }, "seconds \(seconds): the run started")
    }
    return outcome
}

/// The tools' main.swift files use the parsers: a bad value is refused as wrong usage (exit 2) while the command line is read, before
/// MK Studio is looked for and before any device is named or opened. These runs cannot reach a card. `message` is the parser's own usage
/// line (standard error): exit 2 alone is not proof, because the engine's later refusal (or a missing second option) also exits 2.
private func toolOutcome(_ tool: String, _ arguments: [String], message: String) -> Outcome {
    var outcome = Outcome()
    guard let exe = Bundle.main.executableURL else { return Outcome(problems: ["no executable URL"]) }
    let url = exe.deletingLastPathComponent().appendingPathComponent(tool)
    guard FileManager.default.isExecutableFile(atPath: url.path) else { return Outcome(problems: ["\(tool) is not built next to the check runner"]) }
    let process = Process()
    process.executableURL = url
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    let errors = Pipe()
    process.standardError = errors
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    do { try process.run() } catch { return Outcome(problems: ["cannot run \(tool): \(error)"]) }
    // Standard error is read WHILE the tool runs (2026-11-29): read only after the exit, a usage text larger than the pipe's buffer
    // blocked the tool in write() and every run "did not end within 10 s" (seen on a Mac with small pipe buffers).
    var errorData = Data()
    let drained = DispatchSemaphore(value: 0)
    let reader = Thread {
        errorData = errors.fileHandleForReading.readDataToEndOfFile()
        drained.signal()
    }
    reader.start()
    if finished.wait(timeout: .now() + 10) == .timedOut {
        process.terminate()
        return Outcome(problems: ["\(tool) \(arguments.joined(separator: " ")) did not end within 10 s"])
    }
    if drained.wait(timeout: .now() + 5) == .timedOut {
        return Outcome(problems: ["\(tool) \(arguments.joined(separator: " ")): standard error did not reach its end within 5 s of the exit"])
    }
    outcome.expect(process.terminationStatus == 2, "\(tool) \(arguments.joined(separator: " ")): exit \(process.terminationStatus), not 2")
    let text = String(decoding: errorData, as: UTF8.self)
    outcome.expect(text.hasPrefix("\(tool): \(message)"), "\(tool) \(arguments.joined(separator: " ")): the parser's own message \"\(message)\" is missing, standard error starts \"\(text.prefix(80))\"")
    return outcome
}

// MARK: - Finding 5: the --out file and the card lock

/// Holds the lock of card 0x1234 in `directory` from this process (a second descriptor: flock locks belong to the open file).
private func holdLock(_ directory: URL) -> Int32 {
    let path = directory.appendingPathComponent("\(Int64(0x1234)).lock").path
    let descriptor = open(path, O_RDWR | O_CREAT, 0o644)
    guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return -1 }
    _ = "first run (pid 7)".withCString { pwrite(descriptor, $0, strlen($0), 0) }
    return descriptor
}

private func lockedRun(_ directory: URL, out: String, lines: inout [String]) -> PoolProbeSummary {
    var collected: [String] = []
    let options = PoolProbeOptions(persistentID: 0x1234, seconds: 2, reenableCount: 2, lockDirectory: directory,
                                   simulation: PoolProbeSimulation(lookAhead: 11), outputPath: out)
    let summary = PoolProbe(options: options) { collected.append($0) }.run()
    lines = collected
    return summary
}

/// A second run on a busy card: exit 9, and the first run's log in the same --out file is as it was, byte for byte.
private func busyCardKeepsLogOutcome() -> Outcome {
    var outcome = Outcome()
    let directory = temporaryDirectory("busy")
    defer { try? FileManager.default.removeItem(at: directory) }
    let out = directory.appendingPathComponent("log.jsonl").path
    let first = Data("{\"event\":\"start\",\"run\":\"the first run\"}\n{\"event\":\"status\",\"t\":1}\n".utf8)
    FileManager.default.createFile(atPath: out, contents: first)
    let holder = holdLock(directory)
    guard holder >= 0 else { return Outcome(problems: ["could not take the lock for the check"]) }
    defer { flock(holder, LOCK_UN); close(holder) }
    var lines: [String] = []
    let second = lockedRun(directory, out: out, lines: &lines)
    outcome.expect(second.exitCode == 9, "the second run on a busy card exited \(second.exitCode), not 9")
    outcome.expect((try? Data(contentsOf: URL(fileURLWithPath: out))) == first, "the first run's log was changed by the second run")
    outcome.expect(lines.contains { $0.contains("\"event\":\"card-locked\"") }, "the busy card was not reported: \(lines)")
    return outcome
}

/// A competing acquisition during a SUCCESSFUL run: the first run holds the lock and writes its log; the second one (started from inside
/// the first run, at its start line) finds the card busy, exits 9 and leaves the file alone; the first run goes on and ends 0 with its
/// summary as the last line of the file, and the lock is free afterwards.
private func competingDuringRunOutcome() -> Outcome {
    var outcome = Outcome()
    let directory = temporaryDirectory("compete")
    defer { try? FileManager.default.removeItem(at: directory) }
    let out = directory.appendingPathComponent("log.jsonl").path
    final class Box: @unchecked Sendable {
        var secondExit: Int32 = -1
        var fileBefore: Data?
        var fileAfter: Data?
        var fired = false
    }
    let box = Box()
    var options = PoolProbeOptions(persistentID: 0x1234, seconds: 3, reenableCount: 2, lockDirectory: directory,
                                   simulation: PoolProbeSimulation(lookAhead: 11), outputPath: out)
    options.lineObserver = { text in
        guard !box.fired, text.contains("\"event\":\"start\"") else { return }
        box.fired = true
        box.fileBefore = try? Data(contentsOf: URL(fileURLWithPath: out))
        var ignored: [String] = []
        box.secondExit = lockedRun(directory, out: out, lines: &ignored).exitCode
        box.fileAfter = try? Data(contentsOf: URL(fileURLWithPath: out))
    }
    let summary = PoolProbe(options: options) { _ in }.run()
    outcome.expect(box.fired, "the competing run was never started")
    outcome.expect(box.secondExit == 9, "the competing run exited \(box.secondExit), not 9")
    outcome.expect(box.fileBefore?.isEmpty == false, "the first run's log was empty when the competing run started")
    outcome.expect(box.fileBefore == box.fileAfter, "the competing run changed the first run's log")
    outcome.expect(summary.exitCode == 0, "the first run exited \(summary.exitCode)")
    let text = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
    let rows = text.split(separator: "\n").compactMap { parse(String($0)) }
    outcome.expect((rows.first?["event"] as? String) == "start", "the log does not begin with the first run's start line")
    outcome.expect((rows.last?["event"] as? String) == "summary", "the log does not end with the first run's summary")
    outcome.expect(rows.filter { ($0["event"] as? String) == "start" }.count == 1, "the log holds more than one start line")
    // After the run the lock is free again.
    let probeFD = open(directory.appendingPathComponent("\(Int64(0x1234)).lock").path, O_RDWR)
    outcome.expect(probeFD >= 0 && flock(probeFD, LOCK_EX | LOCK_NB) == 0, "the lock was still held after the run")
    if probeFD >= 0 { flock(probeFD, LOCK_UN); close(probeFD) }
    return outcome
}

// MARK: - Finding 10: the re-enable cycle stops at its first failed step

private struct CycleRun {
    var summary = PoolProbeSummary()
    var cycles: [[String: Any]] = []
}

private func cycleRun(refuse: PoolProbeStep?, mutation: Int32 = 0, lookAhead: Int32 = 11, pool: Int32 = 0) -> CycleRun {
    var run = CycleRun()
    var texts: [String] = []
    let options = PoolProbeOptions(persistentID: 0x1234, pool: pool, seconds: 2, reenableCount: 3,
                                   simulation: PoolProbeSimulation(lookAhead: lookAhead, mutation: mutation, refuse: refuse))
    run.summary = PoolProbe(options: options) { texts.append($0) }.run()
    run.cycles = texts.compactMap(parse).filter { ($0["event"] as? String) == "reenable" }
    return run
}

/// An injected refusal at `step` (E_FAIL, in place of the bridge's answer): every cycle stops there, the later steps are not run, no
/// cycle counts as OK, and the exit code is 8.
private func refusalOutcome(_ step: PoolProbeStep, mutation: PoolProbeMutation = []) -> Outcome {
    var outcome = Outcome()
    PoolProbe.mutation = mutation
    defer { PoolProbe.mutation = [] }
    let run = cycleRun(refuse: step)
    outcome.expect(run.cycles.count == 3, "\(run.cycles.count) reenable lines, not 3")
    let order = PoolProbeStep.allCases
    for cycle in run.cycles {
        outcome.expect((cycle["failedStep"] as? String) == step.rawValue, "failedStep \(cycle["failedStep"] ?? "?"), not \(step.rawValue)")
        for later in order.drop(while: { $0 != step }).dropFirst() {
            outcome.expect((cycle["\(later.rawValue)Hresult"] as? String) == "notRun", "\(later.rawValue) ran after the failed \(step.rawValue)")
        }
        for earlier in order.prefix(while: { $0 != step }) {
            outcome.expect((cycle["\(earlier.rawValue)Hresult"] as? String) == "0x00000000", "\(earlier.rawValue) before the failed step did not answer S_OK")
        }
        outcome.expect((cycle["\(step.rawValue)Hresult"] as? String) == hrFail, "the failed step's answer is not recorded")
        outcome.expect((cycle["ok"] as? Bool) == false, "the cycle with a failed \(step.rawValue) is marked ok")
    }
    outcome.expect(run.summary.reenableOK == 0, "\(run.summary.reenableOK) cycles counted OK with a failed \(step.rawValue)")
    outcome.expect(run.summary.reenableFailed == 3, "\(run.summary.reenableFailed) cycles counted failed, not 3")
    outcome.expect(run.summary.reenableFailedStep == step, "the summary names \(String(describing: run.summary.reenableFailedStep))")
    outcome.expect(run.summary.exitCode == 8, "exit \(run.summary.exitCode) after a refused \(step.rawValue), not 8")
    return outcome
}

/// The bridge's own refusal of the enable (the old pool still queued, mutation 5): the cycle stops there, flush and start are not run.
private func bridgeRefusedEnableOutcome() -> Outcome {
    var outcome = Outcome()
    let run = cycleRun(refuse: nil, mutation: 5, lookAhead: 11, pool: 16)   // MKDL_INPUT_MUTATION_REENABLE_KEEPS_POOL
    let refused = run.cycles.filter { ($0["failedStep"] as? String) == "enable" }
    outcome.expect(!refused.isEmpty, "the bridge refused no enable (\(run.cycles.map { $0["failedStep"] ?? "?" }))")
    for cycle in refused {
        outcome.expect((cycle["flushHresult"] as? String) == "notRun" && (cycle["startHresult"] as? String) == "notRun",
                       "flush or start ran after the bridge refused the enable")
        outcome.expect((cycle["enableHresult"] as? String) == "0x80000002", "the refusal is \(cycle["enableHresult"] ?? "?"), not E_OUTOFMEMORY")
    }
    outcome.expect(run.summary.reenableFailed == refused.count && run.summary.exitCode == 8, "exit \(run.summary.exitCode), failed \(run.summary.reenableFailed)")
    return outcome
}

// MARK: - Minor: the audio queue is drained often enough

/// The input's audio queue holds 24 blocks, one per frame at the usual rates. The owner drains it every `audioDrainInterval`: at 60p the
/// queue must not be able to fill (24 blocks = 0.4 s) between two drains, with margin. The interval is a constant; what matters is that
/// the owner's timed wait uses it: the engine runs its real-time wait for one second over the detached input and the drains made inside
/// that wait are counted (a wait without `drainAudio` counts none).
private func audioDrainOutcome() -> Outcome {
    var outcome = Outcome()
    let interval = PoolProbe.audioDrainInterval
    outcome.expect(interval > 0, "no drain interval")
    outcome.expect(interval * 60 <= 24.0 / 2, "a drain every \(interval) s lets 60p put \(interval * 60) blocks in a queue of 24 (less than half full is the rule)")
    outcome.expect(interval * 120 <= 24.0, "a drain every \(interval) s overflows the queue at 120p")
    let options = PoolProbeOptions(persistentID: 0x1234, seconds: 1, reenableCount: 0,
                                   simulation: PoolProbeSimulation(lookAhead: 11, timedWait: true, audioPacketsPerDrain: 2))
    let began = Date()
    let summary = PoolProbe(options: options) { _ in }.run()
    let took = Date().timeIntervalSince(began)
    outcome.expect(took >= 0.9, "the timed wait took \(took) s: the run did not wait in real time")
    // One second at a drain every 0.05 s is 20, but at the lowest priority on a busy Mac a sleep can stretch several times over, so
    // the count is not the proof (7 failed once at 5 drains in 1.2 s). The cadence is proven by the interval rule above (the wait never
    // sleeps longer than the interval before it drains) and by the blocks below (none dropped, every one consumed); here only that the
    // drain runs inside the wait, more than once.
    outcome.expect(summary.audioDrainsInWait >= 2, "the timed wait drained the audio queue \(summary.audioDrainsInWait) times in \(took) s")
    outcome.expect(summary.audioDrainsInWait <= 21, "\(summary.audioDrainsInWait) drains in the timed wait: more than the interval allows")
    // The drain itself: the modelled driver queues 2 blocks before every drain (about 40 a second into a queue of 24); two wakes (4 blocks) are enough to judge, a slow Mac may manage no more.
    outcome.expect(summary.audioBlocksQueuedInWait >= 4, "the modelled driver queued \(summary.audioBlocksQueuedInWait) audio blocks: nothing to drain")
    outcome.expect(summary.audioBlocksDrainedInWait == summary.audioBlocksQueuedInWait,
                   "the timed wait consumed \(summary.audioBlocksDrainedInWait) of \(summary.audioBlocksQueuedInWait) queued audio blocks")
    outcome.expect(summary.audioBlocksDroppedInWait == 0, "\(summary.audioBlocksDroppedInWait) audio blocks were dropped: the queue overflowed")
    return outcome
}

func runPoolProbeChecks() {
    section("dlk-probe-pool / dlk-probe-keyer: numbers, the --out file against the card lock, the re-enable cycle")

    var good = parserOutcome()
    check("the number parsers refuse inf, nan, 1e100, negatives and out-of-range values and accept the usual ones", good.ok, detail: good.reason)
    ProbeNumber.mutation = .parserLowerBoundOnly
    var bad = parserOutcome()
    ProbeNumber.mutation = []
    negativeControl("parsers that check the lower bound only (inf and 1e100 pass)", caught: !bad.ok, reason: bad.reason)
    good = engineRefusesOutcome()
    check("the engine refuses a non-finite or huge time and an unusable count before it starts (no trap after capture began)", good.ok, detail: good.reason)
    good = toolOutcome("dlk-probe-pool", ["--seconds", "1e100"], message: "--seconds needs a finite number")
    check("dlk-probe-pool --seconds 1e100 is a usage error", good.ok, detail: good.reason)
    good = toolOutcome("dlk-probe-pool", ["--seconds", "inf"], message: "--seconds needs a finite number")
    check("dlk-probe-pool --seconds inf is a usage error", good.ok, detail: good.reason)
    good = toolOutcome("dlk-probe-pool", ["--reenable-count", "99999999999"],
                       message: "--reenable-count needs a whole number")
    check("dlk-probe-pool --reenable-count 99999999999 is a usage error", good.ok, detail: good.reason)
    good = toolOutcome("dlk-probe-keyer", ["--replug-wait", "inf"], message: "--replug-wait needs a finite number")
    check("dlk-probe-keyer --replug-wait inf is a usage error", good.ok, detail: good.reason)
    good = toolOutcome("dlk-probe-keyer", ["--seconds", "1e100"], message: "--seconds needs a finite number")
    check("dlk-probe-keyer --seconds 1e100 is a usage error", good.ok, detail: good.reason)

    // The older tools (no ProbeNumber: the parsing is repeated in their main.swift). capture without --out would exit 2 later for another
    // reason: the message is what proves the parser refused the number.
    for tool in ["dlk-probe-output", "dlk-probe-capture"] {
        for value in ["inf", "nan", "1e100", "-inf", "0", "604801"] {
            good = toolOutcome(tool, ["--seconds", value], message: "--seconds needs a finite number")
            check("\(tool) --seconds \(value) is refused by the parser (exit 2 and its own message)", good.ok, detail: good.reason)
        }
    }
    // The control for the assertion itself: exit 2 from another cause (capture without --out) must not pass for the parser's refusal.
    bad = toolOutcome("dlk-probe-capture", ["--seconds", "5"], message: "--seconds needs a finite number")
    // Credit only when the tool really ran, exited 2 and said the --device message: a launch failure or a timeout is "not exercised".
    negativeControl("a tool that exits 2 for another reason (no --device) is not taken for a parser that refused the number",
                    caught: bad.problems.count == 1 && bad.problems[0].contains("the parser's own message")
                        && bad.problems[0].contains("starts \"dlk-probe-capture: --device is required"), reason: bad.reason)

    good = busyCardKeepsLogOutcome()
    check("a second run on a busy card exits 9 and leaves the first run's --out log byte for byte", good.ok, detail: good.reason)
    PoolProbe.mutation = .outputBeforeLock
    bad = Outcome()
    bad = busyCardKeepsLogOutcome()
    PoolProbe.mutation = []
    negativeControl("an --out file that is created before the card lock is taken", caught: !bad.ok, reason: bad.reason)
    good = competingDuringRunOutcome()
    check("a competing run started during a successful run exits 9, the running probe's log is untouched and its lock is free afterwards",
          good.ok, detail: good.reason)
    PoolProbe.mutation = .outputBeforeLock
    bad = competingDuringRunOutcome()
    PoolProbe.mutation = []
    negativeControl("a competing run that truncates the --out file of the running probe", caught: !bad.ok, reason: bad.reason)

    for step in PoolProbeStep.allCases {
        good = refusalOutcome(step)
        check("a refused \(step.rawValue) stops the re-enable cycle there, counts no OK cycle and exits 8", good.ok, detail: good.reason)
    }
    good = bridgeRefusedEnableOutcome()
    check("the bridge's own E_OUTOFMEMORY at the enable stops the cycle: no flush, no start", good.ok, detail: good.reason)
    bad = refusalOutcome(.start, mutation: .reenableIgnoresFailedSteps)
    negativeControl("a cycle that counts OK on the enable alone (a refused start still counts, exit 0)", caught: !bad.ok, reason: bad.reason)
    bad = refusalOutcome(.pause, mutation: .reenableIgnoresFailedSteps)
    negativeControl("a cycle that enables, flushes and starts after a refused pause", caught: !bad.ok, reason: bad.reason)

    good = audioDrainOutcome()
    check("the owner's timed wait drains the audio queue often enough that a healthy 60p input cannot fill its 24 blocks", good.ok, detail: good.reason)
    PoolProbe.mutation = .waitSkipsAudioDrain
    bad = audioDrainOutcome()
    PoolProbe.mutation = []
    negativeControl("a timed wait that does not call drainAudio (the constant is unchanged)", caught: !bad.ok, reason: bad.reason)
    PoolProbe.mutation = .drainConsumesNothing
    bad = audioDrainOutcome()
    PoolProbe.mutation = []
    negativeControl("a drain that is called and counted but peeks and releases nothing (blocks stay, the queue overflows)",
                    caught: !bad.ok && bad.problems.contains { $0.contains("consumed") || $0.contains("dropped") }, reason: bad.reason)
}
