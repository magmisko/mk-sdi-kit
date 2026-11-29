import DeckLinkKitCore
import Foundation

// v0.2.0: the hot-plug hub over a FAKE discovery (no SDK call). MK Studio's lesson (its device_enum.cpp): DeckLink notification
// machinery created and torn down again and again next to a live output crashed the app (SIGSEGV, _dispatch_bug_kevent_vanished).
// The kit installs the discovery once, at first use, and keeps it until the process ends. A host (DeviceWatcher) that starts while
// the discovery is already installed still gets every attached device once, as mkdl_discovery_start promises.

nonisolated(unsafe) private var hubArrivals: [Int64] = []
private let hubArrived: @convention(c) (UnsafeMutableRawPointer?, Int64, UnsafePointer<CChar>?) -> Void = { _, pid, _ in
    hubArrivals.append(pid)
}
private let hubRemoved: @convention(c) (UnsafeMutableRawPointer?, Int64) -> Void = { _, _ in }

private func startHost() -> Int32 {
    var table = mkdl_discovery_callbacks(context: nil, arrived: hubArrived, removed: hubRemoved)
    return mkdl_discovery_start(&table)
}

/// Ten outputs opened and closed one after another, a host started and stopped in between: the discovery is installed once.
private func installOnceOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    for _ in 0..<5 { mkdl_debug_hub_cycle_output() }
    outcome.expect(startHost() == 0, "the host did not start")
    mkdl_discovery_stop()
    for _ in 0..<5 { mkdl_debug_hub_cycle_output() }
    let installs = mkdl_debug_hub_installs()
    outcome.expect(installs == 1, "the discovery was installed \(installs) times for 10 output open/close cycles and one host")
    return outcome
}

/// An output is open (the discovery installs with no host), a device is attached, then a host starts, stops and starts again:
/// each start must hear the attached device. Before v0.2.0 the host heard nothing while an output was open (the discovery was
/// already installed, so InstallDeviceNotifications never ran again for it).
private func lateHostOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    hubArrivals = []
    mkdl_debug_hub_hold_output(1)
    defer { mkdl_debug_hub_hold_output(0) }
    mkdl_debug_hub_fake_attach(0x77)
    outcome.expect(startHost() == 0, "the host did not start")
    let first = hubArrivals
    mkdl_discovery_stop()
    outcome.expect(startHost() == 0, "the host did not start again")
    mkdl_discovery_stop()
    outcome.expect(first == [0x77], "a host started after the discovery heard \(first), not the attached device 0x77")
    outcome.expect(hubArrivals == [0x77, 0x77], "two host starts heard \(hubArrivals), not 0x77 twice")
    return outcome
}

nonisolated(unsafe) private var stoppingArrivals: [Int64] = []
private let hubArrivedThenStop: @convention(c) (UnsafeMutableRawPointer?, Int64, UnsafePointer<CChar>?) -> Void = { _, pid, _ in
    stoppingArrivals.append(pid)
    mkdl_discovery_stop()   // a host handler may stop the discovery during the replay; the recursive mutex allows it
}

/// Review finding 3: a host handler that calls `mkdl_discovery_stop()` during the replay cleared the host, and the next iteration called
/// a null function pointer.
private func stopDuringReplayOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    stoppingArrivals = []
    mkdl_debug_hub_hold_output(1)
    defer { mkdl_debug_hub_hold_output(0) }
    mkdl_debug_hub_fake_attach(0x41)
    mkdl_debug_hub_fake_attach(0x42)
    var table = mkdl_discovery_callbacks(context: nil, arrived: hubArrivedThenStop, removed: hubRemoved)
    outcome.expect(mkdl_discovery_start(&table) == 0, "the host did not start")
    mkdl_discovery_stop()
    outcome.expect(stoppingArrivals == [0x41], "a host that stopped itself in its first arrival heard \(stoppingArrivals), not exactly [0x41]")
    return outcome
}

/// Review finding 4: the first InstallDeviceNotifications fails; the discovery must not stay marked as installed, so the next host start
/// installs it again and hears the attached device.
private func failedInstallOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    hubArrivals = []
    mkdl_debug_hub_fake_attach(0x55)
    mkdl_debug_hub_fail_next_install()
    mkdl_debug_hub_hold_output(1)   // the first install happens here and fails
    defer { mkdl_debug_hub_hold_output(0) }
    outcome.expect(mkdl_debug_hub_installs() == 1, "the first install was not attempted (\(mkdl_debug_hub_installs()))")
    outcome.expect(startHost() == 0, "the host did not start")
    mkdl_discovery_stop()
    outcome.expect(mkdl_debug_hub_installs() == 2, "after a failed install, a host start made \(mkdl_debug_hub_installs()) installs in all, not 2: hot-plug stays off")
    outcome.expect(hubArrivals == [0x55], "the host heard \(hubArrivals), not the attached device 0x55")
    return outcome
}

/// Round 8 (review 7, finding 8): the fake arrival/removal hooks act only in fake mode. Outside it they must leave a live hub
/// alone: no identity remembered, no subscriber looked at (a real output could be marked gone). A stand-in subscriber stands for it;
/// no runtime is touched (the discovery cannot install while the runtime is switched off).
private func fakeHooksOutsideFakeOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    mkdl_debug_set_no_runtime(1)
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    defer {
        mkdl_debug_hub_set_fake_hook_mutation(0)
        mkdl_debug_set_no_runtime(0)
    }
    mkdl_debug_hub_hold_output(1)
    defer { mkdl_debug_hub_hold_output(0) }
    DLKEngineFakeArrivalCountedMode(1)
    defer { DLKEngineFakeArrivalCountedMode(0) }
    let walkedBefore = mkdl_debug_hub_counts(0)
    mkdl_debug_hub_fake_device_arrive(101, 0)
    let slot = DLKEngineFakeArrivalCurrentSlot()
    mkdl_debug_hub_fake_device_remove()
    let walked = mkdl_debug_hub_counts(0) - walkedBefore
    outcome.expect(slot == -1, "the fake arrival hook ran outside fake mode: it took the fake device in slot \(slot)")
    outcome.expect(walked == 0, "the fake removal hook ran outside fake mode: it looked at \(walked) subscriber(s)")
    return outcome
}

