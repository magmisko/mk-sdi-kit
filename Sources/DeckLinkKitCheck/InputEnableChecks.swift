import DeckLinkKitCore
import Foundation

// Round 7 (MK Wall K6, K7), over the bridge's detached input (no card).
//  K6: mkdl_input_enable answered MKDL_E_UNSUPPORTED when the display-mode read failed on a pulled card, so the app retried a dead
//      handle. A device that is gone is MKDL_E_NO_DEVICE; a mode the card does not have (the card still answers) stays UNSUPPORTED.
//  K7: mkdl_input_counters_get read the audio queue and audioEnabled without the lock that enable / disable write them under.

private let format2vuy: UInt32 = 0x3276_7579
private let noDevice = Int32(bitPattern: 0x80FF_0001)
private let unsupported = Int32(bitPattern: 0x80FF_0003)
private let mutationModeFailureIsUnsupported: Int32 = 21   // MKDL_INPUT_MUTATION_MODE_FAILURE_IS_UNSUPPORTED
private let mutationCountersWithoutAudioLock: Int32 = 22   // MKDL_INPUT_MUTATION_COUNTERS_WITHOUT_AUDIO_LOCK
private let mutationGoneAfterFormatCheck: Int32 = 23    // MKDL_INPUT_MUTATION_GONE_AFTER_FORMAT_CHECK
private let mutationAudioLockAcrossSdkCalls: Int32 = 24 // MKDL_INPUT_MUTATION_AUDIO_LOCK_ACROSS_SDK_CALLS
private let mutationAudioFreeAtOnce: Int32 = 25       // MKDL_INPUT_MUTATION_AUDIO_FREE_AT_ONCE
private let mutationAudioLockAfterPause: Int32 = 26   // MKDL_INPUT_MUTATION_AUDIO_LOCK_AFTER_PAUSE
private let mutationAudioRound9Rule: Int32 = 27       // MKDL_INPUT_MUTATION_AUDIO_ROUND9_RULE
private let mutationAudioPeekExchange: Int32 = 28     // MKDL_INPUT_MUTATION_AUDIO_PEEK_EXCHANGE
private let failedRead = Int32(bitPattern: 0x8000_4005)    // E_FAIL

private func hex(_ value: Int32) -> String { String(format: "0x%08X", UInt32(bitPattern: value)) }

private func openDetached(mutation: Int32) -> OpaquePointer? {
    var made: OpaquePointer?
    guard mkdl_input_open_detached(&made) == 0, let made else { return nil }
    mkdl_input_debug_set_mode(made, 1920, 1080, 1, 50, 0x7072_6F67)
    mkdl_input_set_mutation(made, mutation)
    return made
}

private func startInput(_ input: OpaquePointer?, audioChannels: Int32 = 2, pixelFormat: UInt32 = format2vuy) -> Int32 {
    mkdl_input_enable(input, 0, pixelFormat, 0, audioChannels)
}

/// A pulled card: the mode read fails and the device no longer answers a read of its own PersistentID (what the hub's removal
/// callback shows the app); a merely missing mode: the mode read fails but the card still answers.
private func modeReadOutcome(identityReadable: Bool, markGone: Bool = false, pixelFormat: UInt32 = format2vuy, mutation: Int32 = 0, expect: Int32) -> Outcome {
    var outcome = Outcome()
    guard let input = openDetached(mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { mkdl_input_close(input) }
    if markGone { mkdl_input_mark_gone(input) } else { mkdl_input_debug_set_mode_read_failure(input, failedRead, identityReadable ? 1 : 0) }
    let answer = startInput(input, pixelFormat: pixelFormat)
    outcome.expect(answer == expect, "enable answered \(hex(answer)), wanted \(hex(expect))")
    if !markGone && identityReadable {
        // The card answers: a mode it does not have is not "gone". The handle stays usable once the mode read works again.
        mkdl_input_debug_set_mode_read_failure(input, 0, 1)
        let again = startInput(input)
        outcome.expect(again == 0, "after an unsupported mode (card still answering) the next enable answered \(hex(again)); the handle was treated as gone")
    }
    return outcome
}

private final class Async: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private let done = DispatchSemaphore(value: 0)
    init(_ body: @escaping () -> Void) {
        DispatchQueue.global().async { [self] in
            body()
            lock.lock(); flag = true; lock.unlock()
            done.signal()
        }
    }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func join(seconds: Double = 10) -> Bool { finished || done.wait(timeout: .now() + seconds) == .success }
}

