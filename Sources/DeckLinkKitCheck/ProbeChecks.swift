import CoreVideo
import DeckLinkKit
import DeckLinkKitCore
import DeckLinkKitProbes
import DeckLinkKitTesting
import Foundation

// v0.2.0: dlk-probe-keyer's engine over the fake SDK, before it meets a card. The card session it is made for: on air keyed, a live level
// change, an injected stall (the device stays plugged in) with one re-open that must key again, disableKeyer on air, and a cable pull
// with a replug. The checks read the fake card's keyer, not the probe's own report: a probe that only believes itself proves nothing.

private let probeDevice = FakeDevice.synthetic(persistentID: 0x2002, modelName: "UltraStudio HD Mini", displayName: "UltraStudio HD Mini",
                                               externalKeying: true)
private let probeID = DeviceID(persistentID: 0x2002)
private let fullKey = KeyerSetting(external: true, level: 255)

private struct ProbeRun {
    var summary: KeyerProbeSummary
    var fake: FakeDeckLink
    var lines: [String]
    /// What the fake card keyed at the moment the probe logged "recovered" or "replugged" (the run closes the output at its end, and
    /// the keyer goes off with it).
    var cardKeyerWhenBack: KeyerSetting?
    /// How often the probe listed the attached devices (each list is a fresh IDeckLinkIterator and a snapshot of every device).
    var deviceListings: Int
    /// Events that were logged on a thread other than the one that called `run()`.
    var offOwnerEvents: [String]
    /// How long `run()` took.
    var seconds: Double
}

/// Counts `attachedDevices()`. MK Studio's lesson (`device_enum.cpp`, 2026): creating and releasing DeckLink iterators on a timer next
/// to a live output crashed the app (SIGSEGV, `_dispatch_bug_kevent_vanished`). A waiting loop must follow the discovery's events, not
/// list the devices again and again.
private final class CountingFactory: OutputBackendFactory, @unchecked Sendable {
    let inner: FakeDeckLink
    private let lock = NSLock()
    private var listings = 0
    private var opens = 0
    /// Called with the number of this open (1 = the first), before the fake answers. It may do things (deliver an arrival, as the driver
    /// does while an open fails); an HRESULT it returns is the answer, nil lets the fake answer.
    var openHook: (@Sendable (Int) -> Int32?)?
    init(_ inner: FakeDeckLink) { self.inner = inner }
    var count: Int { lock.lock(); defer { lock.unlock() }; return listings }
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) {
        lock.lock(); opens += 1; let n = opens; lock.unlock()
        if let hr = openHook?(n) { return (nil, hr) }
        return inner.openOutput(persistentID: persistentID)
    }
    func attachedDevices() -> [DeviceCapabilities] {
        lock.lock(); listings += 1; lock.unlock()
        return inner.attachedDevices()
    }
}

private func runProbe(_ options: KeyerProbeOptions, scenario: FakeDeckLink.Scenario = .healthy, discovery custom: DiscoveryBackend? = nil,
                      device: FakeDevice = probeDevice, openHook: (@Sendable (Int, FakeDiscovery) -> Int32?)? = nil,
                      onEvent: ((String, FakeDeckLink, FakeDiscovery) -> Void)? = nil) -> ProbeRun {
    let fake = FakeDeckLink(devices: [device], framePeriod: framePeriod)
    let discovery = FakeDiscovery(devices: [device])
    fake.setScenario(scenario)
    let lines = LineBox()
    let counting = CountingFactory(fake)
    if let openHook { counting.openHook = { openHook($0, discovery) } }
    let owner = pthread_self()
    let probe = KeyerProbe(options: options, factory: counting, discovery: custom ?? discovery, log: { line in
        lines.append(line)
        if pthread_equal(pthread_self(), owner) == 0 { lines.offOwner(line) }
        if line.contains("\"event\":\"recovered\"") || line.contains("\"event\":\"replugged\"") {
            lines.cardKeyer = fake.backends.last?.keyer
        }
        onEvent?(line, fake, discovery)
    })
    let began = Date()
    let summary = probe.run()
    return ProbeRun(summary: summary, fake: fake, lines: lines.all, cardKeyerWhenBack: lines.cardKeyer, deviceListings: counting.count,
                    offOwnerEvents: lines.offOwnerLines, seconds: Date().timeIntervalSince(began))
}

private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var off: [String] = []
    nonisolated(unsafe) var cardKeyer: KeyerSetting?
    func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    func offOwner(_ line: String) { lock.lock(); off.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    var offOwnerLines: [String] { lock.lock(); defer { lock.unlock() }; return off }
}

private func isEvent(_ line: String, _ name: String) -> Bool { line.contains("\"event\":\"\(name)\"") }

private func events(_ lines: [String]) -> [String] {
    lines.compactMap { line in
        guard let data = line.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return object["event"] as? String
    }
}

private let eFail = Int32(bitPattern: 0x8000_4005)

/// The pool slots of the card's backend that do not hold the pattern of the start that is on air. A slot that was never filled is all
/// zero, or holds the bytes of an earlier buffer (a fresh pixel buffer is not zeroed): the pattern has a ramp that ends at alpha 255, and
/// an opaque box whose blue channel is the fill's stamp, the same in every slot of one start. The slot whose stamp is not the newest one,
/// or that has no box, was not filled by this start.
private func unfilledPoolSlots(_ backend: FakeOutputBackend?) -> [Int] {
    guard let backend else { return [-1] }
    var stamps: [UInt8?] = []
    var index: Int32 = 0
    while let buffer = backend.poolBuffer(index) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var stamp: UInt8?
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let ramp = base.load(fromByteOffset: (width - 1) * 4 + 3, as: UInt8.self)
            let row = base + (height * 2 / 3 + 2) * rowBytes   // inside the box rows of the bottom half
            for x in 0..<width where row.load(fromByteOffset: x * 4 + 3, as: UInt8.self) == 255 {
                if ramp == 255 { stamp = row.load(fromByteOffset: x * 4, as: UInt8.self) }
                break
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        stamps.append(stamp)
        index += 1
    }
    if index == 0 { return [-2] }
    let newest = stamps.compactMap { $0 }.max()
    return stamps.indices.filter { stamps[$0] == nil || stamps[$0] != newest }
}