/// Round 8 (review 7, finding 8): in fake mode the stand-in that mkdl_debug_hub_hold_output subscribes is not an Output; the fake
/// removal must not read it as one (an out-of-bounds read under AddressSanitizer).
private func standInNotReadOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    mkdl_debug_hub_hold_output(1)
    defer { mkdl_debug_hub_hold_output(0) }
    mkdl_debug_hub_fake_device_arrive(101, 0)
    mkdl_debug_hub_fake_device_remove()
    let reads = mkdl_debug_hub_counts(1)
    outcome.expect(reads == 0, "the fake removal read the stand-in output as an Output \(reads) time(s)")
    outcome.expect(mkdl_debug_hub_counts(0) == 1, "the fake removal looked at \(mkdl_debug_hub_counts(0)) subscribers, not the one stand-in")
    return outcome
}

/// Round 9 (review 8, finding 7): the host stops the discovery inside the replay's first arrival (A). The replay must not read or
/// announce the next device (B). Round 14: the evidence is B's PersistentID read count (DebugState 4), no record.
private func stopBeforeNextReadOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    DLKEngineSnapshotFakeIteratorBegin(2, 0, -1)   // devices 101 (A) and 102 (B), walked by the replay's own loop
    defer { DLKEngineSnapshotFakeIteratorEnd() }
    stoppingArrivals = []
    mkdl_debug_hub_hold_output(1)
    defer { mkdl_debug_hub_hold_output(0) }
    var table = mkdl_discovery_callbacks(context: nil, arrived: hubArrivedThenStop, removed: hubRemoved)
    outcome.expect(mkdl_discovery_start(&table) == 0, "the host did not start")
    mkdl_discovery_stop()
    outcome.expect(stoppingArrivals == [101], "not exercised: the host that stopped itself in the first arrival heard \(stoppingArrivals), not exactly [101]")
    let reads = DLKEngineSnapshotDebugState(4)
    outcome.expect(reads == 0, "the replay READ the next device \(reads) time(s) after the host stopped inside the first arrival, not 0")
    return outcome
}

nonisolated(unsafe) private var removedIDs: [Int64] = []
private let hubRemovedRecording: @convention(c) (UnsafeMutableRawPointer?, Int64) -> Void = { _, pid in removedIDs.append(pid) }

nonisolated(unsafe) private var pauseCalls = 0
nonisolated(unsafe) private var transitionAnswer: Int32 = -9
nonisolated(unsafe) private var pauseTimedOut = false
nonisolated(unsafe) private var pauseWorkerGate: DispatchSemaphore?
nonisolated(unsafe) private var pauseWaitSeconds: Double = 10
private let pauseInsideFakeOp: @convention(c) () -> Void = {
    pauseCalls += 1
    let done = DispatchSemaphore(value: 0)
    let gate = pauseWorkerGate
    // Another thread tries the mode change while this fake hook is between its mode check and its writes. `gate` (a late-worker
    // scenario) holds the worker until the protected interval is over.
    Thread.detachNewThread {
        if let gate { _ = gate.wait(timeout: .now() + 10) }
        transitionAnswer = mkdl_debug_hub_try_end_fake()
        done.signal()
    }
    // Round 11: the wait's own result says whether the worker answered inside the interval; a late answer is joined but proves nothing.
    pauseTimedOut = done.wait(timeout: .now() + pauseWaitSeconds) == .timedOut
    if pauseTimedOut {
        gate?.signal()
        _ = done.wait(timeout: .now() + 10)
    }
}

/// Round 9 (review 8, finding 8): a fake removal that has passed its mode check holds the hub's lock until it is done, so another thread
/// cannot end fake mode and register a subscriber underneath it. The barrier sits right after the mode check; a second thread tries
/// the transition there and reports whether the lock was free.
private func fakeOpNotInterruptedOutcome(mutation: Int32 = 0, lateWorker: Bool = false) -> Outcome {
    var outcome = Outcome()
    pauseTimedOut = false
    pauseWorkerGate = lateWorker ? DispatchSemaphore(value: 0) : nil
    pauseWaitSeconds = lateWorker ? 0.05 : 10
    defer { pauseWorkerGate = nil; pauseWaitSeconds = 10 }
    mkdl_debug_set_no_runtime(1)
    defer { mkdl_debug_set_no_runtime(0) }
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    mkdl_debug_hub_fake_device_arrive(101, 0)
    pauseCalls = 0
    transitionAnswer = -9
    mkdl_debug_hub_set_fake_op_pause(pauseInsideFakeOp)
    let walkedBefore = mkdl_debug_hub_counts(0)
    mkdl_debug_hub_fake_device_remove()
    mkdl_debug_hub_set_fake_op_pause(nil)
    let walked = mkdl_debug_hub_counts(0) - walkedBefore
    outcome.expect(pauseCalls == 1, "not exercised: the barrier inside the fake removal was reached \(pauseCalls) times, not once")
    // Round 11: the worker must have answered INSIDE the protected interval (the semaphore wait's own result), not just at some time.
    outcome.expect(!pauseTimedOut, "not exercised: the transition thread did not answer inside the protected interval (the wait timed out)")
    // Round 10: only the two real answers count (0: the lock was held, 1: it was free). -9 is the timeout: no answer, nothing proven.
    outcome.expect(transitionAnswer == 0 || transitionAnswer == 1, "not exercised: the transition thread answered \(transitionAnswer) (-9: no answer in time), not 0 or 1")
    if transitionAnswer == 1 { outcome.expect(false, "the fake removal was interrupted by a mode transition (the hub's lock was free after its mode check, answer 1)") }
    outcome.expect(walked == 0, "the fake removal walked \(walked) subscriber(s) of a hub that had left fake mode")
    return outcome
}

