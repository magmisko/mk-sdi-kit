import DeckLinkKitCore
import DeckLinkKitProbes
import Foundation

// v0.2.0: the capture (input) frame pool, over the bridge's detached input (no card). MK Wall T94, 2026-11-22: with the old default of 12
// buffers the driver's AllocateVideoBuffer was refused once per frame at 1080p60/50 while capture itself worked (the driver keeps D
// buffers queued ahead, the owner holds one or two more, and 12 is not enough), and a re-enable with the old enable's buffers still
// queued failed with E_OUTOFMEMORY 0x80000002. D is MODELLED here (mkdl_input_debug_simulate_driver: the driver keeps `lookAhead`
// buffers queued); the card measurement decides the real D and may change the default size. The check proves the code reacts to a
// modelled D, not what the driver does.

private let format2vuy: UInt32 = 0x3276_7579   // bmdFormat8BitYUV
private let formatV210: UInt32 = 0x7632_3130   // bmdFormat10BitYUV
private let formatBGRA: UInt32 = 0x4247_5241   // bmdFormat8BitBGRA

/// The owner of the input, as MK Wall is: it keeps the newest `keep` delivered pictures and gives the older ones back when the driver
/// asks for a buffer and none is free (the `reclaim` callback).
private final class OwnerModel {
    var input: OpaquePointer?
    var keep: Int
    var delivered: [(generation: Int32, index: Int32)] = []
    var poolChanges = 0
    var usableFrames = 0   // frames that carried a picture in a pool buffer (poolIndex >= 0), unlike counters.framesDelivered
    var retiredSeen = false   // a frame came with a generation older than the current one (sticky: the delivered list is trimmed)
    var closeIn = 0        // the next callback of this kind calls mkdl_input_close once: 1 frame, 2 reclaim, 3 poolChanged (0: none)
    var closeAttempts = 0
    var frameHook: (() -> Void)?         // runs inside the frame callback, before the picture is recorded (nested-callback checks)
    var poolChangedHook: (() -> Void)?   // runs inside the poolChanged callback
    init(keep: Int) { self.keep = keep }
}

private let ownerFrame: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<mkdl_input_frame_info>?) -> Void = { context, info in
    guard let context, let info else { return }
    let owner = Unmanaged<OwnerModel>.fromOpaque(context).takeUnretainedValue()
    if owner.closeIn == 1 { owner.closeIn = 0; owner.closeAttempts += 1; mkdl_input_close(owner.input) }
    if let hook = owner.frameHook { owner.frameHook = nil; hook() }
    if info.pointee.poolIndex >= 0 {
        owner.usableFrames += 1
        owner.delivered.append((info.pointee.generation, info.pointee.poolIndex))
        if info.pointee.generation < mkdl_input_pool_generation(owner.input) { owner.retiredSeen = true }
    }
}
private let ownerReclaim: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
    guard let context else { return }
    let owner = Unmanaged<OwnerModel>.fromOpaque(context).takeUnretainedValue()
    if owner.closeIn == 2 { owner.closeIn = 0; owner.closeAttempts += 1; mkdl_input_close(owner.input) }
    guard owner.delivered.count > owner.keep else { return }
    for old in owner.delivered.dropLast(owner.keep) { mkdl_input_buffer_release(owner.input, old.generation, old.index) }
    owner.delivered = Array(owner.delivered.suffix(owner.keep))
}
private let ownerPoolChanged: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
    guard let context else { return }
    let owner = Unmanaged<OwnerModel>.fromOpaque(context).takeUnretainedValue()
    owner.poolChanges += 1
    if owner.closeIn == 3 { owner.closeIn = 0; owner.closeAttempts += 1; mkdl_input_close(owner.input) }
    if let hook = owner.poolChangedHook { owner.poolChangedHook = nil; hook() }
    owner.delivered.removeAll()
}

/// One detached input with an owner. `poolSize` nil: the default; `mutation` 0: none.
private final class InputRig {
    var input: OpaquePointer?
    let owner: OwnerModel
    init?(keep: Int, poolSize: Int32? = nil, mutation: Int32 = 0, width: Int32 = 1920, height: Int32 = 1080) {
        owner = OwnerModel(keep: keep)
        var made: OpaquePointer?
        guard mkdl_input_open_detached(&made) == 0, let made else { return nil }
        input = made
        owner.input = made
        mkdl_input_debug_set_mode(made, width, height, 1, 50, 0x7072_6F67)
        var callbacks = mkdl_input_callbacks(context: Unmanaged.passUnretained(owner).toOpaque(), frame: ownerFrame, formatChanged: nil,
                                             reclaim: ownerReclaim, poolChanged: ownerPoolChanged)
        mkdl_input_set_callbacks(made, &callbacks)
        if let poolSize { mkdl_input_set_pool_size(made, poolSize) }
        mkdl_input_set_mutation(made, mutation)   // before the first enable: mutation 6 binds the pools made after it
    }
    var counters: mkdl_input_counters {
        var value = mkdl_input_counters()
        mkdl_input_counters_get(input, &value)
        return value
    }
    func enable(pixelFormat: UInt32 = format2vuy) -> Int32 { mkdl_input_enable(input, 0, pixelFormat, 0, 2) }
    func close() {
        mkdl_input_close(input)
        input = nil
    }
}

/// A steady capture: the driver keeps `lookAhead` buffers queued, the owner keeps `keep` pictures, 600 frames (10 s at 60p).
private func steadyOutcome(lookAhead: Int32, keep: Int, poolSize: Int32? = nil, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: keep, poolSize: poolSize, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    let enabled = rig.enable()
    outcome.expect(enabled == 0, "enable answered \(String(format: "0x%08X", UInt32(bitPattern: enabled)))")
    let refused = mkdl_input_debug_simulate_driver(rig.input, lookAhead, 600)
    let counters = rig.counters
    outcome.expect(refused == 0, "the driver (queue \(lookAhead), owner keeps \(keep), pool \(counters.poolCount)) was refused \(refused) times in 600 frames")
    outcome.expect(counters.allocationFailures == 0, "allocationFailures \(counters.allocationFailures) with pool \(counters.poolCount)")
    outcome.expect(rig.owner.usableFrames == 600, "\(rig.owner.usableFrames) of 600 frames reached the owner with a pool buffer (framesDelivered \(counters.framesDelivered))")
    return outcome
}

/// Finding 64: the driver's queue of the old enable is still held when the same mode is enabled again (no disable in between). The
/// simulated SDK asks for `queue` buffers inside every enable and keeps them.
private func reenableOutcome(queue: Int32, poolSize: Int32? = nil, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: poolSize, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_enable_allocations(rig.input, queue)
    let first = rig.enable()
    outcome.expect(first == 0, "the first enable answered \(String(format: "0x%08X", UInt32(bitPattern: first)))")
    let second = rig.enable()
    let counters = rig.counters
    outcome.expect(second == 0, "the re-enable with \(queue) buffers still queued answered \(String(format: "0x%08X", UInt32(bitPattern: second))) (pool \(counters.poolCount))")
    outcome.expect(counters.reenableRefusals == 0, "\(counters.reenableRefusals) enables refused")
    return outcome
}

/// The refusal counter moves exactly once for a refused enable (a queue larger than the pool), and not for an accepted one.
private func refusalCounterOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: 4) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_enable_allocations(rig.input, 2)
    let before = rig.counters.reenableRefusals
    let accepted = rig.enable()
    outcome.expect(accepted == 0 && rig.counters.reenableRefusals == before, "an accepted enable moved reenableRefusals from \(before) to \(rig.counters.reenableRefusals)")
    mkdl_input_debug_drop_held(rig.input)
    mkdl_input_debug_set_enable_allocations(rig.input, 5)
    let mid = rig.counters.reenableRefusals
    let refused = rig.enable()
    let after = rig.counters.reenableRefusals
    outcome.expect(refused != 0, "an enable that asks for 5 buffers of a pool of 4 answered S_OK")
    outcome.expect(after == mid + 1, "a refused enable moved reenableRefusals from \(mid) to \(after), not by 1")
    return outcome
}

