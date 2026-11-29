import DeckLinkKit
import DeckLinkKitTesting
import Foundation

// The pure judge (CompletionWatchdog) and the stall ledger: docs/SDI-GUIDE.md rules 1, 2, 4 and 5 on a manual clock. No threads.

private let ticksPerSecond = 1_000_000_000.0
private func ticks(_ ms: Double) -> UInt64 { UInt64(ms * 1_000_000) }

/// 50p: 20 ms frames, preroll 3.
private func judge50p(_ mutation: WatchdogMutation = .none) -> CompletionWatchdog {
    CompletionWatchdog(framePeriodTicks: ticks(20), ticksPerSecond: ticksPerSecond, prerollFrames: 3, mutation: mutation)
}

private func noCompletionsOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    var judge = judge50p(mutation)
    outcome.expect(judge.verdict(now: 5) == .idle && judge.deadline == nil, "off air the verdict is not .idle with no deadline")
    judge.started(at: 1_000)
    // preroll 3 + 10 = 13 periods = 260 ms, clamped up to the 300 ms floor
    guard case .waitingForFirst(let deadline) = judge.verdict(now: 1_000 + ticks(100)) else {
        outcome.expect(false, "after the start the verdict is not .waitingForFirst: \(judge.verdict(now: 1_000 + ticks(100)))")
        return outcome
    }
    outcome.expect(deadline == 1_000 + ticks(300), "the first-completion bound is \((deadline - 1_000) / 1_000_000) ms, not 300 ms (13 periods, floored)")
    if case .stalled(let kind, let silence) = judge.verdict(now: 1_000 + ticks(310)) {
        outcome.expect(kind == .noFirstCompletion, "the kind is \(kind), not noFirstCompletion")
        outcome.expect(silence >= .milliseconds(300), "the silence is \(silence)")
    } else {
        outcome.expect(false, "310 ms after the start with no completion the verdict is not .stalled")
    }
    return outcome
}

private func jitterOutcome(_ mutation: WatchdogMutation) -> Outcome {
    // Benign callback gaps of 90 to 155 ms (the guide) must never look like a stall: completions every 20 ms with a 150 ms gap.
    var outcome = Outcome()
    var judge = judge50p(mutation)
    judge.started(at: 0)
    var now: UInt64 = 0
    for i in 0..<30 {
        now += i == 15 ? ticks(150) : ticks(20)
        if case .stalled = judge.verdict(now: now - ticks(1)) { outcome.expect(false, "a normal gap of \(i == 15 ? 150 : 20) ms was judged a stall") }
        judge.completed(at: now, result: .completed)
    }
    return outcome
}

private func stopsMidRunOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    var judge = judge50p(mutation)
    judge.started(at: 0)
    var now: UInt64 = 0
    for _ in 0..<10 {
        now += ticks(20)
        judge.completed(at: now, result: .completed)
    }
    guard let deadline = judge.deadline else {
        outcome.expect(false, "after completions the judge offers no deadline: the watch ended with the first completion")
        return outcome
    }
    outcome.expect(deadline == now + ticks(500), "the bound after the first completion is \((deadline - now) / 1_000_000) ms, not 500 ms (25 periods)")
    if case .stalled(let kind, _) = judge.verdict(now: now + ticks(510)) {
        outcome.expect(kind == .completionsStopped, "the kind is \(kind), not completionsStopped")
    } else {
        outcome.expect(false, "510 ms after the last completion the verdict is not .stalled")
    }
    return outcome
}

private func kindAfterRestartOutcome(_ mutation: WatchdogMutation) -> Outcome {
    // Completions came, playback was started again (a re-open), and then NO completion came: that is noFirstCompletion.
    var outcome = Outcome()
    var judge = judge50p(mutation)
    judge.started(at: 0)
    judge.completed(at: ticks(20), result: .completed)
    judge.started(at: ticks(2_000))   // a new start without a stop in between
    if case .stalled(let kind, _) = judge.verdict(now: ticks(2_400)) {
        outcome.expect(kind == .noFirstCompletion, "after a restart with no completion the kind is \(kind), not noFirstCompletion")
    } else {
        outcome.expect(false, "no stall after a restart with no completion")
    }
    return outcome
}