/// Round 9 (review 8, finding 8): the public mutation bit 2 must not lift the fake-mode guard while a live discovery is installed.
private func liveHubStaysUntouchedOutcome(mutation: Int32) -> Outcome {
    var outcome = Outcome()
    mkdl_debug_set_no_runtime(1)
    defer { mkdl_debug_set_no_runtime(0) }
    guard mkdl_debug_hub_simulate_live(1) == 0 else { return Outcome(problems: ["not exercised: the hub could not be marked live"]) }
    defer { _ = mkdl_debug_hub_simulate_live(0) }
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    defer { mkdl_debug_hub_set_fake_hook_mutation(0) }
    mkdl_debug_hub_hold_output(1)
    defer { mkdl_debug_hub_hold_output(0) }
    DLKEngineFakeArrivalCountedMode(1)
    defer { DLKEngineFakeArrivalCountedMode(0) }
    let walkedBefore = mkdl_debug_hub_counts(0)
    mkdl_debug_hub_fake_device_arrive(101, 0)
    let slot = DLKEngineFakeArrivalCurrentSlot()
    mkdl_debug_hub_fake_device_remove()
    let walked = mkdl_debug_hub_counts(0) - walkedBefore
    outcome.expect(slot == -1, "a fake arrival hook ran against a live hub: it took the fake device in slot \(slot)")
    outcome.expect(walked == 0, "a fake removal hook ran against a live hub: it looked at \(walked) subscriber(s)")
    return outcome
}

// MARK: Round 11 (review 10, finding 7): the hub owns the IUnknown it keys a device by

private func startCountingHost() -> Bool {
    hubArrivals = []
    removedIDs = []
    var table = mkdl_discovery_callbacks(context: nil, arrived: hubArrived, removed: hubRemovedRecording)
    return mkdl_discovery_start(&table) == 0
}

/// A is announced as 101; its last external reference goes away with no removal event (a silent pull); a new card B takes the first
/// free object, which sits at A's address. B's arrival reads all fail, then B is removed and its removal read gives 202. The host must
/// hear 202, B's own read (round 14: the hub keeps nothing of A). Slot count 0 means "free" in the counted fake; the removal must also
/// be the one event that arrived (a suppressed removal is not this defect).
private func reusedAddressOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    DLKEngineFakeArrivalCountedMode(1)
    defer {
        mkdl_debug_hub_fake_end()
        DLKEngineFakeArrivalCountedMode(0)
    }
    outcome.expect(startCountingHost(), "not exercised: the host did not start")
    defer { mkdl_discovery_stop() }
    mkdl_debug_hub_fake_device_arrive(101, 0)   // A
    outcome.expect(hubArrivals == [101] && DLKEngineFakeArrivalCurrentSlot() == 0,
                   "not exercised: A was announced as \(hubArrivals) from slot \(DLKEngineFakeArrivalCurrentSlot()), not [101] from slot 0")
    DLKEngineFakeArrivalReleaseOwn(0)            // A's last reference goes away; no removal event
    outcome.expect(DLKEngineFakeArrivalRefs(0) == 0, "not exercised: A's object still has \(DLKEngineFakeArrivalRefs(0)) reference(s)")
    mkdl_debug_hub_fake_device_arrive(202, 0b011)   // B: the arrival callback's and the snapshot's reads fail
    outcome.expect(hubArrivals == [101, 0] && DLKEngineFakeArrivalCurrentSlot() == 0, "not exercised: B was announced as \(hubArrivals) from slot \(DLKEngineFakeArrivalCurrentSlot()), not [101, 0] from A's slot 0")
    mkdl_debug_hub_fake_device_remove()
    outcome.expect(removedIDs.count == 1, "not exercised: \(removedIDs.count) removal event(s) reached the host, not 1")
    if removedIDs.count == 1 {
        outcome.expect(removedIDs == [202], "B was reported as A: the removal named \(removedIDs), not [202]")
    }
    return outcome
}

// MARK: Round 14: the hub keeps no record of what it announced; a removal reports its own read, else 0

/// A. The card announced 101 at arrival; the removal's own read (read 2) fails. The host hears 0, not the 101 of the arrival.
private func ownReadFailsOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    outcome.expect(startCountingHost(), "not exercised: the host did not start")
    defer { mkdl_discovery_stop() }
    mkdl_debug_hub_fake_device_arrive(101, 1 << 2)
    outcome.expect(hubArrivals == [101], "not exercised: the arrival announced \(hubArrivals), not [101]")
    mkdl_debug_hub_fake_device_remove()
    outcome.expect(removedIDs.count == 1, "not exercised: \(removedIDs.count) removal event(s) reached the host, not 1")
    if removedIDs.count == 1 { outcome.expect(removedIDs == [0], "a removal whose own read failed named \(removedIDs), not [0] (the arrival's ID came from a record)") }
    return outcome
}

/// B. The removal's own read answers 202 although the arrival announced 101: the host hears 202.
private func ownReadDiffersOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    outcome.expect(startCountingHost(), "not exercised: the host did not start")
    defer { mkdl_discovery_stop() }
    mkdl_debug_hub_fake_device_arrive(101, 0)
    outcome.expect(hubArrivals == [101], "not exercised: the arrival announced \(hubArrivals), not [101]")
    mkdl_debug_hub_fake_device_set_id(202)
    mkdl_debug_hub_fake_device_remove()
    outcome.expect(removedIDs.count == 1, "not exercised: \(removedIDs.count) removal event(s) reached the host, not 1")
    if removedIDs.count == 1 { outcome.expect(removedIDs == [202], "the removal named \(removedIDs), not its own read [202] (the arrival's 101 came from a record)") }
    return outcome
}

/// C. Codex review 13, finding 2. P and Q (two objects, two COM identities) both announced 101 and Q's output is open under 101. A
/// delayed removal through P whose read fails reports 0 and must not mark Q's output gone. A removal through Q whose read answers 101
/// does mark it (the probe can fire).
private func lateRemovalSparesLiveOutputOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    DLKEngineFakeArrivalCountedMode(1)
    defer {
        _ = mkdl_debug_hub_probe_output(0, -1)
        mkdl_debug_hub_fake_end()
        DLKEngineFakeArrivalCountedMode(0)
    }
    outcome.expect(startCountingHost(), "not exercised: the host did not start")
    defer { mkdl_discovery_stop() }
    mkdl_debug_hub_fake_device_arrive(101, 1 << 2)   // P, slot 0: its removal read fails
    mkdl_debug_hub_fake_device_arrive(101, 0)        // Q, slot 1: the card's new object
    outcome.expect(hubArrivals == [101, 101] && DLKEngineFakeArrivalCurrentSlot() == 1, "not exercised: P and Q announced \(hubArrivals), the last from slot \(DLKEngineFakeArrivalCurrentSlot()), not [101, 101] and 1")
    outcome.expect(mkdl_debug_hub_probe_output(101, -1) == 1 && mkdl_debug_hub_counts(3) == 1, "not exercised: Q's output was not subscribed")
    outcome.expect(DLKEngineFakeArrivalSelect(0) == 1 && DLKEngineFakeArrivalCurrentSlot() == 0, "not exercised: P (slot 0) could not be selected for its removal")
    mkdl_debug_hub_fake_device_remove()
    outcome.expect(removedIDs.count == 1, "not exercised: \(removedIDs.count) removal event(s) reached the host, not 1")
    if removedIDs.count == 1 { outcome.expect(removedIDs == [0], "the removal through P named \(removedIDs), not [0]") }
    outcome.expect(mkdl_debug_hub_probe_output_gone() == 0, "the removal through P marked the output of the live object Q gone")
    outcome.expect(DLKEngineFakeArrivalSelect(1) == 1, "not exercised: Q (slot 1) could not be selected")
    mkdl_debug_hub_fake_device_remove()
    outcome.expect(mkdl_debug_hub_probe_output_gone() == 1, "not exercised: a removal through Q whose read answers 101 did not mark Q's output gone")
    return outcome
}