/// On air keyed, a live level change and back, then an injected stall: one re-open, and the NEW card must key again.
/// `forgetKeyerAtStall`: the kit's re-open forgets the held keyer from the moment the stall is logged (a negative control that must fail
/// ONLY for what the re-opened card does, never earlier).
private func stallReopenOutcome(forgetKeyerAtStall: Bool = false) -> Outcome {
    var outcome = Outcome()
    defer { OutputSession.mutation = .none }
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 2.5, levelSteps: true, stallAfter: 0.9)) { line, _, _ in
        if forgetKeyerAtStall, isEvent(line, "stall") { OutputSession.mutation = .enableForgetsHeldKeyer }
    }
    let names = events(run.lines)
    outcome.expect(names.count == run.lines.count, "\(run.lines.count - names.count) log lines are not JSON with an event")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode): \(run.lines.filter { $0.contains("step-failed") || $0.contains("error") })")
    outcome.expect(run.summary.keyedOnAir, "not keyed on air")
    outcome.expect(run.summary.levelStepFailures.isEmpty, "level steps failed: \(run.summary.levelStepFailures)")
    outcome.expect((run.fake.backends.first?.callCount("KeyerEnable") ?? 0) >= 3,
                   "the live level changes did not reach the card (\(run.fake.backends.first?.callCount("KeyerEnable") ?? 0) KeyerEnable)")
    outcome.expect(run.summary.stalls >= 1, "the injected stall was not reported")
    outcome.expect(run.summary.reopen == "\(ReopenResult.reopened)", "re-open: \(run.summary.reopen ?? "none")")
    outcome.expect(run.summary.recoveredAfterReopen, "no completion after the re-open")
    outcome.expect(run.fake.backends.count == 2, "\(run.fake.backends.count) backends, not 2")
    outcome.expect(run.cardKeyerWhenBack == fullKey,
                   "after the re-open the card keys \(String(describing: run.cardKeyerWhenBack)): fill without key")
    outcome.expect(names.contains("stall-injected") && names.contains("stall") && names.contains("recovered"),
                   "events \(names.filter { $0 != "status" })")
    return outcome
}

/// disableKeyer on air: the result is reported, and the keyer goes off before the output (not left for the release to do).
private func disableOnAirOutcome() -> Outcome {
    var outcome = Outcome()
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 1.2, disableOnAir: true))
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode)")
    outcome.expect(run.summary.disableResult == .ok, "disableKeyer answered \(String(describing: run.summary.disableResult))")
    let calls = run.fake.backends.first?.calls ?? []
    if let off = calls.lastIndex(of: "KeyerDisable"), let release = calls.firstIndex(of: "ReleaseOutput") {
        outcome.expect(off < release, "the keyer went off only with the release: \(calls.suffix(6))")
    } else {
        outcome.expect(false, "no KeyerDisable or ReleaseOutput in \(calls.suffix(6))")
    }
    return outcome
}

/// The pool is filled before the first start: every buffer of the card holds the pattern, not only slot 0 (`acquire` hands out the
/// first free slot, so a fill loop that recycles each frame at once fills slot 0 again and again).
private func poolPatternOutcome(fillsOneSlotOnly: Bool = false) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = fillsOneSlotOnly ? .fillsOneSlotOnly : .none
    defer { KeyerProbe.mutation = .none }
    let seen = Counter()
    let unfilled = SlotBox()
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 0.8)) { line, fake, _ in
        guard isEvent(line, "on-air"), seen.count == 0 else { return }
        seen.add()
        unfilled.slots = unfilledPoolSlots(fake.backends.first)
    }
    outcome.expect(seen.count == 1, "never on air")
    outcome.expect(unfilled.slots.isEmpty, "pool slots without the pattern on air: \(unfilled.slots)")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode)")
    return outcome
}

private final class SlotBox: @unchecked Sendable {
    nonisolated(unsafe) var slots: [Int] = []
}

/// A cable pull on air: the device goes away; the one re-open fails, the probe waits for the device to come back and goes on air keyed
/// again.
private func replugOutcome() -> Outcome {
    var outcome = Outcome()
    let pulled = Counter()
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 2.0, replugWait: 5)) { line, fake, discovery in
        guard isEvent(line, "on-air"), pulled.count == 0 else { return }
        pulled.add()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            fake.unplug(persistentID: 0x2002)          // the card side: the open backend goes away, a new open fails
            discovery.unplug(persistentID: 0x2002)     // and the discovery reports the removal
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                fake.plug(probeDevice)
                discovery.plug(probeDevice)
            }
        }
    }
    outcome.expect(pulled.count == 1, "never on air, so no cable pull")
    outcome.expect(run.summary.deviceRemoved, "the probe did not see the device go")
    outcome.expect(run.summary.reopen?.hasPrefix("failed") == true, "re-open with the device gone: \(run.summary.reopen ?? "none")")
    outcome.expect(run.summary.backOnAirAfterReplug, "not back on air after the replug")
    outcome.expect(run.cardKeyerWhenBack == fullKey, "after the replug the card keys \(String(describing: run.cardKeyerWhenBack))")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode): \(run.lines.filter { $0.contains("step-failed") })")
    outcome.expect(run.deviceListings == 0,
                   "the probe listed the devices \(run.deviceListings) times while it waited (a fresh iterator each time, MK Studio's crash pattern)")
    outcome.expect(events(run.lines).contains("device-removed"), "the removal of the device was not logged")
    outcome.expect(run.offOwnerEvents.isEmpty,
                   "log lines written off the owner thread (on the SDK's thread a blocked stdout would block the driver): \(run.offOwnerEvents.prefix(2))")
    return outcome
}