/// The new counters show the driver's and the owner's share, so the card measurement can read D directly.
private func countersOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 2) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    _ = rig.enable()
    _ = mkdl_input_debug_simulate_driver(rig.input, 11, 100)
    let counters = rig.counters
    outcome.expect(counters.allocationRequests >= 100, "allocationRequests \(counters.allocationRequests), expected at least 100")
    outcome.expect(counters.driverHeldPeak >= 11, "driverHeldPeak \(counters.driverHeldPeak), expected at least the modelled 11")
    outcome.expect(counters.ownerHeldPeak >= 2, "ownerHeldPeak \(counters.ownerHeldPeak), expected at least the 2 the owner keeps")
    outcome.expect(counters.poolBytes > 0, "poolBytes \(counters.poolBytes)")
    outcome.expect(counters.reenableRefusals == 0, "reenableRefusals \(counters.reenableRefusals)")
    return outcome
}

/// A same-geometry enable gets a fresh pool generation (and the owner is told) only while the driver still holds buffers of the
/// current one; with an idle driver the pool is kept.
private func generationOutcome() -> Outcome {
    var outcome = Outcome()
    guard let busy = InputRig(keep: 1) else { return Outcome(problems: ["open"]) }
    defer { busy.close() }
    mkdl_input_debug_set_enable_allocations(busy.input, 4)
    _ = busy.enable()
    _ = busy.enable()
    outcome.expect(mkdl_input_pool_generation(busy.input) == 2, "with the old queue held the pool generation is \(mkdl_input_pool_generation(busy.input)), not 2")
    outcome.expect(busy.owner.poolChanges == 2, "the owner heard poolChanged \(busy.owner.poolChanges) times, not 2")
    guard let idle = InputRig(keep: 1) else { return Outcome(problems: ["open"]) }
    defer { idle.close() }
    _ = idle.enable()
    _ = idle.enable()
    outcome.expect(mkdl_input_pool_generation(idle.input) == 1, "with an idle driver a re-enable made generation \(mkdl_input_pool_generation(idle.input)), not kept 1")
    return outcome
}

/// Review finding 1: the owner's release and the driver's last Release of one buffer both saw the other side let go and both freed the
/// slot; between the two frees the allocator claimed it for frame A, and the late free released A's buffer, so the next allocation got
/// it again. The steps are forced: owner update, driver update, owner decide, driver decide, owner clear, ALLOCATE A, driver clear,
/// ALLOCATE B. B must not be A's buffer.
private func doubleReleaseOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: 2, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    _ = rig.enable()
    let generation = mkdl_input_pool_generation(rig.input)
    let first = mkdl_input_debug_hold_buffer(rig.input)   // the driver holds it ...
    outcome.expect(first >= 0, "the first allocation was refused")
    _ = mkdl_input_debug_release_step(rig.input, 2, generation, first, 0)   // ... and so does the owner (a delivered frame)
    for (side, phase) in [(Int32(0), Int32(0)), (1, 0), (0, 1), (1, 1), (0, 2)] {
        let answer = mkdl_input_debug_release_step(rig.input, side, generation, first, phase)
        outcome.expect(answer == 0, "step side \(side) phase \(phase) answered \(answer)")
    }
    let a = mkdl_input_debug_hold_buffer(rig.input)   // frame A
    _ = mkdl_input_debug_release_step(rig.input, 1, generation, first, 2)
    let b = mkdl_input_debug_hold_buffer(rig.input)   // the next allocation
    outcome.expect(a >= 0 && b >= 0, "an allocation was refused (A \(a), B \(b)) in a pool of 2")
    outcome.expect(a != b, "buffer \(a) was handed out twice: frame A still holds it and the next allocation got it too")
    return outcome
}

/// Review finding 2: after the last driver Release the slot must not be touched. The retired generation is erased by the next busy
/// enable right after that Release; the second and third half of the release then find the slot gone (-2 = they would have written to
/// freed memory).
private func releaseThenErasedOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: 4, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    _ = rig.enable()
    let first = mkdl_input_pool_generation(rig.input)
    let held = mkdl_input_debug_hold_buffer(rig.input)
    _ = rig.enable()   // busy: generation 2, generation 1 retired but the driver still holds a buffer of it
    outcome.expect(mkdl_input_pool_generation(rig.input) == first + 1 && mkdl_input_debug_pool_count(rig.input) == 2,
                   "after a busy re-enable the pools alive are \(mkdl_input_debug_pool_count(rig.input)), expected 2")
    _ = mkdl_input_debug_hold_buffer(rig.input)   // generation 2 is busy now, too
    let released = mkdl_input_debug_release_step(rig.input, 1, first, held, 0)   // the driver's last Release of generation 1
    outcome.expect(released == 0, "the driver's release answered \(released)")
    _ = rig.enable()   // busy again: generation 3, and generation 1 (idle, retired) is erased
    outcome.expect(mkdl_input_debug_pool_count(rig.input) == 2, "pools alive after the third enable: \(mkdl_input_debug_pool_count(rig.input)), expected 2 (generation 2 and 3)")
    for phase in [Int32(1), 2] {
        let answer = mkdl_input_debug_release_step(rig.input, 1, first, held, phase)
        outcome.expect(answer == 0, "the driver's release touched the slot of an erased pool (phase \(phase) answered \(answer))")
    }
    return outcome
}

/// An idle retired pool is dropped by the next owner-side call (counters, enable, disable), not kept until the next replacement.
/// `site` is the call that must do it, alone: 0 counters_get, 1 enable, 2 disable (the pool count itself does not purge).
private func retiredPurgeOutcome(site: Int = 0, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_enable_allocations(rig.input, 4)
    _ = rig.enable()
    _ = rig.enable()   // busy: the first pool is retired and still held
    outcome.expect(mkdl_input_debug_pool_count(rig.input) == 2, "pools alive after a busy re-enable: \(mkdl_input_debug_pool_count(rig.input)), expected 2")
    mkdl_input_debug_drop_held(rig.input)   // the driver lets go of everything
    let names = ["counters_get", "enable", "disable"]
    switch site {
    case 1: _ = rig.enable()
    case 2: _ = mkdl_input_disable(rig.input)
    default: _ = rig.counters
    }
    outcome.expect(mkdl_input_debug_pool_count(rig.input) == 1, "the idle retired pool is still allocated (\(mkdl_input_debug_pool_count(rig.input)) pools) after the owner's \(names[site]) call")
    return outcome
}

/// Review finding 11: the buffers the enable took ARE the simulated driver's queue (13 of 13), not 13 more on top of them.
private func enableQueueOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_enable_allocations(rig.input, 13)
    let enabled = rig.enable()
    outcome.expect(enabled == 0, "enable with 13 allocations answered \(String(format: "0x%08X", UInt32(bitPattern: enabled)))")
    let refused = mkdl_input_debug_simulate_driver(rig.input, 13, 600)
    outcome.expect(refused == 0, "a driver queue of 13 over an enable that took 13 was refused \(refused) times in 600 frames (the queue is counted twice)")
    outcome.expect(rig.owner.usableFrames > 0, "no frame reached the owner")
    return outcome
}

/// After a FAILED first enable the driver model delivers nothing.
private func failedFirstEnableOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: 4, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_enable_allocations(rig.input, 5)
    let enabled = rig.enable()
    outcome.expect(enabled != 0, "an enable that asks for 5 buffers of a pool of 4 was accepted")
    let answer = mkdl_input_debug_simulate_driver(rig.input, 2, 10)
    outcome.expect(answer == -1, "the driver model answered \(answer) after a failed first enable, not -1")
    outcome.expect(rig.owner.usableFrames == 0, "\(rig.owner.usableFrames) frames were delivered on an input that never enabled")
    let single = mkdl_input_debug_simulate_frame(rig.input, 0, 0, 0, -1, 0, 0, 0)
    outcome.expect(single == -1, "debug_simulate_frame answered \(single) after a failed first enable, not -1")
    outcome.expect(rig.owner.usableFrames == 0, "\(rig.owner.usableFrames) frames were delivered by debug_simulate_frame on an input that never enabled")
    return outcome
}