/// D. The hub retains no device object: after three arrivals (one before the host, two with it) and a replay, counts(2) and counts(10)
/// are 0 and every counted object holds only the card's own reference (every reference the hub took was released before its
/// callback returned).
private func hubRetainsNothingOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    DLKEngineFakeArrivalCountedMode(1)
    defer {
        mkdl_debug_hub_fake_end()
        DLKEngineFakeArrivalCountedMode(0)
    }
    mkdl_debug_hub_fake_device_arrive(101, 0)   // slot 0, no host yet
    outcome.expect(startCountingHost(), "not exercised: the host did not start")   // the replay announces slot 0
    defer { mkdl_discovery_stop() }
    mkdl_debug_hub_fake_device_arrive(102, 0)   // slot 1
    mkdl_debug_hub_fake_device_arrive(103, 0)   // slot 2
    outcome.expect(hubArrivals == [101, 102, 103] && DLKEngineFakeArrivalCurrentSlot() == 2, "not exercised: the host heard \(hubArrivals), the last from slot \(DLKEngineFakeArrivalCurrentSlot()), not [101, 102, 103] and 2")
    let held = (0..<3).map { DLKEngineFakeArrivalRefs(Int32($0)) }
    outcome.expect(held == [1, 1, 1], "the objects hold \(held) reference(s), not [1, 1, 1] (the card's own only): the hub kept a reference")
    let counted = mkdl_debug_hub_counts(2)
    let records = mkdl_debug_hub_counts(10)
    outcome.expect(counted == 0 && records == 0, "the hub retains \(counted) object(s) and keeps \(records) record(s), not 0 and 0")
    return outcome
}

/// E. A removal whose read failed still marks the output of the SAME card gone: the removal's object and the output's device share
/// one COM identity (the fake arrival device is the same card as the fake iterator's device 0). Mutation 128 (NEGATIVE CONTROL): the
/// identity is the raw address and does not match.
private func comIdentityMatchesOutputOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    DLKEngineSnapshotFakeIteratorBegin(1, 0, -1)
    defer {
        _ = mkdl_debug_hub_probe_output(0, -1)
        DLKEngineSnapshotFakeIteratorEnd()
    }
    mkdl_debug_hub_fake_device_same_card_as_iterator(0)
    outcome.expect(startCountingHost(), "not exercised: the host did not start")
    defer { mkdl_discovery_stop() }
    outcome.expect(mkdl_debug_hub_probe_output(101, 0) == 1 && mkdl_debug_hub_counts(3) == 1, "not exercised: the output of the iterator's device 0 was not subscribed (subscribers \(mkdl_debug_hub_counts(3)))")
    mkdl_debug_hub_fake_device_arrive(7, 1 << 2)   // another ID, its removal read fails: only the COM identity can match
    mkdl_debug_hub_fake_device_remove()
    outcome.expect(removedIDs == [0], "not exercised: the removal named \(removedIDs), not [0]")
    outcome.expect(mkdl_debug_hub_probe_output_gone() == 1, "the removal through another interface object of the same card did not mark its output gone (no COM identity match)")
    return outcome
}

// MARK: Round 11 (review 10, finding 8): one process-wide latch instead of per-hook guards

/// The latch's transitions on LOCAL latches (nothing of the process is touched): whichever of check mode and real is asked first
/// wins, the other is refused for good, a repeated ask of the winner is granted, and the order of asks cannot change that. Both orders
/// are every interleaving of two compare-and-swap requests. Mutation 4096 (NEGATIVE CONTROL) is a latch without compare-and-swap.
private func latchTransitionsOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    defer { mkdl_debug_hub_set_fake_hook_mutation(0) }
    // asks: 0 check mode, 1 real. Expected: the first ask's mode wins; answers 1 for it, 0 for the other.
    let cases: [(name: String, asks: [Int32])] = [
        ("check, then real", [0, 1]), ("real, then check", [1, 0]), ("check, check", [0, 0]), ("real, real", [1, 1]),
        ("check, real, check, real", [0, 1, 0, 1]), ("real, check, real, check", [1, 0, 1, 0]),
    ]
    for item in cases {
        guard let latch = mkdl_debug_latch_create() else { outcome.expect(false, "not exercised: no latch"); continue }
        defer { mkdl_debug_latch_destroy(latch) }
        let first = item.asks[0]
        let answers = item.asks.map { mkdl_debug_latch_enter(latch, $0) }
        let expected = item.asks.map { $0 == first ? Int32(1) : Int32(0) }
        let state = mkdl_debug_latch_state(latch)
        outcome.expect(answers == expected && state == first + 1,
                       "latch asked (\(item.name)) answered \(answers) in state \(state), not \(expected) in state \(first + 1): the later request won")
    }
    // Two threads ask at once, check against real: exactly one wins, and the state is the winner's.
    final class Race: @unchecked Sendable { var a: Int32 = -1; var b: Int32 = -1 }
    var bothWon = 0, noneWon = 0, wrongState = 0
    for _ in 0..<200 {
        guard let latch = mkdl_debug_latch_create() else { break }
        let race = Race()
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            if i == 0 { race.a = mkdl_debug_latch_enter(latch, 0) } else { race.b = mkdl_debug_latch_enter(latch, 1) }
        }
        let state = mkdl_debug_latch_state(latch)
        if race.a == 1 && race.b == 1 { bothWon += 1 }
        else if race.a == 0 && race.b == 0 { noneWon += 1 }
        else if (race.a == 1 && state != 1) || (race.b == 1 && state != 2) { wrongState += 1 }
        mkdl_debug_latch_destroy(latch)
    }
    outcome.expect(bothWon == 0, "check mode and real were BOTH granted in \(bothWon) race(s): the later request won")
    outcome.expect(noneWon == 0 && wrongState == 0, "a race left no winner (\(noneWon)) or a state that is not the winner's (\(wrongState))")
    return outcome
}