private let unsupportedFormat: UInt32 = 0x0000_0000   // no capture format the bridge knows: validation answers MKDL_E_UNSUPPORTED

private struct AudioSnapshot: Equatable, Sendable { var channels: Int32; var enabled: Int32 }

private final class Box: @unchecked Sendable { var value = AudioSnapshot(channels: -1, enabled: -1) }

private func snapshot(_ input: OpaquePointer?) -> AudioSnapshot {
    var counters = mkdl_input_counters()
    mkdl_input_counters_get(input, &counters)
    return AudioSnapshot(channels: counters.audioChannels, enabled: counters.audioEnabled)
}

/// The audio section of enable, paused half done (queue made for 8 channels, audio not yet marked enabled), after an earlier
/// enable(2 channels) + disable: the state before is (2, 0), the state after is (8, 1). A getter may see either, never (8, 0).
/// Fixed: the getter waits for the audio section, so it cannot finish while enable is paused inside it (a 0.3 s wait confirms that;
/// a getter that finished inside is the bug and is seen at once). Without the lock the getter reads (8, 0) at once.
private func countersOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let input = openDetached(mutation: mutation) else { return Outcome(problems: ["open"]) }
    outcome.expect(startInput(input, audioChannels: 2) == 0 && mkdl_input_disable(input) == 0, "the first enable / disable")
    let before = snapshot(input)
    outcome.expect(before == AudioSnapshot(channels: 2, enabled: 0), "before: \(before)")
    let gate = mkdl_input_debug_pause_gate(input)
    mkdl_pause_gate_arm(gate, 5)
    let enabler = Async { _ = startInput(input, audioChannels: 8) }
    guard mkdl_pause_gate_wait_entered(gate, 10_000) == 1 else {
        outcome.expect(false, "not exercised: enable never reached pause point 5 (its audio section)")
        mkdl_pause_gate_release(gate, 1)
        if enabler.join() { mkdl_input_close(input) }
        return outcome
    }
    let seen = Box()
    let reader = Async { seen.value = snapshot(input) }
    let readInside = reader.join(seconds: mutation == 0 ? 0.3 : 5)
    let insideState = seen.value
    mkdl_pause_gate_release(gate, 0)
    let returned = enabler.join() && reader.join()
    outcome.expect(returned, "the enable or the counters getter did not return")
    let after = snapshot(input)
    outcome.expect(after == AudioSnapshot(channels: 8, enabled: 1), "after: \(after)")
    outcome.expect(!readInside || insideState == before || insideState == after,
                   "counters_get read \(insideState) inside enable's audio section (torn: neither \(before) nor \(after))")  // the torn pair is channels: 8, enabled: 0
    outcome.expect(readInside || seen.value == after, "counters_get waited for the audio section, then read \(seen.value), wanted \(after)")
    if returned { mkdl_input_close(input) }
    return outcome
}

/// Round 8 (K7): enable paused at point 6, before its SDK calls of the audio section (attribute query, EnableAudioInput). No lock may
/// be held there: a driver that calls back into the app during those calls, and an app that reads counters in that callback, would
/// deadlock otherwise. The getter must finish while enable waits and read the state before the enable, (2, 0).
/// Round 9: the same at point 7, which stands in for the EnableAudioInput call itself (a detached input makes no SDK call): a lock taken
/// right after point 6 and held across the call escapes the point-6 check and is caught here.
private func countersDuringSdkCallsOutcome(mutation: Int32 = 0, point: Int32 = 6) -> Outcome {
    var outcome = Outcome()
    guard let input = openDetached(mutation: mutation) else { return Outcome(problems: ["open"]) }
    outcome.expect(startInput(input, audioChannels: 2) == 0 && mkdl_input_disable(input) == 0, "the first enable / disable")
    let before = snapshot(input)
    let gate = mkdl_input_debug_pause_gate(input)
    mkdl_pause_gate_arm(gate, point)
    let enabler = Async { _ = startInput(input, audioChannels: 8) }
    guard mkdl_pause_gate_wait_entered(gate, 10_000) == 1 else {
        outcome.expect(false, "not exercised: enable never reached pause point \(point) (its SDK calls)")
        mkdl_pause_gate_release(gate, 1)
        if enabler.join() { mkdl_input_close(input) }
        return outcome
    }
    let seen = Box()
    let reader = Async { seen.value = snapshot(input) }
    let finishedWhilePaused = reader.join(seconds: 2)
    outcome.expect(finishedWhilePaused, "counters_get blocked while enable was paused before its SDK calls: the audio lock is held across them")
    outcome.expect(!finishedWhilePaused || seen.value == before, "counters_get read \(seen.value) before the SDK calls, wanted \(before)")
    mkdl_pause_gate_release(gate, 0)
    let returned = enabler.join() && reader.join()
    outcome.expect(returned, "the enable or the counters getter did not return")
    if returned { mkdl_input_close(input) }
    return outcome
}