/// Desktop Video 16.5 over Thunderbolt (the Monitor 3G, 2026-11-22): a cable pull sends no removal at all, neither from the discovery
/// nor to the open output; only the replug arrives. The failed re-open (no device) is the only sign that the device went, and the
/// arrival is the sign that it is back. Before the fix the probe waited for a removal that never came and failed after replugWait.
/// The real driver also sends its own arrival for every attached device a few milliseconds after the discovery is installed, on its
/// thread, which can be after the probe went on air (the second card run, 2026-11-22): that arrival is not a replug.
private func pullWithoutRemovalOutcome(mutation: KeyerProbeMutation = .none) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = mutation
    defer { KeyerProbe.mutation = .none }
    let pulled = Counter()
    let run = runProbe(KeyerProbeOptions(device: monitorID, seconds: 2.0, replugWait: 3, keyer: false), device: monitorDevice) { line, fake, discovery in
        if isEvent(line, "start") {
            fake.announcesRemoval = false
            discovery.reportsRemovals = false
        }
        guard isEvent(line, "on-air"), pulled.count == 0 else { return }
        pulled.add()
        discovery.plug(monitorDevice)   // the driver's own late arrival for the attached device, after on-air: not a replug
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            fake.unplug(persistentID: 0x3003)
            discovery.unplug(persistentID: 0x3003)   // silent: the driver says nothing
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                fake.plug(monitorDevice)
                discovery.plug(monitorDevice)          // the replug is heard
            }
        }
    }
    outcome.expect(pulled.count == 1, "never on air, so no cable pull")
    outcome.expect(run.summary.reopen?.hasPrefix("failed") == true, "re-open with the device gone: \(run.summary.reopen ?? "none")")
    outcome.expect(run.summary.deviceRemoved, "a re-open that answers 'no device' was not taken as the device gone")
    outcome.expect(run.summary.backOnAirAfterReplug, "not back on air after a replug that only sent an arrival")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode): \(run.lines.filter { $0.contains("step-failed") })")
    outcome.expect(!run.lines.contains { $0.contains("the device to go") }, "the probe waited for a removal the driver never sends")
    outcome.expect(run.deviceListings == 0, "the probe listed the devices \(run.deviceListings) times instead of waiting for the arrival")
    return outcome
}

/// Desktop Video 16.5 sends its late first arrival for the attached device while the re-open's own open is failing: the open has
/// answered "no device", the arrival was delivered INSIDE it, and the real replug comes later. The arrival is not the replug: the probe
/// must wait for the real one (review finding 9). Forced, not raced: the arrival is delivered by the factory inside the failing open.
private func arrivalDuringFailingOpenOutcome(mutation: KeyerProbeMutation = .none) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = mutation
    defer { KeyerProbe.mutation = .none }
    let run = runProbe(KeyerProbeOptions(device: monitorID, seconds: 2.0, stallAfter: 0.9, replugWait: 3, keyer: false), device: monitorDevice,
                       openHook: { n, discovery in
                           if n == 2 { discovery.plug(monitorDevice) }   // the re-open's open (the first was the start): the arrival comes inside it
                           return nil
                       }) { line, fake, discovery in
        if isEvent(line, "start") {
            fake.announcesRemoval = false
            discovery.reportsRemovals = false
        }
        if isEvent(line, "stall") {   // the cable pull: silent, before the re-open
            fake.unplug(persistentID: 0x3003)
            discovery.unplug(persistentID: 0x3003)
        }
        if isEvent(line, "reopen") {   // the real replug, 0.8 s after the failed re-open
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
                fake.plug(monitorDevice)
                discovery.plug(monitorDevice)
            }
        }
    }
    outcome.expect(run.summary.reopen?.hasPrefix("failed") == true, "re-open with the device gone: \(run.summary.reopen ?? "none")")
    outcome.expect(run.summary.deviceRemoved, "a re-open that answers 'no device' was not taken as the device gone")
    outcome.expect(!run.lines.contains { isEvent($0, "error") }, "the probe went on air before the real replug: \(run.lines.filter { isEvent($0, "error") }.prefix(1))")
    outcome.expect(run.summary.backOnAirAfterReplug, "not back on air after the real replug")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode): \(run.lines.filter { $0.contains("step-failed") || $0.contains("\"error\"") }.prefix(2))")
    return outcome
}

/// Desktop Video 16.5 over Thunderbolt: the genuine replug lands INSIDE the failed re-open (the card is available again, its arrival is
/// delivered, and the open itself still answers NO_DEVICE, 0x80FF0001), and no further event comes. The cutoff for "an arrival after the
/// stall" is taken before the re-open, so this arrival counts: the probe recovers at once. With the old cutoff (sampled after the failed
/// open) the arrival became the cutoff and the probe waited until replugWait ran out with the card present (review 3). `explicitRemoval`:
/// the removal is delivered in the same window, before the arrival.
private final class FakeBox: @unchecked Sendable {
    nonisolated(unsafe) var fake: FakeDeckLink?
}

private func replugInsideFailedOpenOutcome(explicitRemoval: Bool, mutation: KeyerProbeMutation = .none) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = mutation
    defer { KeyerProbe.mutation = .none }
    let box = FakeBox()
    let run = runProbe(KeyerProbeOptions(device: monitorID, seconds: 2.0, stallAfter: 0.9, replugWait: 2, keyer: false), device: monitorDevice,
                       openHook: { n, discovery in
                           guard n == 2 else { return nil }   // the re-open's open (the first was the start)
                           if explicitRemoval { discovery.unplug(persistentID: 0x3003) }
                           box.fake?.plug(monitorDevice)       // the card is available again ...
                           discovery.plug(monitorDevice)       // ... its arrival is delivered inside the open ...
                           return Int32(bitPattern: 0x80FF_0001)   // ... and the open still answers NO_DEVICE; no further event comes
                       }) { line, fake, discovery in
        if isEvent(line, "start") {
            box.fake = fake
            if !explicitRemoval {
                fake.announcesRemoval = false
                discovery.reportsRemovals = false
            }
        }
        if isEvent(line, "stall") {   // the cable pull, before the re-open
            fake.unplug(persistentID: 0x3003)
            discovery.unplug(persistentID: 0x3003)
        }
    }
    outcome.expect(run.summary.reopen?.hasPrefix("failed") == true, "re-open: \(run.summary.reopen ?? "none")")
    outcome.expect(run.summary.deviceRemoved, "a re-open that answers 'no device' was not taken as the device gone")
    outcome.expect(run.summary.backOnAirAfterReplug, "not back on air: the replug that arrived inside the failed open was discarded")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode): \(run.lines.filter { $0.contains("step-failed") }.prefix(2))")
    outcome.expect(!events(run.lines).contains("waiting"), "the probe waited with the card present")
    return outcome
}