/// The process is in check mode here (every earlier check used a hook): asking whether a REAL discovery may be installed answers
/// "refused" without any SDK call. Mutation 8192 (NEGATIVE CONTROL): the install does not consult the latch.
private func installGateOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    defer { mkdl_debug_hub_set_fake_hook_mutation(0) }
    outcome.expect(mkdl_debug_latch_process_state() == 1, "not exercised: the process latch is \(mkdl_debug_latch_process_state()), not check mode (1)")
    let gate = mkdl_debug_hub_real_install_gate()
    outcome.expect(gate == 1, "a real discovery would be installed in a process whose latch is in check mode (gate \(gate), not 1)")
    return outcome
}

// MARK: Round 12 (review 11): the counted fake and the hub lock

nonisolated(unsafe) private var lockHeldInCallback: Int32 = -1
private let hubArrivedProbeLock: @convention(c) (UnsafeMutableRawPointer?, Int64, UnsafePointer<CChar>?) -> Void = { _, _, _ in
    lockHeldInCallback = mkdl_debug_hub_lock_held()
}

/// The hub's lock is held while a host callback runs (the thread that arrives holds it) and by no thread otherwise.
private func lockHeldOutcome() -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    defer { mkdl_debug_hub_fake_end() }
    lockHeldInCallback = -1
    var table = mkdl_discovery_callbacks(context: nil, arrived: hubArrivedProbeLock, removed: hubRemoved)
    outcome.expect(mkdl_discovery_start(&table) == 0, "not exercised: the host did not start")
    defer { mkdl_discovery_stop() }
    outcome.expect(mkdl_debug_hub_lock_held() == 0, "not exercised: the check's own thread holds the hub's lock")
    mkdl_debug_hub_fake_device_arrive(101, 0)
    outcome.expect(lockHeldInCallback == 1, "the hub's lock was not held inside the host's arrival callback (probe answered \(lockHeldInCallback))")
    outcome.expect(mkdl_debug_hub_lock_held() == 0, "the hub's lock is still held after the arrival returned")
    return outcome
}

/// A 41st counted arrival while all 40 slots are owned must not reuse an owned slot or reset its count: it is not announced.
/// Mutation DLK_SNAPSHOT_MUTATION_FAKE_REUSES_OWNED_SLOT (NEGATIVE CONTROL): the old reuse of the last slot.
private func ownedSlotsOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard mkdl_debug_hub_fake_begin() == 0 else { return Outcome(problems: ["a real discovery is installed; the check cannot run"]) }
    DLKEngineFakeArrivalCountedMode(1)
    defer {
        DLKEngineSnapshotSetMutation(0)
        mkdl_debug_hub_fake_end()
        DLKEngineFakeArrivalCountedMode(0)
    }
    outcome.expect(startCountingHost(), "not exercised: the host did not start")
    defer { mkdl_discovery_stop() }
    let ids = (0..<40).map { Int64(101 + $0) }
    for id in ids { mkdl_debug_hub_fake_device_arrive(id, 0) }   // slots 0...39: the card's own reference each
    let before = (0..<40).map { DLKEngineFakeArrivalRefs(Int32($0)) }
    let wantBefore = [Int32](repeating: 1, count: 40)
    outcome.expect(before == wantBefore && hubArrivals == ids, "not exercised: the counts are \(before) and the host heard \(hubArrivals.count) arrival(s), not \(wantBefore) and \(ids.count)")
    DLKEngineSnapshotSetMutation(mutation)
    mkdl_debug_hub_fake_device_arrive(999, 0)
    let after = (0..<40).map { DLKEngineFakeArrivalRefs(Int32($0)) }
    outcome.expect(after == before, "a 41st arrival with every slot owned changed the counts from \(before) to \(after)")
    outcome.expect(hubArrivals == ids, "a 41st arrival with every slot owned was announced: the host heard \(hubArrivals.count) arrival(s), the last \(hubArrivals.last ?? -1)")
    return outcome
}

/// The REAL install path (mkdl_discovery_start -> Hub::install) in a check-mode process is refused with MKDL_E_BAD_STATE and counts no
/// install. The process is told never to call the SDK first, so the check cannot create a real discovery even if the gate were gone.
/// Mutation 8192 (NEGATIVE CONTROL): the install does not consult the latch.
private func installPathGateOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    outcome.expect(mkdl_debug_latch_process_state() == 1, "not exercised: the process latch is \(mkdl_debug_latch_process_state()), not check mode (1)")
    outcome.expect(mkdl_debug_hub_counts(6) == 0 && mkdl_debug_hub_counts(4) == 0 && mkdl_debug_get_no_runtime() == 0,
                   "not exercised: fake mode \(mkdl_debug_hub_counts(6)), installed \(mkdl_debug_hub_counts(4)), runtime switch \(mkdl_debug_get_no_runtime())")
    mkdl_debug_hub_forbid_sdk_discovery()
    mkdl_debug_hub_set_fake_hook_mutation(mutation)
    defer { mkdl_debug_hub_set_fake_hook_mutation(0) }
    let installsBefore = mkdl_debug_hub_installs()
    var table = mkdl_discovery_callbacks(context: nil, arrived: hubArrived, removed: hubRemoved)
    let result = mkdl_discovery_start(&table)
    if result == 0 { mkdl_discovery_stop() }
    outcome.expect(result == Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), "the install path answered \(result) in a check-mode process, not MKDL_E_BAD_STATE (the gate in Hub::install is gone)")
    outcome.expect(mkdl_debug_hub_installs() == installsBefore, "the install path counted \(mkdl_debug_hub_installs() - installsBefore) install(s) past the gate")
    return outcome
}