/// The detached driver model after a re-enable: the buffers of the first enable belong to a retired generation and the simulated driver
/// must not deliver them (described with the current geometry they were foreign frames and cost usable frames).
private func oldQueueOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_enable_allocations(rig.input, 4)
    let first = rig.enable()
    let second = rig.enable()   // busy: generation 2
    outcome.expect(first == 0 && second == 0 && mkdl_input_pool_generation(rig.input) == 2, "the enables answered \(first) and \(second), generation \(mkdl_input_pool_generation(rig.input))")
    let refused = mkdl_input_debug_simulate_driver(rig.input, 4, 20)
    let counters = rig.counters
    outcome.expect(refused == 0, "the driver was refused \(refused) times")
    outcome.expect(counters.foreignFrames == 0, "\(counters.foreignFrames) frames of an obsolete generation reached the shell as foreign frames")
    outcome.expect(rig.owner.usableFrames == 20, "\(rig.owner.usableFrames) of 20 frames carried a pool picture")
    if mutation == 14 {   // the old queue is kept: some of those frames must come with the retired generation (Codex review 23)
        outcome.expect(rig.owner.retiredSeen, "no frame of the kept old queue reached the owner with the retired generation")
    } else {              // the model drops the old queue: no frame may come with the retired generation (Codex review 25)
        outcome.expect(!rig.owner.retiredSeen, "a frame came with the retired generation although the model dropped the old queue")
    }
    outcome.expect(mkdl_input_debug_lookup_consistent(rig.input) == 1, "a pool in the retired-pool lookup is no longer owned by the input")
    return outcome
}

/// Card run 2026-11-28 (Recorder 3G, dlk-probe-pool): after a same-geometry re-enable while the driver held buffers (a new generation),
/// the driver kept filling the 13 buffers it had taken from the retired pool and asked for one new one; every frame was foreign and
/// none reached the owner. Modelled: the driver keeps and cycles its buffers (debug_set_driver_recycles). The frames of the retired
/// pool must reach the owner with that pool's generation, and the owner's release of such a picture must clear its hold.
private func recyclingDriverOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_driver_recycles(rig.input, 1)
    mkdl_input_debug_set_enable_allocations(rig.input, 13)
    let first = rig.enable()
    mkdl_input_debug_set_enable_allocations(rig.input, 1)   // the card's driver asked for one new buffer per re-enable
    let second = rig.enable()   // the driver holds 13: generation 2
    outcome.expect(first == 0 && second == 0 && mkdl_input_pool_generation(rig.input) == 2,
                   "the enables answered \(first) and \(second), generation \(mkdl_input_pool_generation(rig.input))")
    let refused = mkdl_input_debug_simulate_driver(rig.input, 14, 50)
    let counters = rig.counters
    let retired = rig.owner.delivered.filter { $0.generation == 1 }
    outcome.expect(refused == 0, "the driver was refused \(refused) times")
    outcome.expect(counters.foreignFrames == 0, "\(counters.foreignFrames) frames in the retired pool's buffers were foreign")
    outcome.expect(rig.owner.usableFrames == 50, "\(rig.owner.usableFrames) of 50 frames reached the owner with a pool picture")
    outcome.expect(mkdl_input_debug_retired_deliveries(rig.input) > 0 && !retired.isEmpty,
                   "no frame came with the retired generation (retired deliveries \(mkdl_input_debug_retired_deliveries(rig.input)))")
    if let old = retired.last {
        let held = mkdl_input_debug_slot(rig.input, old.generation, old.index, 2, 0)
        mkdl_input_buffer_release(rig.input, old.generation, old.index)
        let after = mkdl_input_debug_slot(rig.input, old.generation, old.index, 2, 0)
        outcome.expect(held == 1 && after == 0, "the owner's release of a retired picture left its hold \(held) -> \(after)")
    }
    // The driver lets go of everything and the next owner-side call purges: no freed pool may stay in the lookup (Codex review 23).
    mkdl_input_debug_set_driver_recycles(rig.input, 0)
    mkdl_input_debug_drop_held(rig.input)
    _ = mkdl_input_disable(rig.input)
    outcome.expect(mkdl_input_debug_pool_count(rig.input) == 1, "\(mkdl_input_debug_pool_count(rig.input)) pools alive after the driver let go and the owner disabled (the retired one must be erased)")
    outcome.expect(mkdl_input_debug_lookup_consistent(rig.input) == 1, "a pool in the retired-pool lookup is no longer owned by the input")
    return outcome
}

/// Review finding 12: driverHeldPeak counts the buffers the driver holds in the current AND the retired pools. Two busy re-enables of
/// the same mode that each keep 11: the driver holds 22 distinct buffers.
private func retiredPeakOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, mutation: mutation) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    mkdl_input_debug_set_enable_allocations(rig.input, 11)
    let first = rig.enable()
    let second = rig.enable()
    outcome.expect(first == 0 && second == 0, "the enables answered \(first) and \(second)")
    outcome.expect(mkdl_input_pool_generation(rig.input) == 2, "pool generation \(mkdl_input_pool_generation(rig.input)), expected 2")
    let peak = rig.counters.driverHeldPeak
    outcome.expect(peak == 22, "driverHeldPeak is \(peak), the driver holds 22 buffers over two generations")
    return outcome
}

// ---- pool lifetime (Codex review 3, A): a thread inside the bridge holds a pool pointer while the pool is replaced or the input closed ----

private final class Async: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    let done = DispatchSemaphore(value: 0)
    var value: Int32 = 0
    init(_ body: @escaping () -> Int32) {
        DispatchQueue.global().async { [self] in
            value = body()
            lock.lock(); flag = true; lock.unlock()
            done.signal()
        }
    }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    /// True once the body has returned. Idempotent; false when it has not returned within `seconds`.
    func join(seconds: Double = 10) -> Bool {
        if finished { return true }
        return done.wait(timeout: .now() + seconds) == .success
    }
}

/// Thread T enters the bridge and stops right after it loaded the pool pointer (point 1: the driver's allocation; point 2: the owner's
/// buffer_release). The owner thread then changes the geometry (a new pool, the old one retired) and its enable purges. While T is
/// inside, no pool may be destroyed; after T left, the next owner-side call destroys the retired one.
private func poolLifetimeOutcome(point: Int32, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, mutation: mutation) else { return Outcome(problems: ["open"]) }
    var worker: Async?   // the input is closed only after the worker completed; otherwise it is leaked on purpose
    defer { _ = closeAfterWorkers(worker.map { [$0] } ?? []) { rig.close() } }
    _ = rig.enable()
    let generation = mkdl_input_pool_generation(rig.input)
    var index: Int32 = -1
    if point == 2 {
        index = mkdl_input_debug_hold_buffer(rig.input)
        _ = mkdl_input_debug_release_step(rig.input, 2, generation, index, 0)   // the owner holds the delivered picture
        mkdl_input_debug_drop_held(rig.input)                                    // the driver let go: only the owner's bit is left
        outcome.expect(mkdl_input_debug_slot(rig.input, generation, index, 4, 0) == 1, "the driver still holds the pool")
    }
    let input = rig.input
    let slotIndex = index
    let gate = mkdl_input_debug_pause_gate(input)
    let destroyedAtStart = mkdl_input_debug_pools_destroyed()
    mkdl_pause_gate_arm(gate, point)
    let thread = Async {
        if point == 1 { return mkdl_input_debug_hold_buffer(input) }
        if point == 4 { return Int32(truncatingIfNeeded: mkdl_input_debug_checksum(input, 0, 16)) }
        mkdl_input_buffer_release(input, generation, slotIndex)
        return 0
    }
    worker = thread
    guard mkdl_pause_gate_wait_entered(gate, 10_000) == 1 else {
        outcome.expect(false, "the thread never reached pause point \(point)")
        mkdl_pause_gate_release(gate, 1)
        outcome.expect(thread.join(), "the worker did not complete: the input is leaked on purpose")
        return outcome
    }
    mkdl_input_debug_set_mode(input, 1280, 720, 1, 50, 0x7072_6F67)
    let enabled = rig.enable()   // new generation; purges the old pool if nothing is in flight
    let insideDestroyed = mkdl_input_debug_pools_destroyed() - destroyedAtStart
    outcome.expect(enabled == 0 && mkdl_input_pool_generation(input) == generation + 1, "the geometry-changing enable answered \(enabled)")
    outcome.expect(insideDestroyed == 0, "\(insideDestroyed) pool(s) destroyed while a thread was inside \(point == 1 ? "allocate" : point == 4 ? "debug_checksum" : "buffer_release") holding its pointer")
    mkdl_pause_gate_release(gate, insideDestroyed != 0 ? 1 : 0)   // never let T walk a pool the check saw destroyed
    outcome.expect(thread.join(), "the thread did not come back")
    mkdl_input_debug_drop_held(input)   // T's buffer (point 1)
    _ = rig.counters                    // an owner-side call: the retired pool goes now
    let total = mkdl_input_debug_pools_destroyed() - destroyedAtStart
    outcome.expect(total == 1 && mkdl_input_debug_pool_count(input) == 1, "after T left and the owner's next call \(total) pools were destroyed and \(mkdl_input_debug_pool_count(input)) are alive, expected 1 and 1")
    return outcome
}