private func audioBlock(_ input: OpaquePointer?) -> mkdl_input_audio_block? {
    var block = mkdl_input_audio_block()
    return mkdl_input_audio_peek(input, &block) == 1 ? block : nil
}

/// Round 9 (finding 3): the writer peeks a 2-channel block, the owner disables capture and enables 8 channels (the queue is replaced).
/// The held samples must stay valid until the release, the release must apply to the queue the block came from (the new queue's first
/// block must survive it), and the retired queue must be gone once the block is released and capture is disabled.
/// `readHeld` is false for the old-behaviour mutation: its samples are freed memory and are not read.
private func audioLifetimeOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let input = openDetached(mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { mkdl_input_close(input) }
    outcome.expect(startInput(input, audioChannels: 2) == 0, "the first enable")
    outcome.expect(mkdl_input_debug_simulate_frame(input, 0, 0, 0, 0, 4, 100, 1000) >= 0, "the first frame")
    guard let held = audioBlock(input), held.channels == 2, held.frames == 4 else {
        outcome.expect(false, "not exercised: no 2-channel block with 4 frames was peeked")
        return outcome
    }
    outcome.expect(mkdl_input_disable(input) == 0 && startInput(input, audioChannels: 8) == 0, "the channel change (disable, enable 8 channels)")
    var before = mkdl_input_counters()
    mkdl_input_counters_get(input, &before)
    outcome.expect(mkdl_input_debug_simulate_frame(input, 0, 0, 0, 0, 4, 500, 2000) >= 0, "the frame after the change")
    var after = mkdl_input_counters()
    mkdl_input_counters_get(input, &after)
    guard after.audioBlocksQueued == before.audioBlocksQueued + 1 else {
        outcome.expect(false, "not exercised: the new queue received no block (queued \(before.audioBlocksQueued) -> \(after.audioBlocksQueued))")
        return outcome
    }
    let alive = mkdl_input_debug_audio_held_alive(input) == 1
    outcome.expect(alive, "the queue of the held block was freed at the channel change")
    if alive, let samples = held.samples {
        let expected: [Int32] = [100, 100, 101, 101, 102, 102, 103, 103]
        let read = (0..<8).map { samples[$0] }
        outcome.expect(read == expected, "the held samples read \(read), wanted \(expected)")
    }
    mkdl_input_audio_release(input)
    if let next = audioBlock(input) {
        outcome.expect(next.channels == 8 && next.frames == 4 && next.samples?[0] == 500, "the next block is \(next.channels) channels, \(next.frames) frames, wanted the new queue's (8, 4, first sample 500)")
    } else {
        outcome.expect(false, "the release consumed the new queue's first block")
    }
    mkdl_input_audio_release(input)
    outcome.expect(mkdl_input_disable(input) == 0, "disable after the release")
    let queues = mkdl_input_debug_audio_queue_count(input)
    outcome.expect(queues == 1, "after release and disable the input owns \(queues) audio queues, wanted 1 (the retired one is freed)")
    return outcome
}

private final class Flag: @unchecked Sendable { var value = false }