/// The hooks the child process calls, in the order it reports them (see runHubLatchChildIfRequested).
private let latchHookNames = [
    "mkdl_debug_set_no_runtime", "mkdl_debug_hub_simulate_live", "mkdl_debug_hub_fake_begin", "mkdl_debug_hub_cycle_output",
    "mkdl_debug_hub_hold_output", "mkdl_debug_hub_fake_attach", "mkdl_debug_hub_fail_next_install", "mkdl_debug_hub_set_install_mutation",
    "mkdl_debug_hub_set_replay_mutation", "mkdl_debug_hub_set_mutation", "mkdl_debug_hub_set_fake_hook_mutation",
    "mkdl_debug_hub_fake_device_same_card_as_iterator", "mkdl_debug_hub_fake_device_set_id", "DLKEngineSnapshotSetMutation",
    "DLKEngineFakeArrivalSelect",
    "DLKEngineSnapshotFakeIteratorBegin", "mkdl_debug_hub_set_fake_op_pause", "mkdl_debug_hub_fake_device_arrive",
    "DLKEngineFakeArrivalCountedMode", "mkdl_debug_hub_fake_device_remove", "mkdl_debug_hub_probe_output", "mkdl_debug_hub_fake_end", "mkdl_debug_hub_try_end_fake",
]

private struct LatchChildReport {
    var ran = false
    var effects: [String: Bool] = [:]
    var marked: Int32?
    var state: Int32?
    var gate: Int32?
}

/// Runs this check binary again as a child that calls every hook once. `real`: the child first marks ITS process real (an
/// append-only entry that can only restrict, and that also forbids any SDK discovery in that process); otherwise it stays in check
/// mode. No card, no Desktop Video call, no real discovery.
private func runLatchChild(real: Bool) -> LatchChildReport {
    var report = LatchChildReport()
    let process = Process()
    process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = [real ? "--hub-latch-child=real" : "--hub-latch-child=check"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return report }
    DispatchQueue.global().asyncAfter(deadline: .now() + 120) { if process.isRunning { process.terminate() } }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    report.ran = process.terminationStatus == 0
    for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
        let words = line.split(separator: " ").map(String.init)
        if words.count == 3, words[0] == "effect" { report.effects[words[1]] = words[2] == "1" }
        else if words.count == 2, words[0] == "marked" { report.marked = Int32(words[1]) }
        else if words.count == 2, words[0] == "state" { report.state = Int32(words[1]) }
        else if words.count == 2, words[0] == "gate" { report.gate = Int32(words[1]) }
    }
    return report
}

/// Judges a child's report against the rule of a real process: every hook is a no-op, the latch is real, a real install is allowed
/// (it is the real one). Applied to the check-mode child it is the NEGATIVE CONTROL: every hook acts there.
private func judgeNoOpChild(_ report: LatchChildReport, real: Bool) -> Outcome {
    var outcome = Outcome()
    outcome.expect(report.ran, "not exercised: the child process did not run to its end")
    for name in latchHookNames {
        guard let acted = report.effects[name] else { outcome.expect(false, "not exercised: the child did not report \(name)"); continue }
        outcome.expect(!acted, "\(name) acted")
    }
    if real {
        outcome.expect(report.marked == 1 && report.state == 2 && report.gate == 0,
                       "not exercised: the real child reported marked \(String(describing: report.marked)), latch \(String(describing: report.state)), gate \(String(describing: report.gate)), not 1, 2, 0")
    }
    return outcome
}

/// The check-mode child proves each probe can see its hook act: without this the real child's "no-op" would prove nothing.
private func checkChildActsOutcome(_ report: LatchChildReport) -> Outcome {
    var outcome = Outcome()
    outcome.expect(report.ran, "not exercised: the child process did not run to its end")
    for name in latchHookNames {
        guard let acted = report.effects[name] else { outcome.expect(false, "not exercised: the child did not report \(name)"); continue }
        outcome.expect(acted, "not exercised: \(name) had no effect even in check mode")
    }
    outcome.expect(report.state == 1 && report.gate == 1, "not exercised: the check child reported latch \(String(describing: report.state)), gate \(String(describing: report.gate)), not 1, 1")
    return outcome
}

nonisolated(unsafe) private var childPauseCalls = 0
private let childPause: @convention(c) () -> Void = { childPauseCalls += 1 }