/// Thread T has loaded the input pointer in AllocateVideoBuffer and not used it yet; close must wait for it and not delete the input.
/// T is always released with `abandon` (it never touches the input), so the check is safe even when close did not wait.
private func closeInFlightOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, mutation: mutation) else { return Outcome(problems: ["open"]) }
    _ = rig.enable()
    guard let input = rig.input else { return Outcome(problems: ["open"]) }
    let gate = mkdl_input_debug_pause_gate(input)
    mkdl_pause_gate_arm(gate, 3)
    let thread = Async { mkdl_input_debug_hold_buffer(input) }
    guard mkdl_pause_gate_wait_entered(gate, 10_000) == 1 else {
        mkdl_pause_gate_release(gate, 1)
        let closed = closeAfterWorkers([thread]) { rig.close() }
        return Outcome(problems: ["the thread never reached pause point 3"] + (closed ? [] : ["the worker did not complete: the input is leaked on purpose"]))
    }
    let deletedAtStart = mkdl_input_debug_inputs_destroyed()
    let spinsAtStart = mkdl_input_debug_close_waits()
    rig.input = nil   // closed below, from another thread
    let closer = Async { mkdl_input_close(input); return 0 }
    // Close either waits for T (it spins) or runs through (the input is deleted).
    _ = wait(seconds: 10) { closer.finished || mkdl_input_debug_close_waits() > spinsAtStart }
    let deletedInside = mkdl_input_debug_inputs_destroyed() - deletedAtStart
    outcome.expect(deletedInside == 0, "close deleted the input while a thread was between loading its pointer and using it")
    mkdl_pause_gate_release(gate, 1)
    outcome.expect(thread.join() && closer.join(), "close or the thread did not finish")
    outcome.expect(mkdl_input_debug_inputs_destroyed() - deletedAtStart == 1, "close never deleted the input after T left")
    return outcome
}

/// Codex review 4, A2: mkdl_input_close called from inside a callback of the same input (`kind` 1 frame, 2 reclaim, 3 poolChanged) waits for the
/// in-flight scope it is standing in. The check arms a bound on close's wait loop, so it never hangs: the old behaviour shows as "close gave
/// up waiting on its own scope". The fix: the call is refused (os_log fault), the input stays open and usable, and the owner's close works.
/// Kind 3 is run on the fixed code only: on the old code close deletes the input under the enable that called poolChanged.
private func closeInCallbackOutcome(kind: Int, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: kind == 2 ? 2 : 4, mutation: mutation) else { return Outcome(problems: ["open"]) }
    guard let input = rig.input else { return Outcome(problems: ["open"]) }
    let name = ["", "frame", "reclaim", "poolChanged"][kind]
    let refusedAtStart = mkdl_input_debug_close_refused()
    let selfAtStart = mkdl_input_debug_close_self_waits()
    let waitsAtStart = mkdl_input_debug_close_waits()
    let deletedAtStart = mkdl_input_debug_inputs_destroyed()
    mkdl_input_debug_set_close_wait_bound(input, 20_000)   // never an unbounded wait in the check process
    if kind == 3 {
        rig.owner.closeIn = 3
        outcome.expect(rig.enable() == 0, "the enable that called poolChanged did not answer 0")
    } else {
        _ = rig.enable()
        if kind == 2 {
            _ = mkdl_input_debug_hold_buffer(input)
            _ = mkdl_input_debug_hold_buffer(input)   // the pool of 2 is full: the next allocation calls reclaim
        }
        rig.owner.closeIn = kind
        _ = mkdl_input_debug_simulate_frame(input, 0, 0, 0, 1, 0, 0, 0)
    }
    outcome.expect(rig.owner.closeAttempts == 1, "the \(name) callback made \(rig.owner.closeAttempts) close calls, expected 1")
    outcome.expect(mkdl_input_debug_close_self_waits() - selfAtStart == 0,
                   "close from the \(name) callback waited on its own in-flight scope (gave up after 20,000 spins)")
    outcome.expect(mkdl_input_debug_close_waits() - waitsAtStart == 0, "close from the \(name) callback spun \(mkdl_input_debug_close_waits() - waitsAtStart) times")
    outcome.expect(mkdl_input_debug_close_refused() - refusedAtStart == 1, "close from the \(name) callback was not refused (refused \(mkdl_input_debug_close_refused() - refusedAtStart))")
    outcome.expect(mkdl_input_debug_inputs_destroyed() - deletedAtStart == 0, "close from the \(name) callback deleted the input")
    // Still usable: a frame reaches the owner, then the owner's own close deletes the input.
    mkdl_input_debug_drop_held(input)
    let usableBefore = rig.owner.usableFrames
    let index = mkdl_input_debug_simulate_frame(input, 0, 0, 0, 2, 0, 0, 0)
    outcome.expect(index >= 0 && rig.owner.usableFrames == usableBefore + 1, "the input did not deliver a frame after the refused close (answer \(index))")
    mkdl_input_debug_set_close_wait_bound(input, 0)
    rig.close()
    outcome.expect(mkdl_input_debug_inputs_destroyed() - deletedAtStart == 1, "the owner's close after the refused one did not delete the input")
    return outcome
}

/// Codex review 5, C1: mkdl_input_close from inside ANY capture callback is refused, not only from one of the same input's. `kind` 1: X's
/// frame callback drives Y's frame callback (the same thread), which closes X. `kind` 2: X's enable calls X's poolChanged, which enables Y,
/// whose poolChanged closes X (the enable of X resumes on X). Close has a bound armed, so a close that proceeds shows as a self-wait, never
/// as a hang. Both inputs must stay usable and both closes of the owner must delete them.
private func nestedCloseOutcome(kind: Int, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let x = InputRig(keep: 1, poolSize: 4, mutation: mutation), let y = InputRig(keep: 1, poolSize: 4), let xInput = x.input else {
        return Outcome(problems: ["open"])
    }
    let name = kind == 1 ? "the nested frame callback of another input" : "the poolChanged callback of another input (inside X's own poolChanged)"
    let refusedAtStart = mkdl_input_debug_close_refused()
    let selfAtStart = mkdl_input_debug_close_self_waits()
    let waitsAtStart = mkdl_input_debug_close_waits()
    let deletedAtStart = mkdl_input_debug_inputs_destroyed()
    mkdl_input_debug_set_close_wait_bound(xInput, 20_000)   // never an unbounded wait in the check process
    var closeCalls = 0
    var enableX: Int32 = -1
    var enableY: Int32 = -1
    if kind == 1 {
        _ = x.enable()
        _ = y.enable()
        let yInput = y.input
        x.owner.frameHook = { _ = mkdl_input_debug_simulate_frame(yInput, 0, 0, 0, 1, 0, 0, 0) }
        y.owner.frameHook = { closeCalls += 1; mkdl_input_close(xInput) }
        _ = mkdl_input_debug_simulate_frame(xInput, 0, 0, 0, 1, 0, 0, 0)
    } else {
        x.owner.poolChangedHook = { enableY = y.enable() }
        y.owner.poolChangedHook = { closeCalls += 1; mkdl_input_close(xInput) }
        enableX = x.enable()
    }
    outcome.expect(closeCalls == 1, "\(name) made \(closeCalls) close calls of X, expected 1")
    outcome.expect(mkdl_input_debug_close_self_waits() - selfAtStart == 0,
                   "close of X from \(name) waited on X's own in-flight scope (gave up after 20,000 spins)")
    outcome.expect(mkdl_input_debug_close_waits() - waitsAtStart == 0, "close of X from \(name) spun \(mkdl_input_debug_close_waits() - waitsAtStart) times")
    outcome.expect(mkdl_input_debug_close_refused() - refusedAtStart == 1,
                   "close of X from \(name) was not refused (refused \(mkdl_input_debug_close_refused() - refusedAtStart))")
    outcome.expect(mkdl_input_debug_inputs_destroyed() - deletedAtStart == 0, "close of X from \(name) deleted the input")
    if kind == 2 { outcome.expect(enableX == 0 && enableY == 0, "the enables of X and Y answered \(enableX) and \(enableY), expected 0 and 0") }
    // Both still usable, then both owner closes delete them.
    let xBefore = x.owner.usableFrames
    let yBefore = y.owner.usableFrames
    let xIndex = mkdl_input_debug_simulate_frame(xInput, 0, 0, 0, 2, 0, 0, 0)
    let yIndex = mkdl_input_debug_simulate_frame(y.input, 0, 0, 0, 2, 0, 0, 0)
    outcome.expect(xIndex >= 0 && x.owner.usableFrames == xBefore + 1, "X did not deliver a frame after the refused close (answer \(xIndex))")
    outcome.expect(yIndex >= 0 && y.owner.usableFrames == yBefore + 1, "Y did not deliver a frame after the refused close (answer \(yIndex))")
    mkdl_input_debug_set_close_wait_bound(xInput, 0)
    x.close()
    y.close()
    outcome.expect(mkdl_input_debug_inputs_destroyed() - deletedAtStart == 2, "the owner's closes of X and Y did not delete both inputs")
    return outcome
}