private func clampOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    // 23.976p: 41.708 ms frames. 25 periods = 1042.7 ms, clamped to 1000 ms (MK Studio's header had no ceiling).
    let period = UInt64(1_001.0 / 24_000.0 * ticksPerSecond)
    let judge24 = CompletionWatchdog(framePeriodTicks: period, ticksPerSecond: ticksPerSecond, prerollFrames: 3, mutation: mutation)
    let bound24 = Double(judge24.bound(afterFirstCompletion: true)) / 1_000_000
    outcome.expect(abs(bound24 - 1000) < 0.5, "at 23.976p the stop bound is \(String(format: "%.0f", bound24)) ms, not 1000 ms")
    // 100p: 10 ms frames. 25 periods = 250 ms, clamped up to 300 ms.
    let judge100 = CompletionWatchdog(framePeriodTicks: ticks(10), ticksPerSecond: ticksPerSecond, prerollFrames: 3, mutation: mutation)
    let bound100 = Double(judge100.bound(afterFirstCompletion: true)) / 1_000_000
    outcome.expect(abs(bound100 - 300) < 0.5, "at 100p the stop bound is \(String(format: "%.0f", bound100)) ms, not 300 ms")
    // 50p: 25 periods = 500 ms, untouched.
    let bound50 = Double(judge50p(mutation).bound(afterFirstCompletion: true)) / 1_000_000
    outcome.expect(abs(bound50 - 500) < 0.5, "at 50p the stop bound is \(String(format: "%.0f", bound50)) ms, not 500 ms")
    return outcome
}

private func fpsOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    var judge = judge50p(mutation)
    judge.started(at: 0)
    // Playing but not one completion for a long time: no frame rate may be shown (S_OK is not a picture).
    outcome.expect(judge.completionFps == nil || judge.completionFps == 0, "a frame rate of \(String(describing: judge.completionFps)) is shown with no completion")
    var now: UInt64 = 0
    for _ in 0..<120 {
        now += ticks(10)
        judge.completed(at: now, result: .completed)   // 100 completions per second, not the mode's 50
    }
    let fps = judge.completionFps ?? 0
    outcome.expect(abs(fps - 100) < 3, "the frame rate is \(fps) from 100 completions per second")
    return outcome
}

private func ledgerOutcome(_ mutation: WatchdogMutation) -> Outcome {
    var outcome = Outcome()
    var ledger = StallLedger(mutation: mutation)
    let first = ledger.stallFired()
    outcome.expect(first, "the first stall of a start does not call for a re-open")
    if first { ledger.reopenStarted() }
    let second = ledger.stallFired()
    outcome.expect(!second, "the second stall of the same start calls for another re-open (unbounded retries)")
    outcome.expect(ledger.reopens <= 1, "\(ledger.reopens) re-opens counted")
    ledger.rearm()
    outcome.expect(ledger.stallFired() == true || mutation == .skipsReopen, "after the operator pressed Start one more re-open is not offered")
    return outcome
}