/// Entry of the child process (called first thing in main.swift). With the argument `--hub-latch-child=real|check` it calls every hub
/// debug hook once and prints whether each had an effect, then exits; without it, it returns at once.
func runHubLatchChildIfRequested() {
    guard let argument = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--hub-latch-child=") }) else { return }
    setvbuf(stdout, nil, _IOLBF, 0)
    let real = argument.hasSuffix("real")
    func effect(_ name: String, _ happened: Bool) { print("effect \(name) \(happened ? 1 : 0)") }
    if real { print("marked \(mkdl_debug_latch_mark_process_real())") }
    mkdl_debug_set_no_runtime(1)
    effect("mkdl_debug_set_no_runtime", mkdl_debug_get_no_runtime() == 1)
    effect("mkdl_debug_hub_simulate_live", mkdl_debug_hub_simulate_live(1) == 0)
    _ = mkdl_debug_hub_simulate_live(0)
    mkdl_debug_set_no_runtime(0)
    effect("mkdl_debug_hub_fake_begin", mkdl_debug_hub_fake_begin() == 0 && mkdl_debug_hub_counts(6) == 1)
    mkdl_debug_hub_cycle_output()
    effect("mkdl_debug_hub_cycle_output", mkdl_debug_hub_installs() == 1)
    mkdl_debug_hub_hold_output(1)
    effect("mkdl_debug_hub_hold_output", mkdl_debug_hub_counts(3) == 1)
    mkdl_debug_hub_fake_attach(5)
    effect("mkdl_debug_hub_fake_attach", mkdl_debug_hub_counts(5) == 1)
    mkdl_debug_hub_fail_next_install()
    effect("mkdl_debug_hub_fail_next_install", mkdl_debug_hub_counts(7) & 16 != 0)
    mkdl_debug_hub_set_install_mutation(1)
    effect("mkdl_debug_hub_set_install_mutation", mkdl_debug_hub_counts(7) & 4 != 0)
    mkdl_debug_hub_set_replay_mutation(1)
    effect("mkdl_debug_hub_set_replay_mutation", mkdl_debug_hub_counts(7) & 8 != 0)
    mkdl_debug_hub_set_mutation(1, 1)
    effect("mkdl_debug_hub_set_mutation", mkdl_debug_hub_counts(7) & 3 == 3)
    mkdl_debug_hub_set_mutation(0, 0)
    mkdl_debug_hub_set_install_mutation(0)
    mkdl_debug_hub_set_replay_mutation(0)
    mkdl_debug_hub_set_fake_hook_mutation(256)
    effect("mkdl_debug_hub_set_fake_hook_mutation", mkdl_debug_hub_counts(8) == 256)
    mkdl_debug_hub_set_fake_hook_mutation(0)
    mkdl_debug_hub_fake_device_same_card_as_iterator(0)
    effect("mkdl_debug_hub_fake_device_same_card_as_iterator", DLKEngineSnapshotDebugState(3) == 1)
    mkdl_debug_hub_fake_device_same_card_as_iterator(-1)
    mkdl_debug_hub_fake_device_set_id(777)
    effect("mkdl_debug_hub_fake_device_set_id", DLKEngineSnapshotDebugState(2) == 777)
    DLKEngineSnapshotSetMutation(16)
    effect("DLKEngineSnapshotSetMutation", DLKEngineSnapshotDebugState(0) == 16)
    DLKEngineSnapshotSetMutation(0)
    DLKEngineSnapshotFakeIteratorBegin(1, 0, -1)
    effect("DLKEngineSnapshotFakeIteratorBegin", DLKEngineSnapshotDebugState(1) == 1)
    DLKEngineSnapshotFakeIteratorEnd()
    DLKEngineFakeArrivalCountedMode(1)
    mkdl_debug_hub_set_fake_op_pause(childPause)
    mkdl_debug_hub_fake_device_arrive(101, 0)
    effect("mkdl_debug_hub_set_fake_op_pause", childPauseCalls == 1)
    effect("mkdl_debug_hub_fake_device_arrive", DLKEngineSnapshotDebugState(2) == 101)   // the arrival device now answers 101
    effect("DLKEngineFakeArrivalCountedMode", DLKEngineFakeArrivalCurrentSlot() >= 0)
    mkdl_debug_hub_set_fake_op_pause(nil)
    mkdl_debug_hub_fake_device_arrive(102, 0)   // a second object, slot 1
    effect("DLKEngineFakeArrivalSelect", DLKEngineFakeArrivalSelect(0) == 1 && DLKEngineFakeArrivalCurrentSlot() == 0)
    let walkedBefore = mkdl_debug_hub_counts(0)
    mkdl_debug_hub_fake_device_remove()
    effect("mkdl_debug_hub_fake_device_remove", mkdl_debug_hub_counts(0) == walkedBefore + 1)   // the removal looked at the held stand-in
    effect("mkdl_debug_hub_probe_output", mkdl_debug_hub_probe_output(101, -1) == 1 && mkdl_debug_hub_probe_output_gone() == 0)
    _ = mkdl_debug_hub_probe_output(0, -1)
    mkdl_debug_hub_hold_output(0)
    let wasFake = mkdl_debug_hub_counts(6) == 1
    mkdl_debug_hub_fake_end()
    effect("mkdl_debug_hub_fake_end", wasFake && mkdl_debug_hub_counts(6) == 0)
    _ = mkdl_debug_hub_fake_begin()
    mkdl_debug_set_no_runtime(1)
    effect("mkdl_debug_hub_try_end_fake", mkdl_debug_hub_try_end_fake() == 1)
    print("state \(mkdl_debug_latch_process_state())")
    print("gate \(mkdl_debug_hub_real_install_gate())")
    exit(0)
}