/// Codex review 5: cleanup of a check that runs a worker thread closes the input only when the worker has completed. A worker that never
/// started (or never came back) within the bound would enter the bridge on a freed handle; then the input is leaked on purpose and the
/// check fails. Returns true when the input was closed. `ignoreJoin` is the old behaviour (close whatever the worker does).
private func closeAfterWorkers(_ workers: [Async], seconds: Double = 10, ignoreJoin: Bool = false, close: () -> Void) -> Bool {
    var allDone = true
    for worker in workers where !worker.join(seconds: seconds) { allDone = false }
    if allDone || ignoreJoin { close(); return true }
    return false
}

private func workerCleanupOutcome(ignoreJoin: Bool = false) -> Outcome {
    var outcome = Outcome()
    let hold = DispatchSemaphore(value: 0)
    let stuck = Async { hold.wait(); return 0 }   // a worker that has not come back
    var closedWhileWorkerOut = false
    let closed = closeAfterWorkers([stuck], seconds: 0.2, ignoreJoin: ignoreJoin) { closedWhileWorkerOut = true }
    outcome.expect(!closed && !closedWhileWorkerOut, "the input was closed while a worker thread had not completed")
    hold.signal()
    outcome.expect(stuck.join(), "the released worker did not complete")
    var closedAfter = false
    let again = closeAfterWorkers([stuck]) { closedAfter = true }
    outcome.expect(again && closedAfter, "the input was not closed after the worker completed")
    return outcome
}

/// B3, mixed generations: debug_release_step must decide "later phases exist" from the generation it is asked about, not from the current
/// pool. `legacyFirst` true: the requested pool is the legacy one (two-flag), the current pool is not: its late phases must run (the slot is
/// freed). False: the requested pool is the current-handshake one, the current pool is legacy: a late phase must do nothing (the owner
/// still holds the picture).
private func releaseStepMixedOutcome(legacyFirst: Bool, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: 4, mutation: legacyFirst ? 6 : 0) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    _ = rig.enable()
    let generation = mkdl_input_pool_generation(rig.input)
    let slot = mkdl_input_debug_hold_buffer(rig.input)   // the driver holds it
    _ = mkdl_input_debug_release_step(rig.input, 2, generation, slot, 0)   // and the owner took the picture
    mkdl_input_set_mutation(rig.input, legacyFirst ? 0 : 6)
    _ = rig.enable()   // busy: a new pool whose handshake is the other one
    outcome.expect(mkdl_input_pool_generation(rig.input) == generation + 1 && mkdl_input_debug_pool_count(rig.input) == 2,
                   "after the busy re-enable generation \(mkdl_input_pool_generation(rig.input)), pools alive \(mkdl_input_debug_pool_count(rig.input))")
    mkdl_input_set_mutation(rig.input, mutation)
    if legacyFirst {
        for (side, phase) in [(Int32(0), Int32(0)), (1, 0), (0, 1), (1, 1), (0, 2)] {
            let answer = mkdl_input_debug_release_step(rig.input, side, generation, slot, phase)
            outcome.expect(answer == 0, "step side \(side) phase \(phase) answered \(answer)")
        }
        outcome.expect(mkdl_input_debug_slot(rig.input, generation, slot, 5, 0) == 0,
                       "the two-flag slot of the retired pool was not freed: its late phases were skipped because the CURRENT pool is not legacy")
    } else {
        let answer = mkdl_input_debug_release_step(rig.input, 0, generation, slot, 1)
        outcome.expect(answer == 0, "late phase answered \(answer)")
        outcome.expect(mkdl_input_debug_slot(rig.input, generation, slot, 2, 0) == 1,
                       "a late phase released the owner's picture of a slot that has no late phases (decided from the CURRENT pool's legacy flag)")
    }
    return outcome
}

/// B3: debug_slot op 3 promises to stop at zero references. On a two-flag slot every extra Release drives the count negative.
private func slotReleaseStopsAtZeroOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: 4, mutation: 6) else { return Outcome(problems: ["open"]) }
    let destroyedAtStart = mkdl_input_debug_pools_destroyed()
    _ = rig.enable()
    let generation = mkdl_input_pool_generation(rig.input)
    let slot = mkdl_input_debug_hold_buffer(rig.input)   // 1 reference
    mkdl_input_set_mutation(rig.input, mutation)
    _ = mkdl_input_debug_slot(rig.input, generation, slot, 3, 5)   // five releases asked, one reference held
    let refs = mkdl_input_debug_slot(rig.input, generation, slot, 1, 0)
    outcome.expect(refs == 0, "driverRefs is \(refs) after 5 releases of 1 reference (it must stop at 0)")
    // hold_buffer recorded the driver's reference and op 3 consumed it: give it back, so close's release of the recorded buffer is the
    // balanced one (otherwise it drives the count to -1, the pool is not idle and close abandons it).
    _ = mkdl_input_debug_slot(rig.input, generation, slot, 0, 1)
    rig.close()
    let destroyed = mkdl_input_debug_pools_destroyed() - destroyedAtStart
    outcome.expect(destroyed == 1, "\(destroyed) pools were destroyed by close, expected 1 (the pool was abandoned: a reference count is off)")
    return outcome
}

/// Review 3, B: 65,536 references on one slot: the driver's count must not carry into the owner bit. (The old 16-bit field is the
/// control: this check fails on the code before the fix.)
private func refCountBoundaryOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = InputRig(keep: 1, poolSize: 4) else { return Outcome(problems: ["open"]) }
    defer { rig.close() }
    _ = rig.enable()
    let generation = mkdl_input_pool_generation(rig.input)
    let index = mkdl_input_debug_hold_buffer(rig.input)   // 1 reference
    _ = mkdl_input_debug_slot(rig.input, generation, index, 0, 65_535)   // 65,536 in all
    let refs = mkdl_input_debug_slot(rig.input, generation, index, 1, 0)
    outcome.expect(refs == 65_536, "driverRefs is \(refs) with 65,536 references outstanding")
    outcome.expect(mkdl_input_debug_slot(rig.input, generation, index, 2, 0) == 0, "the carry set the owner bit (the owner never took the picture)")
    outcome.expect(mkdl_input_debug_slot(rig.input, generation, index, 4, 0) == 0, "driverIdle is true while 65,536 references are live")
    _ = mkdl_input_debug_slot(rig.input, generation, index, 3, 65_535)
    mkdl_input_debug_drop_held(rig.input)
    return outcome
}