/// Round 11 (review 10, finding 2): the writer peeks block A (2 channels), the owner changes channels (queue B gets a block) and the
/// writer peeks again before the release. The second peek must return the block already held (same samples pointer, channels and
/// frames); A's queue is not destroyed, not even by an audio_wait (which reaps) or a disable, until audio_release. The old exchange
/// (round 10) handed out B's block and dropped A's reference: A is destroyed at the wait. Samples are read only while A is alive.
private func audioRepeatPeekOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let input = openDetached(mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { mkdl_input_close(input) }
    outcome.expect(startInput(input, audioChannels: 2) == 0, "the first enable")
    outcome.expect(mkdl_input_debug_simulate_frame(input, 0, 0, 0, 0, 4, 100, 1000) >= 0, "the first frame")
    guard let first = audioBlock(input), first.channels == 2, first.frames == 4 else {
        outcome.expect(false, "not exercised: no 2-channel block with 4 frames was peeked")
        return outcome
    }
    outcome.expect(mkdl_input_disable(input) == 0 && startInput(input, audioChannels: 8) == 0, "the channel change (disable, enable 8 channels)")
    var before = mkdl_input_counters()
    mkdl_input_counters_get(input, &before)
    outcome.expect(mkdl_input_debug_simulate_frame(input, 0, 0, 0, 0, 4, 500, 2000) >= 0, "the frame after the change")
    var after = mkdl_input_counters()
    mkdl_input_counters_get(input, &after)
    guard after.audioBlocksQueued == before.audioBlocksQueued + 1 else {
        outcome.expect(false, "not exercised: the new queue received no block (queued \(before.audioBlocksQueued) -> \(after.audioBlocksQueued))")
        return outcome
    }
    guard let second = audioBlock(input) else {
        outcome.expect(false, "not exercised: the second peek found no block")
        return outcome
    }
    let same = second.samples == first.samples && second.channels == first.channels && second.frames == first.frames
    outcome.expect(same, "the second peek returned another block (\(second.channels) channels, \(second.frames) frames, same pointer: \(second.samples == first.samples)), wanted the held one again")
    _ = mkdl_input_audio_wait(input, 0)   // reaps: a retired queue nobody references is destroyed here
    outcome.expect(mkdl_input_disable(input) == 0, "disable while the first block is held")
    let early = mkdl_input_debug_audio_destroyed(input)
    outcome.expect(early == 0, "\(early) audio queue(s) destroyed before audio_release: the first peek's samples are freed")
    if early == 0, let samples = first.samples {
        let read = (0..<8).map { samples[$0] }
        outcome.expect(read == [100, 100, 101, 101, 102, 102, 103, 103], "the first block's samples read \(read) after the second peek")
    }
    mkdl_input_audio_release(input)
    let late = mkdl_input_debug_audio_destroyed(input)
    outcome.expect(late == 1, "after audio_release \(late) queue(s) destroyed, wanted 1 (the retired queue)")
    return outcome
}