/// Review 4: the discovery's thread is paused between "sequence moved" and "arrival published" (the hook), and the owner's re-open fails
/// and reads the events right then. The arrival is published only once the probe waits. With a coherent publication nothing is visible
/// yet, the arrival comes after the cutoff and counts; with two atomics the sequence N is the cutoff and the arrival N is not above it.
private func arrivalBetweenPublicationsOutcome(mutation: KeyerProbeMutation = .none) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = mutation
    let paused = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let reached = Counter()
    let armed = Counter()   // the discovery's first arrival (the attached device, at its start) must pass the gate
    KeyerProbe.arrivalGate = { _ in
        guard armed.count > 0 else { return }
        reached.add()
        paused.signal()
        _ = release.wait(timeout: .now() + 5)   // bounded: never a hang in the check process
    }
    defer {
        KeyerProbe.arrivalGate = nil
        KeyerProbe.mutation = .none
        release.signal()
    }
    let box = FakeBox()
    // seconds 3.5: the stall (injected at 0.9 s) and the failed re-open must land inside the run even on a slow Mac.
    let run = runProbe(KeyerProbeOptions(device: monitorID, seconds: 3.5, stallAfter: 0.9, replugWait: 1.5, keyer: false), device: monitorDevice,
                       openHook: { n, discovery in
                           guard n == 2 else { return nil }   // the re-open's open
                           box.fake?.plug(monitorDevice)
                           armed.add()
                           Thread.detachNewThread { discovery.plug(monitorDevice) }   // the discovery's thread: stops at the gate
                           _ = paused.wait(timeout: .now() + 2)
                           return Int32(bitPattern: 0x80FF_0001)
                       }) { line, fake, discovery in
        if isEvent(line, "start") {
            box.fake = fake
            fake.announcesRemoval = false
            discovery.reportsRemovals = false
        }
        if isEvent(line, "stall") {
            fake.unplug(persistentID: 0x3003)
            discovery.unplug(persistentID: 0x3003)
        }
        if isEvent(line, "waiting") { release.signal() }   // the probe reads the events again: now the arrival is published
    }
    // "not exercised" problems: the gate was not reached inside the failed re-open, so the lost arrival cannot be judged.
    outcome.expect(reached.count == 1, "not exercised: the discovery's arrival reached the gate \(reached.count) times, not once (the stall missed the window?)")
    outcome.expect(run.summary.reopen?.hasPrefix("failed") == true, "not exercised: re-open: \(run.summary.reopen ?? "none"), not a failed open")
    outcome.expect(run.summary.backOnAirAfterReplug,
                   "the arrival that was published between the two steps was lost: the probe waited for an arrival it had already been given ("
                   + "\(run.lines.filter { $0.contains("step-failed") }.prefix(1)))")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode)")
    return outcome
}

/// Review 4 (minor): the replug is delivered from the "reopen" log line, that is after the failed open ended. The wait accepts it as it
/// is; no listing of the devices (a fresh iterator next to a card) is needed for an event outside the open.
private func arrivalAfterOpenOutcome(mutation: KeyerProbeMutation = .none) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = mutation
    defer { KeyerProbe.mutation = .none }
    let run = runProbe(KeyerProbeOptions(device: monitorID, seconds: 2.0, stallAfter: 0.9, replugWait: 2, keyer: false), device: monitorDevice,
                       openHook: { n, _ in n == 2 ? Int32(bitPattern: 0x80FF_0001) : nil }) { line, fake, discovery in
        if isEvent(line, "start") {
            fake.announcesRemoval = false
            discovery.reportsRemovals = false
        }
        if isEvent(line, "stall") {
            fake.unplug(persistentID: 0x3003)
            discovery.unplug(persistentID: 0x3003)
        }
        if isEvent(line, "reopen") {   // the owner thread, after the open and before the listing decision
            fake.plug(monitorDevice)
            discovery.plug(monitorDevice)
        }
    }
    outcome.expect(run.summary.backOnAirAfterReplug, "not back on air (not exercised): \(run.lines.filter { $0.contains("step-failed") }.prefix(1))")
    outcome.expect(run.deviceListings == 0, "the probe listed the devices \(run.deviceListings) time(s) for an arrival that came after the open")
    return outcome
}

private final class SummaryBox: @unchecked Sendable {
    nonisolated(unsafe) var summary: KeyerProbeSummary?
}

/// Runs the engine directly with options that cannot be run; it must return the usage exit code (2) before it starts anything. Each run
/// has 3 s: a probe that stays on air for ever (infinite seconds) is reported, not waited for.
private func keyerRefusesOutcome(_ cases: [(seconds: Double, stallAfter: Double?, replugWait: Double)]) -> Outcome {
    var outcome = Outcome()
    for item in cases {
        let finished = DispatchSemaphore(value: 0)
        let box = SummaryBox()
        let lines = LineBox()
        let options = KeyerProbeOptions(device: probeID, seconds: item.seconds, stallAfter: item.stallAfter, replugWait: item.replugWait)
        let thread = Thread {
            let fake = FakeDeckLink(devices: [probeDevice], framePeriod: framePeriod)
            box.summary = KeyerProbe(options: options, factory: fake, discovery: FakeDiscovery(devices: [probeDevice]),
                                     log: { lines.append($0) }).run()
            finished.signal()
        }
        thread.start()
        let label = "seconds \(item.seconds), stallAfter \(String(describing: item.stallAfter)), replugWait \(item.replugWait)"
        guard finished.wait(timeout: .now() + 3) == .success else {
            outcome.expect(false, "\(label): the engine did not return within 3 s")
            continue
        }
        outcome.expect(box.summary?.exitCode == 2, "\(label): exit \(String(describing: box.summary?.exitCode)), not 2")
        outcome.expect(!lines.all.contains { isEvent($0, "start") || isEvent($0, "on-air") }, "\(label): the run started")
    }
    return outcome
}