/// Review 3, C: input A holds slot 0 in normal mode; then input B, in the same process, switches on mutation 6 and enables. A's next
/// allocation must not hand out slot 0 again, and switching B back must not change A either.
private func mutationIsolationOutcome() -> Outcome {
    var outcome = Outcome()
    guard let a = InputRig(keep: 1, poolSize: 4), let b = InputRig(keep: 1, poolSize: 4) else { return Outcome(problems: ["open"]) }
    defer { b.close(); a.close() }
    _ = a.enable()
    let first = mkdl_input_debug_hold_buffer(a.input)
    mkdl_input_set_mutation(b.input, 6)   // MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE, on B only
    _ = b.enable()                        // B's pool uses the legacy handshake
    let second = mkdl_input_debug_hold_buffer(a.input)
    outcome.expect(first >= 0 && second >= 0, "an allocation of A was refused (\(first), \(second))")
    outcome.expect(first != second, "A handed out slot \(first) twice after B switched on mutation 6")
    mkdl_input_set_mutation(b.input, 0)   // switching B back must not change A either
    let third = mkdl_input_debug_hold_buffer(a.input)
    outcome.expect(third >= 0 && third != first && third != second, "A handed out slot \(third) again after B switched mutation 6 off")
    return outcome
}

/// The byte budget: the default count per format and size, the real pool of 1080p BGRA, and what set_pool_size does.
private func budgetOutcome() -> Outcome {
    var outcome = Outcome()
    let expected: [(String, UInt32, Int32, Int32, Int32)] = [
        ("1080p 2vuy", format2vuy, 1920, 1080, 20), ("1080p v210", formatV210, 1920, 1080, 20), ("1080p BGRA", formatBGRA, 1920, 1080, 19),
        ("2160p 2vuy", format2vuy, 3840, 2160, 16), ("2160p v210", formatV210, 3840, 2160, 16), ("2160p BGRA", formatBGRA, 3840, 2160, 16),
    ]
    for (name, format, width, height, count) in expected {
        let got = mkdl_input_default_pool_count(format, width, height)
        outcome.expect(got == count, "\(name): default pool \(got), expected \(count)")
    }
    if let rig = InputRig(keep: 1) {
        _ = rig.enable(pixelFormat: formatBGRA)
        let counters = rig.counters
        outcome.expect(counters.poolCount == 19, "1080p BGRA pool has \(counters.poolCount) buffers, not 19")
        outcome.expect(counters.poolBytes > 0 && counters.poolBytes <= 160_000_000, "1080p BGRA pool is \(counters.poolBytes) bytes, over the 160 MB budget")
        rig.close()
    } else { outcome.expect(false, "open") }
    for (asked, wanted) in [(Int32(1), Int32(2)), (100, 64), (12, 12)] {
        if let rig = InputRig(keep: 1, poolSize: asked, width: 320, height: 180) {
            _ = rig.enable()
            let got = rig.counters.poolCount
            outcome.expect(got == wanted, "set_pool_size(\(asked)) gave \(got) buffers, expected \(wanted)")
            rig.close()
        } else { outcome.expect(false, "open") }
    }
    if let rig = InputRig(keep: 1, poolSize: 12) {   // an explicit size overrides the computed one at 1080p, too
        _ = rig.enable()
        outcome.expect(rig.counters.poolCount == 12, "set_pool_size(12) at 1080p gave \(rig.counters.poolCount) buffers")
        rig.close()
    } else { outcome.expect(false, "open") }
    return outcome
}

/// A negative control counts only when the scenario failed WITH the bad effect it is meant to show (one of `needles` in a problem), not
/// when it failed for another reason such as a setup failure.
private func caughtBy(_ bad: Outcome, _ needles: String...) -> Bool {
    !bad.ok && bad.problems.contains { problem in needles.contains { problem.contains($0) } }
}