/// Round 10 (review 9, finding 3): a writer operation is paused while the owner disables, enables another channel count (the queue is
/// retired) and disables again (the reap). Point 8: audio_release right after it cleared its hold and unlocked; 9: audio_peek between the
/// load of the queue pointer and its reference; 10: audio_wait holding its reference, before it sleeps. No queue may be destroyed while
/// the writer is inside; once it left, the retired queue goes (one queue destroyed, one owned). Under the round-9 rule the queue is
/// destroyed at the second disable and the paused writer would use freed memory: the thread is released with `abandon` then.
private func audioOwnershipOutcome(point: Int32, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let input = openDetached(mutation: mutation) else { return Outcome(problems: ["open"]) }
    outcome.expect(startInput(input, audioChannels: 2) == 0, "the first enable")
    if point != 10 {
        outcome.expect(mkdl_input_debug_simulate_frame(input, 0, 0, 0, 0, 4, 100, 1000) >= 0, "the first frame")
    }
    if point == 8 {
        guard audioBlock(input) != nil else {
            outcome.expect(false, "not exercised: no block was peeked before the release")
            mkdl_input_close(input)
            return outcome
        }
    }
    let name = point == 8 ? "audio_release" : point == 9 ? "audio_peek" : "audio_wait"
    let gate = mkdl_input_debug_pause_gate(input)
    let peeked = Flag()
    mkdl_pause_gate_arm(gate, point)
    let writer = Async {
        switch point {
        case 8: mkdl_input_audio_release(input)
        case 9: peeked.value = audioBlock(input) != nil
        default: _ = mkdl_input_audio_wait(input, 100)
        }
    }
    guard mkdl_pause_gate_wait_entered(gate, 10_000) == 1 else {
        outcome.expect(false, "not exercised: the writer never reached pause point \(point) (\(name))")
        mkdl_pause_gate_release(gate, 1)
        if writer.join() { mkdl_input_close(input) }
        return outcome
    }
    outcome.expect(mkdl_input_disable(input) == 0 && startInput(input, audioChannels: 8) == 0 && mkdl_input_disable(input) == 0,
                   "the owner's disable, channel change and disable")
    let inside = mkdl_input_debug_audio_destroyed(input)
    outcome.expect(inside == 0, "\(inside) audio queue(s) destroyed while the writer was inside \(name) holding its queue")
    mkdl_pause_gate_release(gate, inside != 0 ? 1 : 0)   // never let the writer use a queue the check saw destroyed
    let returned = writer.join()
    outcome.expect(returned, "the writer did not come back")
    if returned {
        if point == 9 {
            outcome.expect(peeked.value, "the peek that was paused before its reference found no block")
            mkdl_input_audio_release(input)
        }
        let destroyed = mkdl_input_debug_audio_destroyed(input)
        let owned = mkdl_input_debug_audio_queue_count(input)
        outcome.expect(destroyed == 1 && owned == 1, "after the writer left: \(destroyed) queue(s) destroyed and \(owned) owned, wanted 1 and 1")
        mkdl_input_close(input)
    }
    return outcome
}