/// A re-open answered NO_RUNTIME (0x80FF0002: Desktop Video not running or not reachable) is not a cable pull: no wait for a replug,
/// a failure of its own at once (review finding 9; `DeckLinkError.isDeviceGone` includes it and stays as it is).
private func noRuntimeOnReopenOutcome(mutation: KeyerProbeMutation = .none) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = mutation
    defer { KeyerProbe.mutation = .none }
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 2.5, stallAfter: 0.9, replugWait: 1.5),
                       openHook: { n, _ in n == 2 ? Int32(bitPattern: 0x80FF_0002) : nil })
    outcome.expect(run.summary.reopen?.contains("80FF0002") == true, "re-open: \(run.summary.reopen ?? "none")")
    outcome.expect(!run.summary.deviceRemoved, "NO_RUNTIME was taken for a pulled cable")
    outcome.expect(!events(run.lines).contains("waiting"), "the probe waited for a replug after NO_RUNTIME")
    outcome.expect(run.summary.exitCode == 8, "exit \(run.summary.exitCode), not 8")
    outcome.expect(run.lines.contains { $0.contains("step-failed") && $0.contains("NO_RUNTIME") }, "no failure of its own that names NO_RUNTIME")
    outcome.expect(run.seconds < 4, "took \(Int(run.seconds)) s: it waited instead of failing fast")
    return outcome
}

/// A cable pull, and the replacement card is silent (the stuck driver): it must not count as back on air. The counter of completions
/// is per start, not for the whole run.
private func silentReplacementOutcome(baselineWholeRun: Bool = false) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = baselineWholeRun ? .baselineWholeRun : .none
    defer { KeyerProbe.mutation = .none }
    let pulled = Counter()
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 2.0, replugWait: 5)) { line, fake, discovery in
        guard isEvent(line, "on-air"), pulled.count == 0 else { return }
        pulled.add()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            fake.unplug(persistentID: 0x2002)
            discovery.unplug(persistentID: 0x2002)
            fake.setScenario(.neverCompletes, for: 0x2002)   // the replacement card takes frames and never completes one
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                fake.plug(probeDevice)
                discovery.plug(probeDevice)
            }
        }
    }
    outcome.expect(pulled.count == 1, "never on air, so no cable pull")
    outcome.expect(!run.summary.backOnAirAfterReplug, "a silent replacement card counted as back on air")
    outcome.expect(run.summary.exitCode != 0, "exit 0 with a silent replacement card")
    outcome.expect(run.lines.contains { $0.contains("step-failed") && $0.contains("no completion") }, "no step failure for the silent card")
    return outcome
}

/// A re-open that fails while the card is still attached (no removal seen) is a step failure now, not a 5 s wait for an unplug.
private func reopenFailsOnConnectedCardOutcome() -> Outcome {
    var outcome = Outcome()
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 2.5, stallAfter: 0.9, replugWait: 5)) { line, fake, _ in
        if isEvent(line, "stall") { fake.setScenario(.failsCall("EnableVideoOutput", eFail), for: 0x2002) }
    }
    outcome.expect(run.summary.reopen?.hasPrefix("failed") == true, "re-open: \(run.summary.reopen ?? "none")")
    outcome.expect(run.summary.exitCode == 8, "exit \(run.summary.exitCode), not 8 (a step failed)")
    outcome.expect(!run.summary.deviceRemoved, "the probe took a failed re-open on a connected card for a cable pull")
    outcome.expect(!events(run.lines).contains("waiting"), "the probe waited for an unplug that never came")
    outcome.expect(run.lines.contains { $0.contains("step-failed") && $0.contains("re-open") }, "no step failure that names the re-open")
    outcome.expect(run.seconds < 4, "took \(Int(run.seconds)) s: it waited instead of failing fast")
    return outcome
}

/// The unplug and the plug both happen before the wait starts (a fast replug): the probe must still count it as the card coming back.
private func fastReplugOutcome() -> Outcome {
    var outcome = Outcome()
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 2.5, stallAfter: 0.9, replugWait: 5)) { line, fake, discovery in
        if isEvent(line, "stall") { fake.setScenario(.failsCall("EnableVideoOutput", eFail), for: 0x2002) }   // the re-open fails
        if isEvent(line, "reopen") {   // before the probe looks at the result: gone and back again
            fake.setScenario(.healthy, for: 0x2002)
            discovery.unplug(persistentID: 0x2002)
            discovery.plug(probeDevice)
        }
    }
    outcome.expect(run.summary.deviceRemoved, "the removal was lost")
    outcome.expect(run.summary.backOnAirAfterReplug, "not back on air after an unplug and plug before the wait")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode): \(run.lines.filter { $0.contains("step-failed") })")
    outcome.expect(!events(run.lines).contains("waiting"), "the probe waited for events that had already happened")
    return outcome
}

/// A discovery that cannot start: a run that needs a replug must say so at once.
private final class FailingDiscovery: DiscoveryBackend, @unchecked Sendable {
    func start(onArrived: @escaping @Sendable (Int64, DeviceCapabilities?, Bool) -> Void,
               onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult { .failed(hr: 0x8000_4005) }
    func stop() {}
}

private func discoveryFailsOutcome() -> Outcome {
    var outcome = Outcome()
    let pulled = Counter()
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 2.0, replugWait: 5), discovery: FailingDiscovery()) { line, fake, _ in
        guard isEvent(line, "on-air"), pulled.count == 0 else { return }
        pulled.add()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { fake.unplug(persistentID: 0x2002) }
    }
    outcome.expect(run.lines.contains { isEvent($0, "discovery") && $0.contains("failed") }, "the result of discovery.start was not logged")
    outcome.expect(run.summary.exitCode == 8, "exit \(run.summary.exitCode), not 8")
    outcome.expect(run.lines.contains { $0.contains("step-failed") && $0.contains("discovery") }, "no step failure that names the discovery")
    outcome.expect(run.seconds < 4, "took \(Int(run.seconds)) s: it waited for events that cannot come")
    return outcome
}