func runInputPoolChecks() {
    section("Input capture pool (v0.2.0): a modelled driver look-ahead, a re-enable with the old queue still held")
    var good = countersOutcome()
    check("the counters show the requests and the peaks of the driver's and the owner's buffers", good.ok, detail: good.reason)
    good = steadyOutcome(lookAhead: 11, keep: 2)
    check("steady capture, driver queue 11, owner keeps 2, default pool: no allocation refused in 600 frames", good.ok, detail: good.reason)
    good = steadyOutcome(lookAhead: 12, keep: 1)
    check("steady capture, driver queue 12, owner keeps 1, default pool: no allocation refused in 600 frames", good.ok, detail: good.reason)
    good = reenableOutcome(queue: 11)
    check("a re-enable with 11 buffers of the old enable still queued is accepted, no enable refused", good.ok, detail: good.reason)

    var bad = steadyOutcome(lookAhead: 12, keep: 1, poolSize: 12)
    negativeControl("a pool of 12 set explicitly (the old default) with a driver queue of 12", caught: caughtBy(bad, "was refused", "allocationFailures"), reason: bad.reason)
    bad = steadyOutcome(lookAhead: 11, keep: 2, mutation: 3)   // MKDL_INPUT_MUTATION_NEVER_RECLAIM
    negativeControl("an owner that is never asked to give its pictures back (reclaim never called)", caught: caughtBy(bad, "was refused", "allocationFailures", "frames reached the owner"), reason: bad.reason)

    good = reenableOutcome(queue: 11, poolSize: 16)
    check("a re-enable with the old queue still held gets a fresh pool, so it fits even in a pool of 16", good.ok, detail: good.reason)
    bad = reenableOutcome(queue: 11, poolSize: 16, mutation: 5)   // MKDL_INPUT_MUTATION_REENABLE_KEEPS_POOL
    negativeControl("a re-enable that keeps the pool although the driver still holds buffers of it (before 0.2.0)", caught: caughtBy(bad, "re-enable with", "enables refused"), reason: bad.reason)
    bad = reenableOutcome(queue: 11, poolSize: 12)
    check("a pool of 12 set explicitly still takes a re-enable with 11 queued, because the pool is fresh", bad.ok, detail: bad.reason)
    good = generationOutcome()
    check("a re-enable starts a new pool generation (poolChanged) only while the driver still holds buffers", good.ok, detail: good.reason)
    good = budgetOutcome()
    check("byte budget: the floor is 16 (2160p gets 16, over the 160 MB target), 1080p BGRA is 19 buffers within 160 MB, set_pool_size clamps 2 to 64 and overrides", good.ok, detail: good.reason)
    good = refusalCounterOutcome()
    check("reenableRefusals moves by exactly 1 for a refused enable and not for an accepted one", good.ok, detail: good.reason)
    good = doubleReleaseOutcome()
    check("a slot freed by the owner and the driver at the same time is handed out once (forced interleaving: both decide, one clears, A claims, the other clears)", good.ok, detail: good.reason)
    bad = doubleReleaseOutcome(mutation: 6)   // MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE
    negativeControl("the two-flag release handshake (each side decides on its own to clear `claimed`)", caught: caughtBy(bad, "handed out twice"), reason: bad.reason)
    good = releaseThenErasedOutcome()
    check("after the driver's last Release the slot is not touched again, even when the next busy enable erases the retired pool", good.ok, detail: good.reason)
    bad = releaseThenErasedOutcome(mutation: 6)
    negativeControl("a driver release that reads and writes the slot after publishing refs 0 (the retired pool is already erased)", caught: caughtBy(bad, "touched the slot of an erased pool"), reason: bad.reason)
    good = retiredPurgeOutcome()
    check("an idle retired pool is dropped by the owner's next call, not kept until the next replacement", good.ok, detail: good.reason)
    bad = retiredPurgeOutcome(mutation: 9)   // MKDL_INPUT_MUTATION_NO_OWNER_SIDE_PURGE
    negativeControl("no purge on the owner side: an idle retired pool stays allocated", caught: caughtBy(bad, "still allocated"), reason: bad.reason)
    good = retiredPurgeOutcome(site: 1)
    check("mkdl_input_enable on its own drops an idle retired pool", good.ok, detail: good.reason)
    bad = retiredPurgeOutcome(site: 1, mutation: 11)   // MKDL_INPUT_MUTATION_NO_PURGE_IN_ENABLE
    negativeControl("enable does not purge (disable and counters still do)", caught: caughtBy(bad, "still allocated"), reason: bad.reason)
    good = retiredPurgeOutcome(site: 2)
    check("mkdl_input_disable on its own drops an idle retired pool", good.ok, detail: good.reason)
    bad = retiredPurgeOutcome(site: 2, mutation: 12)   // MKDL_INPUT_MUTATION_NO_PURGE_IN_DISABLE
    negativeControl("disable does not purge (enable and counters still do)", caught: caughtBy(bad, "still allocated"), reason: bad.reason)
    bad = retiredPurgeOutcome(site: 0, mutation: 13)   // MKDL_INPUT_MUTATION_NO_PURGE_IN_COUNTERS
    negativeControl("counters_get does not purge (enable and disable still do)", caught: caughtBy(bad, "still allocated"), reason: bad.reason)
    good = poolLifetimeOutcome(point: 1)
    check("a pool is not destroyed while the driver's allocation holds its pointer; the next owner-side call destroys it afterwards", good.ok, detail: good.reason)
    bad = poolLifetimeOutcome(point: 1, mutation: 10)   // MKDL_INPUT_MUTATION_PURGE_IGNORES_IN_FLIGHT
    negativeControl("a purge that ignores an allocation in flight (the pool is freed under the allocator)", caught: caughtBy(bad, "pool(s) destroyed while a thread was inside"), reason: bad.reason)
    good = poolLifetimeOutcome(point: 2)
    check("a pool is not destroyed while the owner's buffer_release holds its pointer; the next owner-side call destroys it afterwards", good.ok, detail: good.reason)
    bad = poolLifetimeOutcome(point: 2, mutation: 10)
    negativeControl("a purge that ignores an owner release in flight (the pool is freed under the owner)", caught: caughtBy(bad, "pool(s) destroyed while a thread was inside"), reason: bad.reason)
    good = closeInFlightOutcome()
    check("close waits for an allocator call that loaded the input pointer and does not delete the input under it", good.ok, detail: good.reason)
    bad = closeInFlightOutcome(mutation: 10)
    negativeControl("a close that does not wait for the allocator calls in flight (the input is deleted under them)", caught: caughtBy(bad, "close deleted the input while a thread"), reason: bad.reason)
    good = poolLifetimeOutcome(point: 4)
    check("a pool is not destroyed while debug_checksum holds its pointer; the next owner-side call destroys it afterwards", good.ok, detail: good.reason)
    bad = poolLifetimeOutcome(point: 4, mutation: 17)   // MKDL_INPUT_MUTATION_POOL_WALKS_UNGUARDED
    negativeControl("a debug_checksum that loads the pool outside the in-flight guard (the pool is freed under the walk)", caught: caughtBy(bad, "pool(s) destroyed while a thread was inside"), reason: bad.reason)
    good = closeInCallbackOutcome(kind: 1)
    check("mkdl_input_close from inside the frame callback is refused (no wait on its own scope), the input still delivers, the owner's close works", good.ok, detail: good.reason)
    bad = closeInCallbackOutcome(kind: 1, mutation: 16)   // MKDL_INPUT_MUTATION_CLOSE_IN_CALLBACK_PROCEEDS
    negativeControl("a close from the frame callback that proceeds (it waits for the frame call it is standing in)", caught: caughtBy(bad, "waited on its own in-flight scope", "was not refused"), reason: bad.reason)
    good = closeInCallbackOutcome(kind: 2)
    check("mkdl_input_close from inside the reclaim callback is refused, the input still delivers, the owner's close works", good.ok, detail: good.reason)
    bad = closeInCallbackOutcome(kind: 2, mutation: 16)
    negativeControl("a close from the reclaim callback that proceeds (it waits for the allocation it is standing in)", caught: caughtBy(bad, "waited on its own in-flight scope", "was not refused"), reason: bad.reason)
    good = closeInCallbackOutcome(kind: 3)
    check("mkdl_input_close from inside the poolChanged callback is refused, the input still delivers, the owner's close works", good.ok, detail: good.reason)
    good = nestedCloseOutcome(kind: 1)
    check("mkdl_input_close of X from inside the nested frame callback of another input (X's frame drives Y's frame, Y closes X) is refused, both inputs usable", good.ok, detail: good.reason)
    bad = nestedCloseOutcome(kind: 1, mutation: 16)   // MKDL_INPUT_MUTATION_CLOSE_IN_CALLBACK_PROCEEDS
    negativeControl("a close from a nested frame callback that proceeds", caught: caughtBy(bad, "waited on X's own in-flight scope", "was not refused"), reason: bad.reason)
    bad = nestedCloseOutcome(kind: 1, mutation: 20)   // MKDL_INPUT_MUTATION_CLOSE_INNERMOST_CALLBACK_ONLY
    negativeControl("a close guard that sees only the innermost callback (X's close from Y's nested frame callback proceeds)", caught: caughtBy(bad, "waited on X's own in-flight scope", "was not refused"), reason: bad.reason)
    good = nestedCloseOutcome(kind: 2)
    check("mkdl_input_close of X from Y's poolChanged, called by X's poolChanged through Y's enable, is refused; both enables return and both inputs are usable", good.ok, detail: good.reason)
    // No negative control for kind 2: a close that proceeds deletes X under the enable still running on it (use after free, as for kind 3).
    good = workerCleanupOutcome()
    check("check cleanup closes an input only after its worker thread completed; a worker that never came back leaks the input instead", good.ok, detail: good.reason)
    bad = workerCleanupOutcome(ignoreJoin: true)
    negativeControl("a cleanup that closes the input whether or not the worker thread completed", caught: caughtBy(bad, "closed while a worker thread had not completed"), reason: bad.reason)
    good = releaseStepMixedOutcome(legacyFirst: true)
    check("debug_release_step resolves the generation it is asked about: late phases of a legacy retired pool run although the current pool is not legacy", good.ok, detail: good.reason)
    bad = releaseStepMixedOutcome(legacyFirst: true, mutation: 18)   // MKDL_INPUT_MUTATION_RELEASE_STEP_USES_CURRENT_POOL
    negativeControl("a release step that decides on the current pool's legacy flag (legacy retired pool, current pool not legacy)", caught: caughtBy(bad, "was not freed"), reason: bad.reason)
    good = releaseStepMixedOutcome(legacyFirst: false)
    check("debug_release_step: a late phase for a current-handshake slot does nothing although the current pool is legacy", good.ok, detail: good.reason)
    bad = releaseStepMixedOutcome(legacyFirst: false, mutation: 18)
    negativeControl("a release step that decides on the current pool's legacy flag (current-handshake retired pool, current pool legacy)", caught: caughtBy(bad, "released the owner's picture"), reason: bad.reason)
    good = slotReleaseStopsAtZeroOutcome()
    check("debug_slot op 3 stops at zero references (5 releases of 1 reference leave 0)", good.ok, detail: good.reason)
    bad = slotReleaseStopsAtZeroOutcome(mutation: 19)   // MKDL_INPUT_MUTATION_SLOT_RELEASE_PAST_ZERO
    negativeControl("a debug_slot release loop that performs all `count` releases (the count goes negative)", caught: caughtBy(bad, "driverRefs is"), reason: bad.reason)
    good = refCountBoundaryOutcome()
    check("65,536 driver references on one slot do not carry into the owner bit (driverRefs 65,536, driver not idle)", good.ok, detail: good.reason)
    good = mutationIsolationOutcome()
    check("mutation 6 on one input does not change the ownership handshake of another input in the process", good.ok, detail: good.reason)
    good = enableQueueOutcome()
    check("detached driver model: the enable's 13 buffers are the queue of a look-ahead of 13 (no refusal in 600 frames)", good.ok, detail: good.reason)
    bad = enableQueueOutcome(mutation: 7)   // MKDL_INPUT_MUTATION_SIM_DOUBLE_COUNTS_ENABLE_QUEUE
    negativeControl("a driver model that counts the enable's buffers twice", caught: caughtBy(bad, "counted twice"), reason: bad.reason)
    good = failedFirstEnableOutcome()
    check("detached driver model: nothing is delivered after a failed first enable (simulate_driver and simulate_frame)", good.ok, detail: good.reason)
    bad = failedFirstEnableOutcome(mutation: 15)   // MKDL_INPUT_MUTATION_SIM_FRAME_IGNORES_ENABLED
    negativeControl("debug_simulate_frame without the enabled-input guard", caught: caughtBy(bad, "never enabled"), reason: bad.reason)
    good = oldQueueOutcome()
    check("detached driver model: after a re-enable the old generation's buffers are not delivered (no foreign frames)", good.ok, detail: good.reason)
    // Card run 2026-11-28: a driver that keeps the old generation's queue is the REAL driver, so mutation 14 is no longer a defect of the
    // model: its frames must now reach the owner (retired-pool lookup). It is kept as a check, not as a negative control.
    good = oldQueueOutcome(mutation: 14)   // MKDL_INPUT_MUTATION_SIM_KEEPS_OLD_QUEUE
    check("a driver model that keeps the old generation's queue after a re-enable: those frames reach the owner (none foreign)", good.ok, detail: good.reason)
    good = recyclingDriverOutcome()
    check("card run 2026-11-28: after a busy same-mode re-enable the driver's buffers of the retired pool reach the owner, and their release clears the hold", good.ok, detail: good.reason)
    bad = recyclingDriverOutcome(mutation: 29)   // MKDL_INPUT_MUTATION_FRAME_CURRENT_POOL_ONLY
    negativeControl("a frame lookup in the current pool only (every retired-pool frame foreign, the 0.2.0 behaviour on the card)", caught: caughtBy(bad, "were foreign", "reached the owner"), reason: bad.reason)
    bad = recyclingDriverOutcome(mutation: 30)   // MKDL_INPUT_MUTATION_RELEASE_CURRENT_GENERATION_ONLY
    negativeControl("a buffer_release that ignores a retired generation", caught: caughtBy(bad, "left its hold"), reason: bad.reason)
    good = retiredPeakOutcome()
    check("driverHeldPeak counts the buffers the driver holds over the current and the retired pools (two re-enables of 11 = 22)", good.ok, detail: good.reason)
    bad = retiredPeakOutcome(mutation: 8)   // MKDL_INPUT_MUTATION_PEAK_CURRENT_POOL_ONLY
    negativeControl("a peak counter that scans only the pool that is allocating", caught: caughtBy(bad, "driverHeldPeak is"), reason: bad.reason)
    runProbePoolChecks()
}