func runInputEnableChecks() {
    section("Input enable and counters (round 7, K6 K7): a pulled card is NO_DEVICE, the audio state is read under its lock")
    var good = modeReadOutcome(identityReadable: false, expect: noDevice)
    check("a failed mode read on a card that no longer answers its PersistentID: enable answers MKDL_E_NO_DEVICE", good.ok, detail: good.reason)
    good = modeReadOutcome(identityReadable: false, markGone: true, expect: noDevice)
    check("after mkdl_input_mark_gone, enable answers MKDL_E_NO_DEVICE without trying the card", good.ok, detail: good.reason)
    good = modeReadOutcome(identityReadable: true, expect: unsupported)
    check("a failed mode read on a card that still answers stays MKDL_E_UNSUPPORTED and does not mark the handle gone", good.ok, detail: good.reason)
    good = modeReadOutcome(identityReadable: false, markGone: true, pixelFormat: unsupportedFormat, expect: noDevice)
    check("after mkdl_input_mark_gone, enable answers MKDL_E_NO_DEVICE even for an unsupported pixel format (the gone check comes first)", good.ok, detail: good.reason)
    let wrongAnswer = "enable answered \(hex(unsupported)), wanted \(hex(noDevice))"
    var bad = modeReadOutcome(identityReadable: false, mutation: mutationModeFailureIsUnsupported, expect: noDevice)
    negativeControl("every failed mode read answers UNSUPPORTED (before round 7): the app retries a dead handle", caught: bad.problems.contains(wrongAnswer), reason: bad.reason)
    bad = modeReadOutcome(identityReadable: false, markGone: true, mutation: mutationModeFailureIsUnsupported, expect: noDevice)
    negativeControl("a handle marked gone is not refused up front and goes on to the card (the enable succeeds)", caught: bad.problems.contains("enable answered \(hex(0)), wanted \(hex(noDevice))"), reason: bad.reason)
    bad = modeReadOutcome(identityReadable: false, markGone: true, pixelFormat: unsupportedFormat, mutation: mutationGoneAfterFormatCheck, expect: noDevice)
    negativeControl("the pixel format is judged before the gone flag: a gone handle answers UNSUPPORTED", caught: bad.problems.contains(wrongAnswer), reason: bad.reason)

    good = countersOutcome()
    check("counters_get during enable's audio section waits for it and reads the finished state, never channels and enabled half updated", good.ok, detail: good.reason)
    bad = countersOutcome(mutation: mutationCountersWithoutAudioLock)
    let torn = AudioSnapshot(channels: 8, enabled: 0)
    negativeControl("counters_get without the audio lock reads the torn pair (channels 8, enabled 0)",
                    caught: bad.problems.contains { $0.contains("torn") && $0.contains("\(torn)") } && !bad.problems.contains { $0.contains("not exercised") },
                    reason: bad.reason)
    good = countersDuringSdkCallsOutcome()
    check("counters_get finishes while enable waits before its SDK calls: the audio lock is not held across the attribute query and EnableAudioInput", good.ok, detail: good.reason)
    bad = countersDuringSdkCallsOutcome(mutation: mutationAudioLockAcrossSdkCalls)
    negativeControl("the audio lock held across the SDK calls blocks counters_get",
                    caught: bad.problems.contains { $0.contains("audio lock is held across") } && !bad.problems.contains { $0.contains("not exercised") },
                    reason: bad.reason)

    good = countersDuringSdkCallsOutcome(point: 7)
    check("counters_get finishes while enable waits at the EnableAudioInput call itself (point 7): no audio lock is held inside the SDK call", good.ok, detail: good.reason)
    bad = countersDuringSdkCallsOutcome(mutation: mutationAudioLockAfterPause, point: 6)
    check("a lock taken right after point 6 escapes the point-6 check alone (counters_get still finishes there), which is why point 7 exists", bad.ok, detail: bad.reason)
    bad = countersDuringSdkCallsOutcome(mutation: mutationAudioLockAfterPause, point: 7)
    negativeControl("a lock taken right after point 6 and held across the SDK call blocks counters_get at point 7",
                    caught: bad.problems.contains { $0.contains("audio lock is held across") } && !bad.problems.contains { $0.contains("not exercised") },
                    reason: bad.reason)
    bad = countersDuringSdkCallsOutcome(mutation: mutationAudioLockAcrossSdkCalls, point: 7)
    negativeControl("the audio lock held across the SDK calls blocks counters_get at point 7",
                    caught: bad.problems.contains { $0.contains("audio lock is held across") } && !bad.problems.contains { $0.contains("not exercised") },
                    reason: bad.reason)

    good = audioLifetimeOutcome()
    check("round 9: a peeked audio block stays valid across a channel change, its release applies to its own queue and the retired queue is freed at disable", good.ok, detail: good.reason)
    bad = audioLifetimeOutcome(mutation: mutationAudioFreeAtOnce)
    negativeControl("the old queue freed at the channel change: the held block's queue is gone",
                    caught: bad.problems.contains("the queue of the held block was freed at the channel change") && !bad.problems.contains { $0.contains("not exercised") },
                    reason: bad.reason)
    negativeControl("the old release goes to the current queue: it consumes the new queue's first block",
                    caught: bad.problems.contains("the release consumed the new queue's first block"), reason: bad.reason)

    good = audioRepeatPeekOutcome()
    check("round 11: a repeated peek returns the held block again; the first samples stay valid and their queue lives until audio_release", good.ok, detail: good.reason)
    bad = audioRepeatPeekOutcome(mutation: mutationAudioPeekExchange)
    negativeControl("the round-10 exchange: the second peek hands out the new queue's block and the first queue is destroyed before its release",
                    caught: bad.problems.contains { $0.hasPrefix("the second peek returned another block (8 channels, 4 frames, same pointer: false)") }
                        && bad.problems.contains("1 audio queue(s) destroyed before audio_release: the first peek's samples are freed")
                        && !bad.problems.contains { $0.contains("not exercised") },
                    reason: bad.reason)

    for (point, name) in [(Int32(8), "audio_release right after its unlock"), (9, "audio_peek between the pointer load and its reference"), (10, "audio_wait asleep")] {
        good = audioOwnershipOutcome(point: point)
        check("round 10: a retired audio queue is not destroyed while the writer is inside \(name); it goes after the writer left", good.ok, detail: good.reason)
        bad = audioOwnershipOutcome(point: point, mutation: mutationAudioRound9Rule)
        let what = point == 8 ? "audio_release" : point == 9 ? "audio_peek" : "audio_wait"
        negativeControl("the round-9 rule (a queue is freed at disable when no block is held): the queue is destroyed under \(name)",
                        caught: bad.problems.contains("1 audio queue(s) destroyed while the writer was inside \(what) holding its queue") && !bad.problems.contains { $0.contains("not exercised") },
                        reason: bad.reason)
    }
}