/// `--disable-on-air`, then a stall: the re-open has no keyer, and that is what the card was keying when the stall was reported.
private func disableThenStallOutcome() -> Outcome {
    var outcome = Outcome()
    // The disable comes at 0.8 of the run and the stall after it; the watchdog needs about 0.5 to 0.8 s (25 periods plus the queued
    // frames) to report it before the run ends. 5 s with the stall at 4.1 left 0.9 s and failed once at the lowest priority; 8 s with
    // the stall at 6.5 leaves 1.5 s.
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 8, stallAfter: 6.5, disableOnAir: true))
    outcome.expect(run.summary.disableResult == .ok, "disableKeyer answered \(String(describing: run.summary.disableResult))")
    outcome.expect(run.summary.reopen == "\(ReopenResult.reopened)", "re-open: \(run.summary.reopen ?? "none")")
    outcome.expect(run.summary.recoveredAfterReopen, "no completion after the re-open")
    outcome.expect(run.summary.keyerAfterReopen == nil, "the re-open keys \(String(describing: run.summary.keyerAfterReopen)) after disableKeyer")
    outcome.expect(run.summary.exitCode == 0, "exit \(run.summary.exitCode): \(run.lines.filter { $0.contains("step-failed") })")
    return outcome
}

/// A second stall after the one re-open: the card is stalled again, and that is a step failure (exit 8), not a log line.
private func secondStallOutcome(toleratesSecondStall: Bool = false) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = toleratesSecondStall ? .toleratesSecondStall : .none
    defer { KeyerProbe.mutation = .none }
    let run = runProbe(KeyerProbeOptions(device: probeID, seconds: 4, stallAfter: 0.9)) { line, fake, _ in
        if isEvent(line, "stall") { fake.setScenario(.stopsAfter(15), for: 0x2002) }   // the replacement card runs dry again
    }
    outcome.expect(run.summary.recoveredAfterReopen, "the re-open did not recover first")
    outcome.expect(run.summary.stalls >= 2, "\(run.summary.stalls) stalls, the second one was not reported")
    outcome.expect(run.summary.exitCode == 8, "exit \(run.summary.exitCode), not 8 after a stall that follows the re-open")
    outcome.expect(run.lines.contains { $0.contains("step-failed") && $0.contains("stall") }, "no step failure for the second stall")
    return outcome
}

/// Keeps the discovery handlers after `stop()` and calls them after the probe is gone, as a driver thread that was already inside
/// the handler might.
private final class RetainingDiscovery: DiscoveryBackend, @unchecked Sendable {
    nonisolated(unsafe) var arrived: (@Sendable (Int64, DeviceCapabilities?, Bool) -> Void)?
    nonisolated(unsafe) var removed: (@Sendable (Int64) -> Void)?
    func start(onArrived: @escaping @Sendable (Int64, DeviceCapabilities?, Bool) -> Void,
               onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult {
        arrived = onArrived
        removed = onRemoved
        return .ok
    }
    func stop() {}
}

private func lateHandlerOutcome() -> Outcome {
    var outcome = Outcome()
    let discovery = RetainingDiscovery()
    weak var weakProbe: KeyerProbe?
    do {
        let fake = FakeDeckLink(devices: [probeDevice], framePeriod: framePeriod)
        let probe = KeyerProbe(options: KeyerProbeOptions(device: probeID, seconds: 0.5), factory: fake, discovery: discovery, log: { _ in })
        weakProbe = probe
        _ = probe.run()
    }
    outcome.expect(weakProbe == nil, "the probe is still alive after run(): something holds it")
    for _ in 0..<1000 {   // a handler that runs after the probe is gone must touch nothing that is gone
        discovery.removed?(0x2002)
        discovery.arrived?(0x2002, probeDevice.capabilities, false)
    }
    return outcome
}

// MARK: --no-keyer: the same session on a card that cannot key

/// An UltraStudio Monitor 3G has no keyer: with `keyer: false` the probe must go on air without touching one, survive an injected stall
/// with one re-open, and come back after a cable pull, so the rest of v0.2.0 (guard, re-open, hot-plug) can be proven on that card.
private let monitorDevice = FakeDevice.synthetic(persistentID: 0x3003)
private let monitorID = DeviceID(persistentID: 0x3003)
private let otherCardDevice = FakeDevice.synthetic(persistentID: 0x4004)

/// Round 15 (review 14, finding 1): the hub reports a removal whose leaving PersistentID read failed as ID 0, which names no card. Another
/// card's such removal is no removal of the probe's card: when the re-open then fails while the probe's card is still attached, that is a
/// failed step, not a cable pull to wait out. Forced: card B's ID-0 removal is delivered inside the re-open's failing open.
private func otherCardZeroRemovalOutcome(mutation: KeyerProbeMutation = .none) -> Outcome {
    var outcome = Outcome()
    KeyerProbe.mutation = mutation
    defer { KeyerProbe.mutation = .none }
    let delivered = Counter()
    let run = runProbe(KeyerProbeOptions(device: monitorID, seconds: 2.0, stallAfter: 0.9, replugWait: 1, keyer: false), device: monitorDevice,
                       openHook: { n, discovery in
                           guard n == 2 else { return nil }   // the re-open's open (the first was the start)
                           discovery.plug(otherCardDevice)
                           discovery.reportsZeroOnRemoval = true
                           discovery.unplug(persistentID: 0x4004)   // card B leaves and its read fails: the removal names ID 0
                           delivered.add()
                           return Int32(bitPattern: 0x8000_4005)    // E_FAIL: the probe's card is attached, its open failed otherwise
                       })
    outcome.expect(delivered.count == 1, "not exercised: the re-open's open never ran")
    outcome.expect(run.summary.reopen?.hasPrefix("failed") == true, "not exercised: the re-open did not fail: \(run.summary.reopen ?? "none")")
    outcome.expect(!run.summary.deviceRemoved, "another card's ID-0 removal was taken for the removal of the probe's card")
    outcome.expect(run.lines.contains { $0.contains("still present") }, "the failed re-open of an attached card was not reported as a failed step")
    return outcome
}

private func noKeyerOutcome() -> Outcome {
    var outcome = Outcome()
    let stall = runProbe(KeyerProbeOptions(device: monitorID, seconds: 2.5, stallAfter: 0.9, keyer: false), device: monitorDevice)
    outcome.expect(stall.summary.exitCode == 0, "stall run: exit \(stall.summary.exitCode): \(stall.lines.filter { $0.contains("step-failed") || $0.contains("error") }.prefix(2))")
    outcome.expect(stall.summary.reopen == "\(ReopenResult.reopened)" && stall.summary.recoveredAfterReopen,
                   "stall run: re-open \(stall.summary.reopen ?? "none"), recovered \(stall.summary.recoveredAfterReopen)")
    let keyerCalls = stall.fake.backends.reduce(0) { $0 + $1.callCount("KeyerEnable") + $1.callCount("KeyerDisable") }
    outcome.expect(keyerCalls == 0, "stall run: the keyer of a card that cannot key was called \(keyerCalls) times")

    let pulled = Counter()
    let replug = runProbe(KeyerProbeOptions(device: monitorID, seconds: 2.0, replugWait: 5, keyer: false), device: monitorDevice) { line, fake, discovery in
        guard isEvent(line, "on-air"), pulled.count == 0 else { return }
        pulled.add()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            fake.unplug(persistentID: 0x3003)
            discovery.unplug(persistentID: 0x3003)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                fake.plug(monitorDevice)
                discovery.plug(monitorDevice)
            }
        }
    }
    outcome.expect(replug.summary.exitCode == 0 && replug.summary.backOnAirAfterReplug,
                   "replug run: exit \(replug.summary.exitCode), back on air \(replug.summary.backOnAirAfterReplug): \(replug.lines.filter { $0.contains("step-failed") || $0.contains("error") }.prefix(2))")
    return outcome
}