func runJudgeChecks() {
    section("Judge: no completions ever, stop mid-run, jitter, kind")
    var good = noCompletionsOutcome(.none)
    check("playing with no first completion: waiting, then stalled(noFirstCompletion) at preroll + 10 periods, floored to 300 ms", good.ok, detail: good.reason)
    var bad = noCompletionsOutcome(.tooShortBound)
    negativeControl("a bound of one frame period moves the first-completion deadline", caught: !bad.ok, reason: bad.reason)

    good = jitterOutcome(.none)
    check("callback gaps of 20 and 150 ms are never a stall", good.ok, detail: good.reason)
    bad = jitterOutcome(.tooShortBound)
    negativeControl("a bound of one frame period calls normal jitter a stall", caught: !bad.ok, reason: bad.reason)

    good = stopsMidRunOutcome(.none)
    check("completions that stop: a 500 ms bound after the last one and stalled(completionsStopped)", good.ok, detail: good.reason)
    bad = stopsMidRunOutcome(.armsOnlyBeforeFirstCompletion)
    negativeControl("watching only until the first completion offers no deadline afterwards", caught: !bad.ok, reason: bad.reason)

    good = kindAfterRestartOutcome(.none)
    check("after a restart the stall kind is noFirstCompletion again (the old completion is forgotten)", good.ok, detail: good.reason)
    bad = kindAfterRestartOutcome(.startKeepsLastCompletion)
    negativeControl("a start that keeps the last completion reports the wrong kind", caught: !bad.ok, reason: bad.reason)

    section("Judge: the clamp 0.3 - 1.0 s")
    good = clampOutcome(.none)
    check("23.976p: 1000 ms (not 1043); 100p: 300 ms; 50p: 500 ms", good.ok, detail: good.reason)
    bad = clampOutcome(.noClamp)
    negativeControl("no clamp gives 1043 ms at 24p", caught: !bad.ok, reason: bad.reason)

    section("Judge: counters from completions only")
    good = fpsOutcome(.none)
    check("the frame rate is what the card confirmed (100/s), and nothing is shown without completions", good.ok, detail: good.reason)
    bad = fpsOutcome(.fpsFromPeriod)
    negativeControl("a frame rate from the mode constant shows 50 while no completion came", caught: !bad.ok, reason: bad.reason)

    var judge = judge50p()
    judge.started(at: 0)
    judge.completed(at: 100, result: .completed)
    judge.completed(at: 200, result: .displayedLate)
    judge.completed(at: 300, result: .dropped)
    judge.completed(at: 400, result: .flushed)
    check("counters: completed, late, dropped, flushed are counted apart", judge.counters.completed == 1 && judge.counters.late == 1
          && judge.counters.dropped == 1 && judge.counters.flushed == 1)

    section("Judge: idle is an explicit state")
    var idle = judge50p()
    check("before a start: .idle and no deadline (no wake-up)", idle.verdict(now: 12345) == .idle && idle.deadline == nil)
    idle.started(at: 1)
    check("after a start there is a deadline", idle.deadline != nil)
    idle.stopped()
    check("after stopped(): .idle and no deadline again", idle.verdict(now: 99) == .idle && idle.deadline == nil)
    var untimed = judge50p(.untimedWait)
    untimed.started(at: 1)
    negativeControl("an untimed wait never offers a deadline while on air", caught: untimed.deadline == nil, reason: "deadline is nil while started: nothing would ever wake the waiter")

    section("Judge: device going (flushed frames and refused schedules)")
    var going = judge50p()
    going.started(at: 0)
    going.completed(at: ticks(20), result: .completed)
    going.completed(at: ticks(40), result: .flushed)
    var verdict = going.verdict(now: ticks(41))
    check("a flushed completion while playing: .deviceGoing(flushed: 1)", verdict == .deviceGoing(flushed: 1, refusedSchedules: 0), detail: "\(verdict)")
    var refusing = judge50p()
    refusing.started(at: 0)
    refusing.completed(at: ticks(20), result: .completed)
    refusing.scheduleRefused()
    verdict = refusing.verdict(now: ticks(21))
    check("a refused ScheduleVideoFrame: .deviceGoing(refusedSchedules: 1)", verdict == .deviceGoing(flushed: 0, refusedSchedules: 1), detail: "\(verdict)")
    var ignoring = judge50p(.ignoresDeviceGoing)
    ignoring.started(at: 0)
    ignoring.completed(at: ticks(20), result: .flushed)
    if case .deviceGoing = ignoring.verdict(now: ticks(21)) {
        negativeControl("ignoring flushes and refusals never says deviceGoing", caught: false, reason: "")
    } else {
        negativeControl("ignoring flushes and refusals never says deviceGoing", caught: true, reason: "the verdict stays \(ignoring.verdict(now: ticks(21))) after a flushed completion")
    }

    section("Stall ledger: one re-open per start")
    good = ledgerOutcome(.none)
    check("one automatic re-open per start; the operator's Start allows one more", good.ok, detail: good.reason)
    bad = ledgerOutcome(.retriesEveryStall)
    negativeControl("retrying every stall has no bound", caught: !bad.ok, reason: bad.reason)
    var skipping = StallLedger(mutation: .skipsReopen)
    negativeControl("a ledger that skips the re-open never asks for it", caught: !skipping.stallFired(), reason: "stallFired() says no re-open on the first stall")
    var recovery = StallLedger()
    _ = recovery.stallFired()
    let recovered = recovery.completionArrived()
    check("a completion after a stall is a recovery (counted once)", recovered && !recovery.stalled && recovery.recoveries == 1 && !recovery.completionArrived())
    check("operator texts are the guide's words", OperatorText.stalledTitle == "The output card stopped taking pictures"
          && OperatorText.stalledStep == "Unplug the UltraStudio and plug it in again. If that does not help, restart the Mac (the Blackmagic driver is stuck).")
}