func runHubChecks() {
    section("Hot-plug hub (v0.2.0): one discovery for the process, a late host hears the attached devices")
    mkdl_debug_set_no_runtime(0)
    var good = installOnceOutcome()
    check("the discovery is installed once and kept, through output cycles and a host start and stop", good.ok, detail: good.reason)
    good = lateHostOutcome()
    check("a host started while the discovery is installed hears every attached device, at each start", good.ok, detail: good.reason)
    mkdl_debug_hub_set_mutation(1, 0)
    var bad = installOnceOutcome()
    negativeControl("a hub that uninstalls the discovery whenever it is idle (before v0.2.0)", caught: bridgeControlCaught(bad, "the discovery was installed"), reason: bad.reason)
    mkdl_debug_hub_set_mutation(0, 1)
    bad = lateHostOutcome()
    negativeControl("a hub that does not replay attached devices to a late host (before v0.2.0)", caught: bridgeControlCaught(bad, "a host started after the discovery heard"), reason: bad.reason)
    mkdl_debug_hub_set_mutation(0, 0)

    good = failedInstallOutcome()
    check("a failed InstallDeviceNotifications is retried by the next subscribe or host start", good.ok, detail: good.reason)
    mkdl_debug_hub_set_install_mutation(1)
    bad = failedInstallOutcome()
    mkdl_debug_hub_set_install_mutation(0)
    negativeControl("a hub that keeps a failed install marked as installed (hot-plug off for the process)", caught: bridgeControlCaught(bad, "after a failed install"), reason: bad.reason)
    mkdl_debug_hub_set_replay_mutation(1)
    bad = stopDuringReplayOutcome()
    mkdl_debug_hub_set_replay_mutation(0)
    negativeControl("a replay that does not re-check the host between arrivals", caught: bridgeControlCaught(bad, "a host that stopped itself in its first arrival heard"), reason: bad.reason)
    good = stopDuringReplayOutcome()
    check("a host handler that stops the discovery during the replay ends it: exactly one arrival, no crash", good.ok, detail: good.reason)

    good = fakeHooksOutsideFakeOutcome()
    check("the fake arrival and removal hooks do nothing outside fake mode (a live hub and its outputs are not touched)", good.ok, detail: good.reason)
    bad = fakeHooksOutsideFakeOutcome(mutation: 2)
    negativeControl("fake hooks that run outside fake mode (before round 8)", caught: bridgeControlCaught(bad, "outside fake mode"), reason: bad.reason)
    good = standInNotReadOutcome()
    check("the fake removal does not read the held stand-in output as an Output", good.ok, detail: good.reason)
    bad = standInNotReadOutcome(mutation: 1)
    negativeControl("a fake removal that reads the stand-in output as an Output (before round 8)", caught: bridgeControlCaught(bad, "read the stand-in output"), reason: bad.reason)

    // Round 9 (review 8, findings 7 and 8).
    good = stopBeforeNextReadOutcome()
    check("a replay whose host stopped inside an arrival does not read or announce the next device", good.ok, detail: good.reason)
    bad = stopBeforeNextReadOutcome(mutation: 4)
    negativeControl("a replay that reads the next device before it checks that the host still listens (before round 9)", caught: bridgeControlCaught(bad, "READ the next device"), reason: bad.reason)
    good = fakeOpNotInterruptedOutcome()
    check("a fake hook holds the hub's lock from its mode check on: no mode transition lands inside it", good.ok, detail: good.reason)
    bad = fakeOpNotInterruptedOutcome(mutation: 16)
    negativeControl("fake hooks that check the mode before they take the hub's lock (before round 9)", caught: bridgeControlCaught(bad, "interrupted by a mode transition"), reason: bad.reason)
    good = liveHubStaysUntouchedOutcome(mutation: 2)
    check("the public hook mutation (bit 2) does not lift the fake-mode guard while a live discovery is installed", good.ok, detail: good.reason)
    bad = liveHubStaysUntouchedOutcome(mutation: 2 | 32)
    negativeControl("a hook mutation that lifts the guard against a live discovery (before round 9)", caught: bridgeControlCaught(bad, "against a live hub"), reason: bad.reason)

    // Round 10 follow-up (review 10, "Hub controls"): a transition worker that answers after the protected interval proves nothing.
    let late = fakeOpNotInterruptedOutcome(lateWorker: true)
    check("a transition worker that answers after the protected interval is not proof: the check reports it as not exercised",
          late.problems.contains { $0.contains("not exercised") && $0.contains("did not answer inside the protected interval") }, detail: late.reason)

    // Round 11 (review 10, finding 7), round 14: the removal's own read decides, whatever object sat at the address before.
    good = reusedAddressOutcome()
    check("a card whose object was freed and whose address a new card takes is reported under the new card's own read (202), not the old card's ID", good.ok, detail: good.reason)
    // Round 11 (review 10, finding 8): one process-wide latch.
    good = latchTransitionsOutcome()
    check("the hub latch: the first of check mode and real wins, the other is refused for good, in every order and under a race", good.ok, detail: good.reason)
    bad = latchTransitionsOutcome(mutation: 4096)
    negativeControl("a latch without compare-and-swap (the later request wins)", caught: bridgeControlCaught(bad, "the later request won"), reason: bad.reason)
    good = installGateOutcome()
    check("a process whose latch is in check mode never installs a real discovery (the install gate refuses)", good.ok, detail: good.reason)
    bad = installGateOutcome(mutation: 8192)
    negativeControl("an install that does not consult the latch", caught: bridgeControlCaught(bad, "a real discovery would be installed"), reason: bad.reason)
    good = installPathGateOutcome()
    check("the real install path (mkdl_discovery_start) in a check-mode process is refused with MKDL_E_BAD_STATE and installs nothing", good.ok, detail: good.reason)
    bad = installPathGateOutcome(mutation: 8192)
    negativeControl("an install path that does not consult the latch (Hub::install without its gate)", caught: bridgeControlCaught(bad, "the gate in Hub::install is gone"), reason: bad.reason)

    good = lockHeldOutcome()
    check("the hub's lock is held by the thread that runs a host callback and by no thread outside it (the probe the lock-order checks rely on)", good.ok, detail: good.reason)
    good = ownedSlotsOutcome()
    check("a counted fake arrival with every slot owned reuses no slot and resets no count", good.ok, detail: good.reason)
    bad = ownedSlotsOutcome(mutation: Int32(DLK_SNAPSHOT_MUTATION_FAKE_REUSES_OWNED_SLOT))
    negativeControl("a counted fake that reuses an owned slot", caught: bridgeControlCaught(bad, "a 41st arrival with every slot owned"), reason: bad.reason)
    // Round 14 (MK's decision): the hub keeps no record; a removal reports its own read, else 0.
    good = ownReadFailsOutcome()
    check("a removal whose own read fails reports 0 even though its arrival announced 101 (round 14: no hub memory)", good.ok, detail: good.reason)
    good = ownReadDiffersOutcome()
    check("a removal whose own read answers 202 reports 202, not the 101 its arrival announced (round 14: no hub memory)", good.ok, detail: good.reason)
    good = lateRemovalSparesLiveOutputOutcome()
    check("a delayed removal through the old object P whose read fails reports 0 and does not mark the live object Q's output gone (both announced 101)", good.ok, detail: good.reason)
    good = hubRetainsNothingOutcome()
    check("the hub retains no device object after arrivals and a replay: counts are 0 and every counted object holds only the card's own reference", good.ok, detail: good.reason)
    good = comIdentityMatchesOutputOutcome()
    check("a removal whose read failed still marks the output of the same card gone (COM identity of the removal's object and the output's device)", good.ok, detail: good.reason)
    bad = comIdentityMatchesOutputOutcome(mutation: 128)
    negativeControl("an output match by the raw interface address (before round 10)", caught: bridgeControlCaught(bad, "no COM identity match"), reason: bad.reason)
    let realChild = runLatchChild(real: true)
    let checkChild = runLatchChild(real: false)
    good = checkChildActsOutcome(checkChild)
    check("in a check-mode process every hub debug hook acts (the probes see each hook's effect)", good.ok, detail: good.reason)
    good = judgeNoOpChild(realChild, real: true)
    check("in a process marked real every hub debug hook is a no-op, and no SDK discovery can be created", good.ok, detail: good.reason)
    bad = judgeNoOpChild(checkChild, real: false)
    negativeControl("hooks that act whatever the latch says (the check-mode child, judged by the real rule)",
                    caught: latchHookNames.allSatisfy { bridgeControlCaught(bad, "\($0) acted") }, reason: bad.reason)
}