/// 2026-11-29 (card runs, Monitor 3G): dlk-probe-output kept 2 frames ahead and never re-timed, so after one hiccup every later frame
/// was late to the end (4 of 5 runs, from about 27 s), while OutputSession stayed on time. A model of a schedule against the card's
/// display clock: the clock advances one frame per completion; a 5-frame callback stall at completion 50; a frame scheduled for a time
/// less than one frame ahead of the clock is counted late. After the stall the probe must be back on time within a few completions.
private func probeOutputScheduleOutcome() -> Outcome {
    var outcome = Outcome()
    let duration: Int64 = 1000
    outcome.expect(DLKProbeOutputDepth(1) == 3 && DLKProbeOutputDepth(0) == 3 && DLKProbeOutputDepth(5) == 5,
                   "depth for minimum preroll 1/0/5 is \(DLKProbeOutputDepth(1))/\(DLKProbeOutputDepth(0))/\(DLKProbeOutputDepth(5)), not 3/3/5")
    outcome.expect(DLKProbeOutputRetime(10_000, duration, 3, 0, 1, 20_500) == 10_000, "a completed frame moved the schedule")
    outcome.expect(DLKProbeOutputRetime(30_000, duration, 3, 1, 1, 20_000) == 30_000, "a late frame moved a schedule that was far enough ahead")
    outcome.expect(DLKProbeOutputRetime(5_000, duration, 3, 1, 0, 0) == 6_000, "a late frame with an unreadable clock did not skip one frame")
    let depth = Int64(DLKProbeOutputDepth(1))
    var clock: Int64 = 0
    var next = depth * duration
    var lateAfterRecovery = 0
    for completion in 0..<200 {
        clock += duration
        if completion == 50 { clock += 5 * duration }   // the callback thread was held up for 5 frames
        let late = next < clock + duration
        if late && completion > 60 { lateAfterRecovery += 1 }
        next = DLKProbeOutputRetime(next, duration, Int32(depth), late ? 1 : 0, 1, clock)
        next += duration   // scheduled
    }
    outcome.expect(lateAfterRecovery == 0, "\(lateAfterRecovery) of the last 139 frames were still late after a 5-frame stall (never re-timed)")
    return outcome
}