// ---- dlk-probe-pool: the tool's engine over the same detached input (no card) -----------------------------------------------------------

/// The lines of one engine run, parsed.
private struct PoolRun {
    var lines: [[String: Any]] = []
    var summary = PoolProbeSummary()
    func events(_ name: String) -> [[String: Any]] { lines.filter { ($0["event"] as? String) == name } }
    /// The per-second `allocationFailuresDelta` of the status lines.
    var failureDeltas: [Int64] { events("status").map { ($0["allocationFailuresDelta"] as? NSNumber)?.int64Value ?? -1 } }
    var reenableAnswers: [String] { events("reenable").map { $0["enableHresult"] as? String ?? "?" } }
}

private func probeRun(pool: Int32 = 0, lookAhead: Int32, mutation: Int32 = 0, seconds: Double = 5, reenable: Int = 6, lockDirectory: URL? = nil) -> PoolRun {
    var run = PoolRun()
    let options = PoolProbeOptions(persistentID: 0x1234, pool: pool, seconds: seconds, reenableCount: reenable, lockDirectory: lockDirectory,
                                   simulation: PoolProbeSimulation(lookAhead: lookAhead, mutation: mutation))
    var texts: [String] = []
    run.summary = PoolProbe(options: options) { texts.append($0) }.run()
    run.lines = texts.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    return run
}

/// What the owner of a card run wants to read: the per-second lines carry no refusal, every re-enable answered S_OK.
private func probeOutcome(_ run: PoolRun, wantRefusals: Bool = false) -> Outcome {
    var outcome = Outcome()
    let deltas = run.failureDeltas
    outcome.expect(!deltas.isEmpty, "no status line")
    let refused = deltas.filter { $0 != 0 }.count
    if wantRefusals {
        outcome.expect(refused > 0, "no per-second line shows a refused allocation")
    } else {
        outcome.expect(refused == 0, "\(refused) of \(deltas.count) per-second lines show refused allocations (worst second \(run.summary.worstSecond): \(run.summary.worstSecondFailures))")
    }
    let answers = run.reenableAnswers
    outcome.expect(answers.count == 6 && answers.allSatisfy { $0 == "0x00000000" }, "re-enable answers \(answers)")
    outcome.expect(run.summary.exitCode == 0, "exit code \(run.summary.exitCode)")
    return outcome
}

private func probeLockOutcome() -> Outcome {
    var outcome = Outcome()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dlk-probe-pool-check-\(getpid())")
    defer { try? FileManager.default.removeItem(at: directory) }
    // Another process holds the lock: the engine says who and exits 9 without touching the device.
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let path = directory.appendingPathComponent("\(Int64(0x1234)).lock").path
    let other = open(path, O_RDWR | O_CREAT, 0o644)
    guard other >= 0, flock(other, LOCK_EX | LOCK_NB) == 0 else { return Outcome(problems: ["could not take the lock for the test"]) }
    _ = "MK Wall (pid 42)".withCString { pwrite(other, $0, strlen($0), 0) }
    let held = probeRun(lookAhead: 11, lockDirectory: directory)
    outcome.expect(held.summary.exitCode == 9, "a held lock gave exit code \(held.summary.exitCode), not 9")
    outcome.expect((held.events("card-locked").first?["heldBy"] as? String) == "MK Wall (pid 42)", "the holder was not named: \(held.lines)")
    outcome.expect(held.events("start").isEmpty, "the run started although the lock was held")
    flock(other, LOCK_UN)
    close(other)
    // Free: it runs, and the file is empty again afterwards.
    let free = probeRun(lookAhead: 11, lockDirectory: directory)
    outcome.expect(free.summary.exitCode == 0, "a free lock gave exit code \(free.summary.exitCode)")
    outcome.expect(((try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data([1])).isEmpty, "the lock file was not truncated on release")
    return outcome
}

private func probeToolOutcome() -> Outcome {
    var outcome = Outcome()
    guard let exe = Bundle.main.executableURL else { return Outcome(problems: ["no executable URL"]) }
    let url = exe.deletingLastPathComponent().appendingPathComponent("dlk-probe-pool")
    guard FileManager.default.isExecutableFile(atPath: url.path) else { return Outcome(problems: ["dlk-probe-pool is not built next to the check runner"]) }
    let process = Process()
    process.executableURL = url
    process.arguments = ["--self-test-simulated"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return Outcome(problems: ["dlk-probe-pool: \(error)"]) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    outcome.expect(process.terminationStatus == 0 && String(decoding: data, as: UTF8.self).contains("pool-probe: OK"), "dlk-probe-pool self-test: status \(process.terminationStatus)")
    return outcome
}

private func runProbePoolChecks() {
    section("dlk-probe-pool: the tool's engine over the detached input (a modelled driver queue of 12)")
    var good = probeOutcome(probeRun(lookAhead: 12))
    check("default pool, driver queue 12: no per-second line shows a refusal, every re-enable answers S_OK", good.ok, detail: good.reason)
    good = probeOutcome(probeRun(pool: 12, lookAhead: 12), wantRefusals: true)
    check("pool 12, driver queue 12: the refusals show in the per-second lines and the re-enables still answer S_OK (fresh pool each time)", good.ok, detail: good.reason)
    var bad = probeOutcome(probeRun(pool: 12, lookAhead: 12))
    negativeControl("an engine run with pool 12 and a driver queue of 12 judged by the zero-refusal rule", caught: caughtBy(bad, "show refused allocations"), reason: bad.reason)
    bad = probeOutcome(probeRun(pool: 16, lookAhead: 11, mutation: 5))   // MKDL_INPUT_MUTATION_REENABLE_KEEPS_POOL
    negativeControl("a re-enable loop over a bridge that keeps the pool while the driver still holds buffers of it", caught: caughtBy(bad, "show refused allocations", "re-enable answers"), reason: bad.reason)
    good = probeLockOutcome()
    check("the card lock: a held lock is named and exits 9, a free one is held during the run and truncated afterwards", good.ok, detail: good.reason)
    good = probeToolOutcome()
    check("dlk-probe-pool runs its hidden simulated self-test", good.ok, detail: good.reason)
}