func runProbeChecks() {
    section("dlk-probe-keyer (v0.2.0): the card session, over the fake SDK")
    do {
        let good = probeOutputScheduleOutcome()
        check("dlk-probe-output keeps 3 frames ahead and is back on time within a few frames after a 5-frame stall (card run 2026-11-29)", good.ok, detail: good.reason)
        DLKProbeOutputSetMutation(1)
        var bad = probeOutputScheduleOutcome()
        DLKProbeOutputSetMutation(0)
        negativeControl("dlk-probe-output with the old depth of 2 frames", caught: !bad.ok && bad.problems.contains { $0.contains("not 3/3/5") }, reason: bad.reason)
        DLKProbeOutputSetMutation(2)
        bad = probeOutputScheduleOutcome()
        DLKProbeOutputSetMutation(0)
        negativeControl("dlk-probe-output that never re-times after a late frame", caught: !bad.ok && bad.problems.contains { $0.contains("never re-timed") }, reason: bad.reason)
    }
    var good = stallReopenOutcome()
    check("keyed on air, live level steps, an injected stall, one re-open that keys again", good.ok, detail: good.reason)
    KeyerProbe.mutation = .injectionKeepsFeeding
    var bad = stallReopenOutcome()
    KeyerProbe.mutation = .none
    negativeControl("an injected stall that keeps feeding the card", caught: !bad.ok, reason: bad.reason)
    bad = stallReopenOutcome(forgetKeyerAtStall: true)
    negativeControl("a kit whose re-open forgets the keyer (read from the card, not from the probe; set only once the stall is logged)",
                    caught: bad.problems.contains { $0.contains("the card keys") } && !bad.problems.contains { $0.contains("KeyerEnable") },
                    reason: bad.reason)

    good = disableOnAirOutcome()
    check("disableKeyer on air reports .ok and switches the keyer off before the output", good.ok, detail: good.reason)

    good = poolPatternOutcome()
    check("every pool buffer holds the pattern before the first start", good.ok, detail: good.reason)
    bad = poolPatternOutcome(fillsOneSlotOnly: true)
    negativeControl("a pool fill that acquires and recycles one frame at a time (slot 0 again and again)", caught: !bad.ok, reason: bad.reason)

    good = replugOutcome()
    check("a cable pull: the re-open fails, the device comes back, on air keyed again", good.ok, detail: good.reason)

    good = silentReplacementOutcome()
    check("a silent replacement card after a replug is not back on air (exit non-zero)", good.ok, detail: good.reason)
    bad = silentReplacementOutcome(baselineWholeRun: true)
    negativeControl("completions counted for the whole run, not per start", caught: !bad.ok, reason: bad.reason)

    good = pullWithoutRemovalOutcome()
    check("a cable pull the driver does not report (Desktop Video 16.5): the failed open says gone, the arrival says back, on air again",
          good.ok, detail: good.reason)
    bad = pullWithoutRemovalOutcome(mutation: .waitsForRemoval)
    negativeControl("a probe that waits for a removal event before it waits for the arrival (before v0.2.0)", caught: !bad.ok, reason: bad.reason)
    bad = pullWithoutRemovalOutcome(mutation: .arrivalSinceStart)
    negativeControl("a probe that takes any arrival since it went on air for the replug (the driver's late first arrival)", caught: !bad.ok,
                    reason: bad.reason)
    good = otherCardZeroRemovalOutcome()
    check("another card's removal with ID 0 is not the probe's card's: a re-open that then fails on the attached card is a failed step",
          good.ok, detail: good.reason)
    bad = otherCardZeroRemovalOutcome(mutation: .zeroRemovalIsOwn)
    negativeControl("a probe that takes any removal with ID 0 for its own card's (before round 15)",
                    caught: !bad.problems.contains { $0.contains("not exercised") } && bad.problems.contains { $0.contains("taken for the removal of the probe's card") },
                    reason: bad.reason)
    good = arrivalDuringFailingOpenOutcome()
    check("an arrival delivered inside the failing re-open is not the replug: the probe waits for the real one and ends on air", good.ok,
          detail: good.reason)
    bad = arrivalDuringFailingOpenOutcome(mutation: .earlyReopenSample)
    negativeControl("a probe that samples the device events before the re-open's open (the arrival inside the open passes for the replug)",
                    caught: !bad.ok, reason: bad.reason)
    good = replugInsideFailedOpenOutcome(explicitRemoval: false)
    check("the genuine replug arrives inside the failed re-open and no other event follows: the probe recovers, it does not wait out replugWait",
          good.ok, detail: good.reason)
    good = replugInsideFailedOpenOutcome(explicitRemoval: true)
    check("an explicit removal and the arrival inside the failed re-open: the probe recovers", good.ok, detail: good.reason)
    bad = replugInsideFailedOpenOutcome(explicitRemoval: false, mutation: .cutoffAfterOpen)
    negativeControl("a probe whose cutoff is sampled after the failed open (the genuine arrival becomes the cutoff and it waits for ever)",
                    caught: !bad.ok, reason: bad.reason)
    bad = replugInsideFailedOpenOutcome(explicitRemoval: true, mutation: .cutoffAfterOpen)
    negativeControl("the same with an explicit removal in the window", caught: !bad.ok, reason: bad.reason)
    good = arrivalBetweenPublicationsOutcome()
    check("an arrival published while the owner reads the events (paused between the sequence and the arrival) is not lost", good.ok,
          detail: good.reason)
    bad = arrivalBetweenPublicationsOutcome(mutation: .twoStepEventPublication)
    negativeControl("a discovery that publishes the sequence and the arrival in two steps (the reader between them loses the arrival)",
                    caught: bad.problems.contains { $0.contains("was lost") } && !bad.problems.contains { $0.hasPrefix("not exercised") },
                    reason: bad.reason)
    good = arrivalAfterOpenOutcome()
    check("an arrival that comes after the failed open ended needs no listing of the devices", good.ok, detail: good.reason)
    bad = arrivalAfterOpenOutcome(mutation: .listsForLaterArrivals)
    // Credit needs the recovery (back on air) AND the extra listing: a failed recovery with no listing is not the bad effect.
    negativeControl("a probe that lists the devices for any arrival, also one after the open",
                    caught: bad.problems.contains { $0.hasPrefix("the probe listed the devices") } && !bad.problems.contains { $0.contains("not back on air") },
                    reason: bad.reason)
    good = keyerRefusesOutcome([(.infinity, nil, 60), (1e100, nil, 60), (0, nil, 60), (-1, nil, 60), (5, nil, .infinity), (5, nil, 0),
                                (5, .infinity, 60), (5, 0, 60), (.nan, nil, 60), (5, nil, .nan), (5, .nan, 60)])
    check("KeyerProbe.run() called directly refuses infinite, NaN, zero, negative and huge times before it starts (exit 2)", good.ok, detail: good.reason)
    KeyerProbe.mutation = .skipsOptionValidation
    bad = keyerRefusesOutcome([(0, nil, 60), (-1, nil, 60)])
    KeyerProbe.mutation = .none
    negativeControl("an engine that does not validate its options", caught: !bad.ok, reason: bad.reason)
    good = noRuntimeOnReopenOutcome()
    check("a re-open that answers NO_RUNTIME is a failure of its own at once, not a wait for a replug", good.ok, detail: good.reason)
    bad = noRuntimeOnReopenOutcome(mutation: .noRuntimeIsGone)
    negativeControl("a probe that takes NO_RUNTIME for a pulled cable (DeckLinkError.isDeviceGone)", caught: !bad.ok, reason: bad.reason)
    good = reopenFailsOnConnectedCardOutcome()
    check("a re-open that fails on a connected card is a step failure at once, not a wait for an unplug", good.ok, detail: good.reason)
    good = fastReplugOutcome()
    check("an unplug and a plug before the wait starts still count as back on air", good.ok, detail: good.reason)
    good = discoveryFailsOutcome()
    check("a discovery that cannot start is logged and fails a run that needs a replug", good.ok, detail: good.reason)

    good = disableThenStallOutcome()
    check("--disable-on-air then a stall: the re-open expects the keyer that was held, none", good.ok, detail: good.reason)
    good = secondStallOutcome()
    check("a stall after the re-open is a step failure", good.ok, detail: good.reason)
    bad = secondStallOutcome(toleratesSecondStall: true)
    negativeControl("a second stall that is only logged", caught: !bad.ok, reason: bad.reason)

    good = lateHandlerOutcome()
    check("discovery handlers called after run() returned touch nothing that is gone", good.ok, detail: good.reason)

    good = noKeyerOutcome()
    check("--no-keyer on a card that cannot key: on air, a stall with one re-open, a cable pull and back, no keyer call", good.ok, detail: good.reason)
}
