import DeckLinkKit
import DeckLinkKitTesting
import Foundation

// Devices (the watcher and the ID-0 fallback), the driver health check, the stored settings, the read-back code counter, the API pieces
// that are stubs, and the rule that the frame path has no lock.

// MARK: watcher

private func watcherOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0x11, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let b = FakeDevice.synthetic(persistentID: 0x22, modelName: "UltraStudio Recorder 3G", displayName: "Recorder")
    let discovery = FakeDiscovery(devices: [a, b])
    let queue = DispatchQueue(label: "check.watcher")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = NSLock()
    var removed: [DeviceID] = []
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { id in removals.lock(); removed.append(id); removals.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 2 }), "devices already attached did not arrive (\(watcher.devices.count))")
    outcome.expect(arrivals.count == 2, "\(arrivals.count) arrival callbacks for 2 devices")
    outcome.expect(watcher.device(DeviceID(persistentID: 0x22))?.modelName == "UltraStudio Recorder 3G", "device(_:) did not find the Recorder by its ID")
    discovery.unplug(persistentID: 0x22)
    outcome.expect(wait(seconds: 2, until: { removals.lock(); defer { removals.unlock() }; return removed.count == 1 }), "no removal callback")
    removals.lock()
    outcome.expect(removed.first?.persistentID == 0x22, "the removal named \(String(describing: removed.first))")
    removals.unlock()
    // The remaining card has a real ID and the removal event reads 0: an ID-0 removal never removes a card with a real ID, it is counted.
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0x11)
    outcome.expect(wait(seconds: 2, until: { watcher.unmatchedRemovals == 1 }), "an ID-0 removal of a real-ID card was not counted as unmatched (\(watcher.unmatchedRemovals))")
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0x11], "an ID-0 removal removed the real-ID card: listed \(watcher.devices.map(\.id.persistentID)), not [17]")
    watcher.stop()
    outcome.expect(discovery.stopCount == 1, "stop() did not stop the discovery")
    return outcome
}

/// Desktop Video 16.5 over Thunderbolt (the Monitor 3G, 2026-11-22) sends no removal for a cable pull, only the arrival at the replug.
/// The app learns of the pull from a failed open ("no device") and tells the watcher; the replug is an ordinary arrival.
private func silentPullOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0x31, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let b = FakeDevice.synthetic(persistentID: 0x32, modelName: "UltraStudio Recorder 3G", displayName: "Recorder")
    let discovery = FakeDiscovery(devices: [a, b])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.silent")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = NSLock()
    var removed: [DeviceID] = []
    func removedNow() -> [DeviceID] { removals.lock(); defer { removals.unlock() }; return removed }
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { id in removals.lock(); removed.append(id); removals.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 2 }), "devices already attached did not arrive (\(watcher.devices.count))")
    discovery.unplug(persistentID: 0x31)   // the driver says nothing
    watcher.deviceGone(DeviceID(persistentID: 0x31))   // the app's open answered "no device"
    outcome.expect(watcher.device(DeviceID(persistentID: 0x31)) == nil, "after deviceGone the pulled device is still listed")
    outcome.expect(wait(seconds: 2, until: { removedNow().count == 1 }), "no removal callback after deviceGone")
    watcher.deviceGone(DeviceID(persistentID: 0x31))   // a second report of the same pull
    watcher.waitForDelivery()
    outcome.expect(removedNow().map(\.persistentID) == [0x31], "removal callbacks \(removedNow()), not one for 0x31")
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0x32], "the Recorder must stay listed: \(watcher.devices.map(\.id.persistentID))")
    discovery.plug(a)   // the replug: only an arrival
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 2 && arrivals.count == 3 }),
                   "the replug did not list the device again (\(watcher.devices.count) listed, \(arrivals.count) arrivals)")
    // Another driver may send the removal after all: once the device was reported gone, a late removal is not an unmatched one.
    watcher.deviceGone(DeviceID(persistentID: 0x32))
    discovery.reportsRemovals = true
    discovery.unplug(persistentID: 0x32)
    watcher.waitForDelivery()
    outcome.expect(watcher.unmatchedRemovals == 0, "a late removal of a device reported gone counted as unmatched (\(watcher.unmatchedRemovals))")
    outcome.expect(removedNow().map(\.persistentID) == [0x31, 0x32], "removal callbacks \(removedNow().map(\.persistentID)), not exactly [0x31, 0x32]")
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0x31], "the listed devices are \(watcher.devices.map(\.id.persistentID)), not [0x31]")
    watcher.stop()
    return outcome
}

/// Review 2 (7): the driver's late first arrival of a device is already queued on the watcher's queue when the app says the device is
/// gone. It must not bring the device back; a real replug afterwards must. The queue is suspended, so the order is forced.
private func queuedArrivalOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0x41, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.queued")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = NSLock()
    var removed: [DeviceID] = []
    func removedNow() -> [DeviceID] { removals.lock(); defer { removals.unlock() }; return removed }
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { id in removals.lock(); removed.append(id); removals.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the device did not arrive")
    queue.suspend()
    discovery.plug(a)                                   // the driver's duplicate first arrival: queued, not delivered
    discovery.unplug(persistentID: 0x41)                // the pull: silent
    watcher.deviceGone(DeviceID(persistentID: 0x41))   // the app's open answered "no device"
    queue.resume()
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.isEmpty, "the queued arrival brought the device back: \(watcher.devices.map(\.id.persistentID))")
    outcome.expect(removedNow().map(\.persistentID) == [0x41], "removal callbacks \(removedNow().map(\.persistentID)), not exactly [0x41]")
    outcome.expect(arrivals.count == 1, "\(arrivals.count) arrival callbacks: the stale arrival was reported")
    discovery.plug(a)                                   // the real replug
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 2 }),
                   "the replug after deviceGone did not list the device again (\(watcher.devices.count) listed, \(arrivals.count) arrivals)")
    outcome.expect(removedNow().count == 1, "the replug fired a removal (\(removedNow().count) removals)")
    watcher.stop()
    return outcome
}

/// Review 2 (8), round 10 form: A and B listed with real IDs, the app reports A gone, and A's late removal arrives with ID 0. It is not
/// "the one device there is": nothing is removed, B stays, and the event is counted.
private func lateZeroRemovalOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0x51, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let b = FakeDevice.synthetic(persistentID: 0x52, modelName: "UltraStudio Recorder 3G", displayName: "Recorder")
    let discovery = FakeDiscovery(devices: [a, b])
    let queue = DispatchQueue(label: "check.watcher.zero.late")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let removals = NSLock()
    var removed: [DeviceID] = []
    func removedNow() -> [DeviceID] { removals.lock(); defer { removals.unlock() }; return removed }
    watcher.onRemoval = { id in removals.lock(); removed.append(id); removals.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 2 }), "devices already attached did not arrive")
    watcher.deviceGone(DeviceID(persistentID: 0x51))
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0x51)   // A's late removal, reported with ID 0
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0x52], "the listed devices are \(watcher.devices.map(\.id.persistentID)), not [0x52]: B was evicted")
    outcome.expect(removedNow().map(\.persistentID) == [0x51], "removal callbacks \(removedNow().map(\.persistentID)), not exactly [0x51]")
    outcome.expect(watcher.unmatchedRemovals == 1, "the ID-0 removal was counted \(watcher.unmatchedRemovals) times, not once")
    watcher.stop()
    return outcome
}

/// Review 3 (D1): the driver's FIRST arrival of A is still queued (the queue is suspended before start()) when the app says A is gone.
/// A is not listed yet, but the cutoff must be kept: resuming must neither list the unplugged A nor call onArrival.
private func firstArrivalQueuedOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0x61, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.first")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    queue.suspend()
    outcome.expect(watcher.start().isOK, "the watcher did not start")   // the first arrival of A is queued, not delivered
    watcher.deviceGone(DeviceID(persistentID: 0x61))                    // the app's open answered "no device"
    queue.resume()
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.isEmpty, "the first arrival listed the unplugged device: \(watcher.devices.map(\.id.persistentID))")
    outcome.expect(arrivals.count == 0, "\(arrivals.count) arrival callbacks for a device the app reported gone")
    discovery.plug(a)   // the real replug
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }),
                   "the replug was not listed (\(watcher.devices.count) listed, \(arrivals.count) arrivals)")
    watcher.stop()
    return outcome
}

/// Review 3 (D2): a replug whose arrival is queued while deviceGone is between its state change and its onRemoval. The app must see the
/// removal first and the arrival last, so that the last callback agrees with `devices`. The barrier holds deviceGone there; the replug
/// is made on another thread and given time to queue its arrival (it does at once unless the watcher's lock keeps it out).
/// What an ordering run saw: the callbacks in the order they ran, and whether every helper the scenario needs completed. A control for an
/// inversion credits only the exact mutant sequence with `helpersDone`: a missing callback or a timeout is not an inversion.
private struct OrderRun {
    var outcome = Outcome()
    var seen: [String] = []
    var helpersDone = false
    static let inversion = ["arrived", "arrived", "removed"]
    var invertedWithHelpers: Bool { seen == OrderRun.inversion && helpersDone }
}

private func goneOrderRun() -> OrderRun {
    var run = OrderRun()
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0x81, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.order")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let events = NSLock()
    var order: [String] = []
    watcher.onArrival = { _ in events.lock(); order.append("arrived"); events.unlock() }
    watcher.onRemoval = { _ in events.lock(); order.append("removed"); events.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { events.lock(); defer { events.unlock() }; return order == ["arrived"] }), "the first arrival did not come")
    let reached = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let goneDone = DispatchSemaphore(value: 0)
    let plugDone = DispatchSemaphore(value: 0)
    DeviceWatcher.goneBarrier = {
        DeviceWatcher.goneBarrier = nil
        reached.signal()
        _ = release.wait(timeout: .now() + 5)
    }
    defer { DeviceWatcher.goneBarrier = nil }
    DispatchQueue.global().async { watcher.deviceGone(DeviceID(persistentID: 0x81)); goneDone.signal() }
    let barrierReached = reached.wait(timeout: .now() + 3) == .success
    outcome.expect(barrierReached, "deviceGone did not reach the barrier")
    DispatchQueue.global().async { discovery.plug(a); plugDone.signal() }   // the real replug, while deviceGone is held
    // plugDone is signalled once, so it is consumed once: the replug returns while deviceGone is held (the fault) or after the release.
    var plugReturned = plugDone.wait(timeout: .now() + 0.5) == .success
    release.signal()
    let goneReturned = goneDone.wait(timeout: .now() + 3) == .success
    outcome.expect(goneReturned, "deviceGone did not return")
    if !plugReturned { plugReturned = plugDone.wait(timeout: .now() + 3) == .success }
    watcher.waitForDelivery()
    events.lock()
    let seen = order
    events.unlock()
    run.seen = seen
    run.helpersDone = barrierReached && goneReturned && plugReturned   // the overlap really happened: deviceGone was held at the barrier
    outcome.expect(seen == ["arrived", "removed", "arrived"], "callback order \(seen), not [arrived, removed, arrived]")
    outcome.expect(seen.last == "arrived" && watcher.devices.count == 1,
                   "the app saw \(seen) while devices lists \(watcher.devices.count): the last callback must be the replug's arrival")
    outcome.expect(plugReturned, "the replug did not return")
    watcher.stop()
    run.outcome = outcome   // a `defer` would run after `return run` copied the struct, and the outcome would be lost
    return run
}

private func goneOrderOutcome() -> Outcome { goneOrderRun().outcome }

/// Review 4 (W1): A is listed, the app reports it gone, the genuine replug is queued, and the app repeats the report of the same pull
/// before the queue runs. The repeat must not move the cutoff to the replug's stamp: the replug is the only arrival and must be listed.
private func duplicateGoneOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0x91, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.dup")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the device did not arrive")
    queue.suspend()
    watcher.deviceGone(DeviceID(persistentID: 0x91))   // the pull
    discovery.plug(a)                                   // the genuine replug: queued, not delivered
    watcher.deviceGone(DeviceID(persistentID: 0x91))   // the same pull reported again
    queue.resume()
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0x91], "the replug was discarded by the repeated report: listed \(watcher.devices.map(\.id.persistentID)), not [0x91]")
    outcome.expect(arrivals.count == 2, "\(arrivals.count) arrival callbacks, not 2: the only arrival of the replug was lost")
    watcher.stop()
    return outcome
}

/// Review 5 (W6): a removal event that consumed the pending entry must not make a repeated `deviceGone` look new. A is listed, the app
/// reports it gone, the driver's removal event for A is delivered (it consumes the entry, the cutoff stays), then the genuine replug is
/// queued and the app repeats the report. The replug is the only arrival: A must be listed and `onArrival` must run exactly once more.
/// `zeroID` runs the same sequence for a device whose own ID is 0 (its removal event also reads 0).
private func consumedRemovalOutcome(zeroID: Bool) -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: zeroID ? 0 : 0xC1, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let id = zeroID ? DeviceID(persistentID: 0, fallback: .init(modelName: "UltraStudio Monitor 3G", displayName: "Monitor")) : DeviceID(persistentID: 0xC1)
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsZeroOnRemoval = zeroID
    let queue = DispatchQueue(label: "check.watcher.consumed")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { _ in removals.add() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the device did not arrive")
    watcher.deviceGone(id)                         // the pull
    discovery.unplug(persistentID: a.persistentID) // the driver's own removal event: consumes the pending entry
    watcher.waitForDelivery()
    queue.suspend()
    discovery.plug(a)                              // the genuine replug: queued, not delivered
    watcher.deviceGone(id)                         // the same pull reported again, after the removal event
    queue.resume()
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.count == 1, "the replug was discarded by the repeated report: \(watcher.devices.count) devices listed, not 1")
    outcome.expect(arrivals.count == 2, "\(arrivals.count) arrival callbacks, not 2: the only arrival of the replug was lost")
    outcome.expect(removals.count == 1, "\(removals.count) removal callbacks, not 1")
    watcher.stop()
    return outcome
}

/// Review 4 (W2), round 10 form: B is listed and A's first arrival is queued when the app reports A gone. A's removal event that comes
/// later with ID 0 removes nothing (no listed ID-0 card) and is counted: B must stay listed.
private func unlistedGonePendingOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xA1, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let b = FakeDevice.synthetic(persistentID: 0xA2, modelName: "UltraStudio Recorder 3G", displayName: "Recorder")
    let discovery = FakeDiscovery(devices: [b])
    let queue = DispatchQueue(label: "check.watcher.unlisted.pending")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let removals = NSLock()
    var removed: [DeviceID] = []
    func removedNow() -> [DeviceID] { removals.lock(); defer { removals.unlock() }; return removed }
    watcher.onRemoval = { id in removals.lock(); removed.append(id); removals.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 }), "B did not arrive")
    queue.suspend()
    discovery.plug(a)                                   // A's first arrival: queued, not delivered
    watcher.deviceGone(DeviceID(persistentID: 0xA1))   // the app's open of A answered "no device"; A is not listed
    queue.resume()
    watcher.waitForDelivery()
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0xA1)               // A's removal event, with ID 0
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0xA2], "the listed devices are \(watcher.devices.map(\.id.persistentID)), not [0xA2]: B was evicted by A's ID-0 removal")
    outcome.expect(removedNow().isEmpty, "removal callbacks \(removedNow().map(\.persistentID)), none expected")
    outcome.expect(watcher.unmatchedRemovals == 1, "A's ID-0 removal was counted \(watcher.unmatchedRemovals) times, not once")
    watcher.stop()
    return outcome
}

/// Review 4 (W3): the supplied queue is concurrent. The app's removal handler is held; the replug is made meanwhile. The replug's arrival
/// must wait for the removal handler (one delivery order), so the last callback agrees with `devices`.
private func concurrentQueueRun() -> OrderRun {
    var run = OrderRun()
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xB1, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.concurrent", attributes: .concurrent)
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let events = NSLock()
    var order: [String] = []
    let held = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let arrivedAgain = DispatchSemaphore(value: 0)
    watcher.onArrival = { _ in
        events.lock(); order.append("arrived"); let n = order.count; events.unlock()
        if n == 2 { arrivedAgain.signal() }
    }
    watcher.onRemoval = { _ in
        held.signal()
        _ = release.wait(timeout: .now() + 5)   // the app's handler is still busy
        events.lock(); order.append("removed"); events.unlock()
    }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { events.lock(); defer { events.unlock() }; return order == ["arrived"] }), "the first arrival did not come")
    watcher.deviceGone(DeviceID(persistentID: 0xB1))
    outcome.expect(held.wait(timeout: .now() + 3) == .success, "the removal handler did not start")
    discovery.plug(a)                                   // the replug, while the removal handler is held
    // On a serial delivery the arrival cannot run while the handler is held; the wait ends at once when it does (the fault), else after 1 s.
    let arrivedWhileHeld = arrivedAgain.wait(timeout: .now() + 1) == .success
    release.signal()
    let finished = wait(seconds: 3, until: { events.lock(); defer { events.unlock() }; return order.count == 3 })
    outcome.expect(finished, "the callbacks did not finish")
    events.lock()
    let seen = order
    events.unlock()
    run.seen = seen
    run.helpersDone = finished && arrivedWhileHeld   // the mutant's arrival really ran while the removal handler was held
    outcome.expect(seen == ["arrived", "removed", "arrived"], "callback order \(seen), not [arrived, removed, arrived]")
    outcome.expect(seen.last == "arrived" && watcher.devices.count == 1,
                   "the app saw \(seen) while devices lists \(watcher.devices.count): the last callback must be the replug's arrival")
    watcher.stop()
    run.outcome = outcome   // a `defer` would run after `return run` copied the struct, and the outcome would be lost
    return run
}

private func concurrentQueueOutcome() -> Outcome { concurrentQueueRun().outcome }

/// Round 10: ID-0 removal with two listed ID-0 cards removes nothing and is counted; a removal event for an unknown real ID is counted.
private func zeroRemovalRun() -> WatcherRun {
    var run = WatcherRun()
    let z1 = FakeDevice.synthetic(persistentID: 0, modelName: "Odd", displayName: "Odd 1")
    let z2 = FakeDevice.synthetic(persistentID: 0, modelName: "Odd", displayName: "Odd 2")
    let r = FakeDevice.synthetic(persistentID: 0x72, modelName: "UltraStudio Recorder 3G", displayName: "Recorder")
    let discovery = FakeDiscovery(devices: [z1, z2, r])
    let queue = DispatchQueue(label: "check.watcher.zero.two")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let removals = RemovalLog()
    watcher.onRemoval = { removals.add($0) }
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 3 }), "the three devices did not arrive")
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0)                // an ID-0 removal: Odd 1's or Odd 2's, nobody can say
    watcher.waitForDelivery()
    run.reached = true
    run.listed = watcher.devices.map(\.id.persistentID).sorted()
    run.removed = removals.all
    run.unmatched = watcher.unmatchedRemovals
    run.outcome.expect(run.listed == [0, 0, 0x72] && run.removed.isEmpty, "an ID-0 removal with two ID-0 cards listed removed a card: listed \(run.listed), removal callbacks \(run.removed)")
    run.outcome.expect(run.unmatched == 1, "the ambiguous ID-0 removal was counted \(run.unmatched) times, not once")
    discovery.reportsZeroOnRemoval = false
    discovery.unplug(persistentID: 0x99)             // a real ID that was never listed and never reported gone
    watcher.waitForDelivery()
    run.outcome.expect(watcher.unmatchedRemovals == 2, "a removal of an unknown real ID was counted \(watcher.unmatchedRemovals) times in all, not 2")
    watcher.stop()
    return run
}

/// Review 3 (D3), round 10 form: two real ID-0 devices with distinct names are two cards: reporting one gone removes that one only.
private func zeroIdentityOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0, modelName: "Odd", displayName: "Odd 1")
    let b = FakeDevice.synthetic(persistentID: 0, modelName: "Odd", displayName: "Odd 2")
    let discovery = FakeDiscovery(devices: [a, b])
    let queue = DispatchQueue(label: "check.watcher.zero.identity")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let removals = NSLock()
    var removed: [DeviceID] = []
    func removedNow() -> [DeviceID] { removals.lock(); defer { removals.unlock() }; return removed }
    watcher.onRemoval = { id in removals.lock(); removed.append(id); removals.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 2 }), "the two ID-0 devices did not arrive (\(watcher.devices.count))")
    watcher.deviceGone(DeviceID(persistentID: 0, fallback: .init(modelName: "Odd", displayName: "Odd 2")))
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.map(\.displayName) == ["Odd 1"], "the listed devices are \(watcher.devices.map(\.displayName)), not [Odd 1]: the wrong card was removed")
    outcome.expect(removedNow().map { $0.fallback?.displayName ?? "" } == ["Odd 2"], "removal callbacks \(removedNow().map { $0.fallback?.displayName ?? "" }), not exactly [Odd 2]")
    watcher.stop()
    return outcome
}

private func zeroIDOutcome() -> Outcome {
    var outcome = Outcome()
    // Two devices known, one removal with ID 0: it cannot be told which, so nothing is removed and the check can see it.
    let a = FakeDevice.synthetic(persistentID: 0x11, modelName: "Model", displayName: "One")
    let b = FakeDevice.synthetic(persistentID: 0x22, modelName: "Model", displayName: "Two")
    let discovery = FakeDiscovery(devices: [a, b])
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.zero"), discovery: discovery)
    watcher.start()
    _ = wait(seconds: 2, until: { watcher.devices.count == 2 })
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0x11)
    outcome.expect(wait(seconds: 2, until: { watcher.unmatchedRemovals == 1 }), "an ambiguous ID-0 removal was not counted as unmatched")
    outcome.expect(watcher.devices.count == 2, "an ambiguous ID-0 removal removed a device")
    watcher.stop()
    // A device whose own ID is 0 is found by its model and name, and only when that is unique.
    let odd = FakeDevice.synthetic(persistentID: 0, modelName: "Odd", displayName: "Odd 1")
    let oddWatcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.odd"), discovery: FakeDiscovery(devices: [odd, a]))
    oddWatcher.start()
    _ = wait(seconds: 2, until: { oddWatcher.devices.count == 2 })
    let byFallback = oddWatcher.device(DeviceID(persistentID: 0, fallback: .init(modelName: "Odd", displayName: "Odd 1")))
    outcome.expect(byFallback?.displayName == "Odd 1", "the ID-0 device was not found by its model and name")
    outcome.expect(oddWatcher.device(DeviceID(persistentID: 0, fallback: .init(modelName: "Odd", displayName: "Nope"))) == nil, "a fallback that matches nothing found a device")
    oddWatcher.stop()
    return outcome
}

// MARK: round 7 (K10, K2, K4): stamps, observedBefore, the arrival event

/// K10: the app reads `arrivalStamp`, then looks up presence. A replug stamped after that read is queued (suspended queue) when the app
/// calls `deviceGone(_:observedBefore:)`: it must be kept (listed, `onArrival` called) although it was queued before the call.
private func observedBeforeKeepsLaterArrivalOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xD1, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.observed")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let events = NSLock()
    var order: [String] = []
    func orderNow() -> [String] { events.lock(); defer { events.unlock() }; return order }
    watcher.onArrival = { _ in events.lock(); order.append("arrived"); events.unlock() }
    watcher.onRemoval = { _ in events.lock(); order.append("removed"); events.unlock() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && orderNow() == ["arrived"] }), "the device did not arrive")
    let before = watcher.arrivalStamp                  // the app's stamp, read before its presence lookup
    outcome.expect(before == 1, "arrivalStamp is \(before) after one arrival, not 1")
    queue.suspend()
    discovery.plug(a)                                   // the replug after the lookup began: stamped 2, queued, not delivered
    outcome.expect(watcher.arrivalStamp == before, "arrivalStamp is \(watcher.arrivalStamp) while the second arrival is queued, not \(before): it must show the delivered arrival")
    let queued = watcher.deviceGone(DeviceID(persistentID: 0xD1), observedBefore: before)   // the lookup (older than the replug) found nothing
    queue.resume()
    watcher.waitForDelivery()
    outcome.expect(!queued, "deviceGone(observedBefore:) answered true although an arrival stamped after the app's stamp was queued")
    outcome.expect(orderNow() == ["arrived", "arrived"], "callback order \(orderNow()), not two arrivals: onRemoval ran for a device that came back")
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0xD1], "the arrival stamped after the app's stamp was dropped: listed \(watcher.devices.map(\.id.persistentID))")
    watcher.stop()
    return outcome
}

/// K10: the replug was already DELIVERED (stamp 2) when the app's older lookup (stamp 1) reports the device gone. The call is stale: it
/// changes nothing and answers false.
private func staleGoneOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xD2, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.stale")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { _ in removals.add() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the device did not arrive")
    let before = watcher.arrivalStamp
    discovery.plug(a)                                   // the device came back after the app's lookup began
    watcher.waitForDelivery()
    outcome.expect(arrivals.count == 2, "the second arrival was not delivered (\(arrivals.count))")
    let queued = watcher.deviceGone(DeviceID(persistentID: 0xD2), observedBefore: before)
    watcher.waitForDelivery()
    outcome.expect(!queued, "a stale deviceGone(observedBefore:) answered true")
    outcome.expect(removals.count == 0, "a stale deviceGone ran onRemoval (\(removals.count))")
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0xD2], "a stale deviceGone removed the device: listed \(watcher.devices.map(\.id.persistentID))")
    // The same call with the current stamp is not stale.
    outcome.expect(watcher.deviceGone(DeviceID(persistentID: 0xD2), observedBefore: watcher.arrivalStamp), "a current deviceGone answered false")
    watcher.waitForDelivery()
    outcome.expect(removals.count == 1 && watcher.devices.isEmpty, "a current deviceGone did not remove the device (\(removals.count) removals, \(watcher.devices.count) listed)")
    watcher.stop()
    return outcome
}

/// K10: the result is true exactly when `onRemoval` was queued: a listed device yes, a repeat no, an unlisted device no.
private func goneReturnValueOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xD3, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.return")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let removals = Counter()
    watcher.onRemoval = { _ in removals.add() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 }), "the device did not arrive")
    let stamp = watcher.arrivalStamp
    let first = watcher.deviceGone(DeviceID(persistentID: 0xD3), observedBefore: stamp)
    watcher.waitForDelivery()
    outcome.expect(first && removals.count == 1, "first call answered \(first) with \(removals.count) removals, expected true and 1")
    let repeated = watcher.deviceGone(DeviceID(persistentID: 0xD3), observedBefore: stamp)
    watcher.waitForDelivery()
    outcome.expect(!repeated && removals.count == 1, "the repeat answered \(repeated) with \(removals.count) removals, expected false and 1")
    let unlisted = watcher.deviceGone(DeviceID(persistentID: 0xEE), observedBefore: stamp)
    watcher.waitForDelivery()
    outcome.expect(!unlisted && removals.count == 1, "an unlisted device answered \(unlisted) with \(removals.count) removals, expected false and 1")
    watcher.stop()
    return outcome
}

/// Collects what the arrival callbacks saw (the handlers are `@Sendable`, so they cannot capture local variables to mutate).
private final class ArrivalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [String] = []
    private var events: [DeviceArrival] = []
    func note(_ text: String) { lock.lock(); order.append(text); lock.unlock() }
    func add(_ event: DeviceArrival) { lock.lock(); events.append(event); order.append("event \(event.info.id.persistentID)"); lock.unlock() }
    var sequence: [String] { lock.lock(); defer { lock.unlock() }; return order }
    var received: [DeviceArrival] { lock.lock(); defer { lock.unlock() }; return events }
}

private final class StampLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stamps: [UInt64] = []
    func add(_ stamp: UInt64) { lock.lock(); stamps.append(stamp); lock.unlock() }
    var all: [UInt64] { lock.lock(); defer { lock.unlock() }; return stamps }
}

/// K4 + K10: the arrival event carries the discovery's `busy` flag and the stamp; it follows `onArrival` for the same arrival.
/// Round 8: both arrivals are queued BEFORE either is delivered, so an event that reads the current stamp at delivery shows [2, 2].
private func arrivalEventOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xD4, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let b = FakeDevice.synthetic(persistentID: 0xD5, modelName: "UltraStudio Recorder 3G", displayName: "Recorder")
    let discovery = FakeDiscovery(devices: [])
    let queue = DispatchQueue(label: "check.watcher.event")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let log = ArrivalLog()
    watcher.onArrival = { info in log.note("arrival \(info.id.persistentID)") }
    let stampsSeenInHandler = StampLog()
    watcher.onArrivalEvent = { [weak watcher] event in log.add(event); stampsSeenInHandler.add(watcher?.arrivalStamp ?? UInt64.max) }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    queue.suspend()
    discovery.plug(a, busy: false)
    discovery.plug(b, busy: true)
    let stampQueued = watcher.arrivalStamp
    queue.resume()
    watcher.waitForDelivery()
    let got = log.received
    outcome.expect(stampQueued == 0, "arrivalStamp is \(stampQueued) while two arrivals are queued, not 0 (nothing delivered yet)")
    outcome.expect(watcher.arrivalStamp == 2, "arrivalStamp is \(watcher.arrivalStamp) after both were delivered, not 2")
    outcome.expect(stampsSeenInHandler.all == [1, 2], "arrivalStamp inside the arrival handlers was \(stampsSeenInHandler.all), expected each arrival's own stamp [1, 2]")
    outcome.expect(log.sequence == ["arrival 212", "event 212", "arrival 213", "event 213"], "callback order \(log.sequence)")
    outcome.expect(got.map(\.busy) == [false, true], "busy flags \(got.map(\.busy)), not [false, true]")
    outcome.expect(got.map(\.info.id.persistentID) == [0xD4, 0xD5], "event devices \(got.map(\.info.id.persistentID))")
    outcome.expect(got.map(\.stamp) == [1, 2], "event stamps \(got.map(\.stamp)), expected each arrival's own stamp [1, 2]")
    watcher.stop()
    return outcome
}

// MARK: round 8 (Codex review 7): handler types, handler races, newer cutoff, queued arrival keys

/// Finding 1: `onArrivalEvent` has a `@Sendable` closure type, so a Swift 6 client that assigns it from a `@MainActor` method does not
/// inherit the isolation (a driver or background queue thread would trap on the executor check). The type is read at run time.
private func sendableTypeOutcome(untagged: Bool = false) -> Outcome {
    var outcome = Outcome()
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.sendable"), discovery: FakeDiscovery(devices: []))
    let name: String
    if untagged {
        watcher.onArrival = { _ in }
        name = String(describing: type(of: watcher.onArrival))
    } else {
        watcher.onArrivalEvent = { _ in }
        name = String(describing: type(of: watcher.onArrivalEvent))
    }
    outcome.expect(name.contains("@Sendable"), "the handler type is \(name), not @Sendable")
    return outcome
}

private final class HandlerRaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var writing = false
    private var oldDuringWrite = 0
    private var newCalls = 0
    func setWriting(_ on: Bool) { lock.lock(); writing = on; lock.unlock() }
    func oldCalled() { lock.lock(); if writing { oldDuringWrite += 1 }; lock.unlock() }
    func newCalled() { lock.lock(); newCalls += 1; lock.unlock() }
    var snapshot: (old: Int, new: Int) { lock.lock(); defer { lock.unlock() }; return (oldDuringWrite, newCalls) }
}

/// Finding 2: the owner replaces `onArrival` while an arrival is being delivered. A barrier inside the setter holds the write open; the
/// arrival is queued meanwhile. The delivery must not read the property until the write is done (it then calls the NEW handler); a
/// delivery that reads it unsynchronized calls the OLD handler while the write is still open.
private func handlerRaceOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xF1, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [])
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.race"), discovery: discovery)
    let box = HandlerRaceBox()
    watcher.onArrival = { _ in box.oldCalled() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    let inWrite = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    DeviceWatcher.handlerWriteBarrier = {
        box.setWriting(true)
        inWrite.signal()
        _ = release.wait(timeout: .now() + 5)
        box.setWriting(false)
    }
    DispatchQueue.global().async { watcher.onArrival = { _ in box.newCalled() }; done.signal() }
    guard inWrite.wait(timeout: .now() + 5) == .success else {
        DeviceWatcher.handlerWriteBarrier = nil
        release.signal()
        outcome.expect(false, "the setter never reached its barrier (not exercised)")
        watcher.stop()
        return outcome
    }
    discovery.plug(a)                                   // delivered while the setter is inside its write
    _ = wait(seconds: 0.5, until: { box.snapshot.old > 0 })   // bounded: a locked read waits here, an unsynchronized one calls at once
    release.signal()
    outcome.expect(done.wait(timeout: .now() + 5) == .success, "the setter did not finish")
    DeviceWatcher.handlerWriteBarrier = nil
    watcher.waitForDelivery()
    let seen = box.snapshot
    outcome.expect(seen.old == 0, "the old handler ran \(seen.old) time(s) while the setter was inside its write: the delivery read the property unsynchronized")
    outcome.expect(seen.new == 1, "the new handler ran \(seen.new) times, expected 1")
    watcher.stop()
    return outcome
}

/// Finding 5, round 11 form: A is reported gone at stamp 1 and its replug (stamp 2) is DELIVERED; a real-ID removal event then takes it
/// off the list again. The app observes it absent at stamp 2: A is not listed, the report repeats with a NEWER observation, so the cutoff
/// moves to 2 (the stamp-2 arrival was the old attachment) and `isReportedGone` is true. A later arrival (stamp 3) is a real replug.
private func newerObservationOutcome() -> Outcome {
    var outcome = Outcome()
    let a = FakeDevice.synthetic(persistentID: 0xE1, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    let queue = DispatchQueue(label: "check.watcher.newer")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the device did not arrive")
    let id = DeviceID(persistentID: 0xE1)
    outcome.expect(watcher.deviceGone(id, observedBefore: watcher.arrivalStamp), "the first deviceGone did not queue a removal")
    watcher.waitForDelivery()
    discovery.plug(a)                                   // the replug, stamped 2, delivered
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0xE1] && arrivals.count == 2, "the replug was not listed (\(watcher.devices.count) listed, \(arrivals.count) arrivals)")
    discovery.unplug(persistentID: 0xE1)                // a real-ID removal event: the card is not listed, the cutoff stays
    watcher.waitForDelivery()
    let second = watcher.arrivalStamp
    outcome.expect(second == 2, "arrivalStamp is \(second) after the replug, not 2")
    let again = watcher.deviceGone(id, observedBefore: second)   // the second pull, observed after the replug was stamped
    outcome.expect(!again, "the second deviceGone answered true for a device that was not listed")
    watcher.waitForDelivery()
    let reported = watcher.isReportedGone(id)
    outcome.expect(reported, "the report from the newer observation does not stand: the cutoff stayed at the first stamp (isReportedGone \(reported))")
    discovery.plug(a)                                   // stamp 3: a real replug after the second observation
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.map(\.id.persistentID) == [0xE1] && arrivals.count == 3, "a replug stamped after the second observation was dropped")
    watcher.stop()
    return outcome
}

/// Round 11, finding 6b: the app takes the observation stamp AFTER the arrival was stamped but before it was delivered (a cached
/// `device(_:)` lookup answers nil, or still shows the old attachment). The call must be stale: no cutoff, so the genuine arrival is
/// delivered. `listed` runs it for a card that is listed and replugged; otherwise for a first announcement.
private struct CachedLookupRun {
    var outcome = Outcome()
    var reached = false
    var answer: Bool?
    var reported: Bool?
    var listed: [Int64] = []
    var arrivals = 0
    var removals = 0
}

private func cachedLookupRun(listedCard: Bool) -> CachedLookupRun {
    var run = CachedLookupRun()
    let c = FakeDevice.synthetic(persistentID: 0x1C1, modelName: "Cache Model", displayName: "Cache Card")
    let discovery = FakeDiscovery(devices: listedCard ? [c] : [])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.cached")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { _ in removals.add() }
    let id = DeviceID(persistentID: 0x1C1)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    if listedCard { run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the card did not arrive") }
    queue.suspend()
    discovery.plug(c)                                   // stamped, queued, not delivered
    let observed = watcher.arrivalStamp                 // taken AFTER the stamp: the lookup could not have seen the arrival
    run.answer = watcher.deviceGone(id, observedBefore: observed)
    run.reported = watcher.isReportedGone(id)
    queue.resume()
    watcher.waitForDelivery()
    run.reached = true
    run.listed = watcher.devices.map(\.id.persistentID)
    run.arrivals = arrivals.count
    run.removals = removals.count
    run.outcome.expect(run.answer == false, "deviceGone answered \(String(describing: run.answer)) while the arrival was stamped and not delivered, expected false")
    run.outcome.expect(run.reported == false, "isReportedGone answered \(String(describing: run.reported)) while the arrival was queued: the guide's loop would stop")
    run.outcome.expect(run.listed == [0x1C1] && run.arrivals == (listedCard ? 2 : 1) && run.removals == 0,
                       "after the delivery listed \(run.listed), \(run.arrivals) arrivals, \(run.removals) removals: the genuine arrival was discarded")
    watcher.stop()
    return run
}

/// A discovery the checks drive by hand: it can announce an arrival whose capabilities did not decode (callback ID readable).
private final class ScriptedDiscovery: DiscoveryBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var arrived: (@Sendable (Int64, DeviceCapabilities?, Bool) -> Void)?
    func start(onArrived: @escaping @Sendable (Int64, DeviceCapabilities?, Bool) -> Void,
               onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult {
        lock.lock(); arrived = onArrived; lock.unlock()
        return .ok
    }
    func stop() { lock.lock(); arrived = nil; lock.unlock() }
    func announce(_ id: Int64, _ capabilities: DeviceCapabilities?) {
        lock.lock(); let handler = arrived; lock.unlock()
        handler?(id, capabilities, false)
    }
}

/// Round 11 (finding 6c): the bridge reports a readable callback ID with capabilities that did not decode. Nothing is listed or
/// delivered, so it is NOT stamped (it schedules no callback; a stamp would make a report stale for ever) and it is counted. A report
/// observed before it still removes the card, and for a card never listed the guide's loop ends (`isReportedGone`).
private func undecodedArrivalOutcome() -> Outcome {
    var outcome = Outcome()
    let c = FakeDevice.synthetic(persistentID: 103, modelName: "Undecoded Model", displayName: "Undecoded Card")
    let discovery = ScriptedDiscovery()
    let queue = DispatchQueue(label: "check.watcher.undecoded")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    outcome.expect(watcher.start().isOK, "the watcher did not start")
    discovery.announce(103, c.capabilities)
    watcher.waitForDelivery()
    outcome.expect(watcher.devices.count == 1 && arrivals.count == 1, "the first arrival was not delivered")
    let before = watcher.arrivalStamp
    discovery.announce(103, nil)                        // announced again, capabilities undecodable
    outcome.expect(watcher.arrivalStamp == before, "an undecodable arrival advanced arrivalStamp (\(watcher.arrivalStamp), expected \(before))")
    watcher.waitForDelivery()
    outcome.expect(arrivals.count == 1, "an undecodable arrival reached onArrival")
    outcome.expect(watcher.undecodedArrivals == 1, "the undecodable arrival was counted \(watcher.undecodedArrivals) times, not once")
    let result = watcher.deviceGone(DeviceID(persistentID: 103), observedBefore: before)
    watcher.waitForDelivery()
    outcome.expect(result && watcher.devices.isEmpty, "a report observed before an undecodable arrival did not remove the card (answer \(result), listed \(watcher.devices.map(\.id.persistentID)))")
    // A card that never decoded: the guide's loop (report, then wait for delivery) must end.
    discovery.announce(104, nil)
    let seen = watcher.arrivalStamp
    let unlisted = watcher.deviceGone(DeviceID(persistentID: 104), observedBefore: seen)
    outcome.expect(!unlisted && watcher.isReportedGone(DeviceID(persistentID: 104)), "the report for a card that never decoded does not stand: the guide's loop would wait for a delivery that never comes")
    watcher.stop()
    return outcome
}

// MARK: round 9 (Codex review 8): handler destruction, second pull, one identity

/// What a round 9 scenario saw: the listed IDs after the first step and at the end, the removal and arrival callbacks, and whether the
/// scenario reached its decisive step (a control that did not reach it is "not exercised", never a catch).
private struct WatcherRun {
    var outcome = Outcome()
    var reached = false
    var answer: Bool?
    var mid: [Int64] = []
    var listed: [Int64] = []
    var removed: [Int64] = []
    var removedNames: [String] = []
    var arrivals = 0
    var unmatched = 0
    var neverReported: Bool?
    var entered = 0
    var names: [String] = []
    var published = 0
    var firstUnread = false
    var stamp: UInt64 = 0
    var unidentified = 0
}

private final class RemovalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [Int64] = []
    func add(_ id: DeviceID) { lock.lock(); ids.append(id.persistentID); lock.unlock() }
    var all: [Int64] { lock.lock(); defer { lock.unlock() }; return ids }
}

/// Finding 2: owns a handler closure and, when it dies, sets another handler on the same thread (a subscription object's `deinit`).
private final class DeinitSubscription: @unchecked Sendable {
    private weak var watcher: DeviceWatcher?
    private let started: Counter
    init(watcher: DeviceWatcher, started: Counter) { self.watcher = watcher; self.started = started }
    deinit { started.add(); watcher?.onRemoval = nil }
}

/// Finding 2: replacing `onArrival` destroys the old closure; the last reference to a subscription whose `deinit` clears `onRemoval` is
/// inside it. The setter runs on another thread and is waited for with a bound: a displaced closure that dies under the handler lock
/// makes the `deinit` wait for the lock the same thread holds, and the setter never returns.
private func handlerDeinitRun() -> WatcherRun {
    var run = WatcherRun()
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.deinit"), discovery: FakeDiscovery(devices: []))
    let started = Counter()
    watcher.onRemoval = { _ in }
    func install() {
        let subscription = DeinitSubscription(watcher: watcher, started: started)
        watcher.onArrival = { _ in _ = subscription }
    }
    install()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { watcher.onArrival = nil; done.signal() }
    let finished = done.wait(timeout: .now() + 2) == .success
    run.reached = started.count == 1
    run.answer = finished
    run.outcome.expect(finished, "the handler setter did not finish within 2 s: hung, the displaced closure's deinit ran under the handler lock")
    run.outcome.expect(started.count == 1, "the displaced closure's subscription deinit ran \(started.count) times, expected 1")
    if finished {
        run.outcome.expect(watcher.onRemoval == nil && watcher.onArrival == nil, "the deinit's own handler write was lost")
    }
    return run
}

/// Review 9 finding 4 (Codex's sequence), round 11: A (real ID) and B (ID 0) listed. The app reports A gone, A's removal event arrives
/// (nothing to do). Only B announces again; the app reports A absent once more with the fresh stamp. An ID-0 removal event cannot be
/// attributed, so B STAYS listed and the event is counted; no entry made for A's pull may swallow the count. `entered` counts the
/// removal events the watcher processed (2: A's and the ID-0 one), so a swallowed event differs from an undelivered one.
private func secondPullRun() -> WatcherRun {
    var run = WatcherRun()
    let a = FakeDevice.synthetic(persistentID: 0x151, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let b = FakeDevice.synthetic(persistentID: 0, modelName: "UltraStudio Recorder 3G", displayName: "Recorder")
    let discovery = FakeDiscovery(devices: [a, b])
    let queue = DispatchQueue(label: "check.watcher.second.pull")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = RemovalLog()
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { removals.add($0) }
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 2 && arrivals.count == 2 }), "A and B did not arrive")
    let id = DeviceID(persistentID: 0x151)
    run.outcome.expect(watcher.deviceGone(id, observedBefore: watcher.arrivalStamp), "the first deviceGone did not queue a removal")
    discovery.unplug(persistentID: 0x151)           // the first pull's removal event, A's real ID
    watcher.waitForDelivery()
    discovery.plug(b)                                // only B announces again
    watcher.waitForDelivery()
    run.answer = watcher.deviceGone(id, observedBefore: watcher.arrivalStamp)   // A absent again, observed with the fresh stamp
    run.outcome.expect(run.answer == false, "the second deviceGone answered true for a device that was not listed")
    run.mid = watcher.devices.map(\.id.persistentID)
    run.outcome.expect(run.mid == [0], "listed \(run.mid) after the second report, not [0]")
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0)                // an ID-0 removal: B is the one listed ID-0 card, but nobody can say it is B's
    watcher.waitForDelivery()
    run.entered = watcher.removalEventsSeen
    run.reached = run.entered == 2
    run.listed = watcher.devices.map(\.id.persistentID)
    run.removed = removals.all
    run.arrivals = arrivals.count
    run.unmatched = watcher.unmatchedRemovals
    run.outcome.expect(run.reached, "the watcher processed \(run.entered) removal events, not 2 (not exercised)")
    run.outcome.expect(run.listed == [0], "listed \(run.listed) after the ID-0 removal, not [0]: B stays listed")
    run.outcome.expect(run.removed == [0x151], "removal callbacks \(run.removed), not exactly [337]: onRemoval(B) must not run")
    run.outcome.expect(run.unmatched == 1, "the ID-0 removal was counted \(run.unmatched) times, not once")
    watcher.stop()
    return run
}

/// Review 9 finding 5, first sequence, round 11: card 102 (real ID) is reported gone. It returns announced with ID 0 and the same model and
/// name: that is another card to the watcher (documented limit), listed as such. An ID-0 removal event cannot be attributed: the card stays
/// listed and the event is counted (the report for 102 leaves nothing behind that swallows the count). `queued`: the ID-0 announcement is still queued when the app reports 102 again with a
/// fresh stamp (the cutoff variant).
private func realReportZeroArrivalRun(queued: Bool) -> WatcherRun {
    var run = WatcherRun()
    let listed = FakeDevice.synthetic(persistentID: 102, modelName: "Reverse Model", displayName: "Reverse Card")
    let zero = FakeDevice.synthetic(persistentID: 0, modelName: "Reverse Model", displayName: "Reverse Card")
    let discovery = FakeDiscovery(devices: [listed])
    let queue = DispatchQueue(label: "check.watcher.real.zero")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = RemovalLog()
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { removals.add($0) }
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the card did not arrive")
    let id = DeviceID(persistentID: 102)
    run.outcome.expect(watcher.deviceGone(id, observedBefore: watcher.arrivalStamp), "deviceGone(102) queued no removal")
    if queued { queue.suspend() }
    discovery.plug(zero)                             // the card comes back announced with ID 0
    if queued { run.outcome.expect(!watcher.deviceGone(id, observedBefore: watcher.arrivalStamp), "the repeated report of 102 answered true"); queue.resume() }
    watcher.waitForDelivery()
    run.mid = watcher.devices.map(\.id.persistentID)
    run.outcome.expect(run.mid == [0], "the ID-0 announcement is its own card: listed \(run.mid), not [0]")
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0)                // a removal event with ID 0: the one listed ID-0 card, but not attributable
    watcher.waitForDelivery()
    run.entered = watcher.removalEventsSeen
    run.reached = run.entered == 1
    run.listed = watcher.devices.map(\.id.persistentID)
    run.removed = removals.all
    run.arrivals = arrivals.count
    run.unmatched = watcher.unmatchedRemovals
    run.outcome.expect(run.reached, "the watcher processed \(run.entered) removal events, not 1 (not exercised)")
    run.outcome.expect(run.listed == [0] && run.removed == [102] && run.unmatched == 1,
                       "listed \(run.listed), removal callbacks \(run.removed), counted \(run.unmatched), expected [0], [102] and 1: the ID-0 event removed the card or an earlier report of 102 swallowed the count")
    watcher.stop()
    return run
}


/// Review 9 finding 5, second sequence, round 10: card 101 is listed. A newer arrival with the same model and name but another real ID (202)
/// is queued. The app reports by ID 0 + model/name: that is a different card from 101 (no cross-key match), so nothing is removed.
private func fallbackResolvesToRealIDRun() -> WatcherRun {
    var run = WatcherRun()
    let a = FakeDevice.synthetic(persistentID: 101, modelName: "Twin Model", displayName: "Twin Card")
    let b = FakeDevice.synthetic(persistentID: 202, modelName: "Twin Model", displayName: "Twin Card")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.fallback.real")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = RemovalLog()
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { removals.add($0) }
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the first card did not arrive")
    let before = watcher.arrivalStamp
    queue.suspend()
    discovery.plug(b)                                // stamped after the lookup began, same model and name, another real ID
    run.answer = watcher.deviceGone(DeviceID(persistentID: 0, fallback: .init(modelName: "Twin Model", displayName: "Twin Card")), observedBefore: before)
    queue.resume()
    watcher.waitForDelivery()
    run.reached = true
    run.listed = watcher.devices.map(\.id.persistentID).sorted()
    run.removed = removals.all
    run.outcome.expect(run.answer == false, "a report by ID 0 + model/name answered true for a card that is listed under a real ID")
    run.outcome.expect(run.removed.isEmpty, "removal callbacks \(run.removed): the report removed a real-ID card")
    run.outcome.expect(run.listed == [101, 202], "listed \(run.listed), not [101, 202]")
    watcher.stop()
    return run
}


/// Round 10: `isReportedGone` is false for a listed card and for one never reported, true after a report with nothing newer, and false
/// again while a newer arrival is queued (and after it is delivered).
private func reportedGoneRun() -> WatcherRun {
    var run = WatcherRun()
    let a = FakeDevice.synthetic(persistentID: 0xF1, modelName: "UltraStudio Monitor 3G", displayName: "Monitor")
    let discovery = FakeDiscovery(devices: [a])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.reported")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let id = DeviceID(persistentID: 0xF1)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 }), "the card did not arrive")
    run.outcome.expect(!watcher.isReportedGone(id), "isReportedGone answered true for a listed card")
    run.neverReported = watcher.isReportedGone(DeviceID(persistentID: 0xF9))
    run.outcome.expect(run.neverReported == false, "isReportedGone answered true for a card that was never reported")
    run.outcome.expect(watcher.deviceGone(id, observedBefore: watcher.arrivalStamp), "deviceGone did not remove the card")
    run.outcome.expect(watcher.isReportedGone(id), "isReportedGone answered false after a report with nothing newer")
    queue.suspend()
    discovery.plug(a)                                // the replug: stamped after the cutoff, queued
    run.answer = watcher.isReportedGone(id)          // a newer arrival is queued: the report no longer stands
    queue.resume()
    watcher.waitForDelivery()
    run.reached = true
    run.listed = watcher.devices.map(\.id.persistentID)
    run.outcome.expect(run.answer == false, "isReportedGone answered true while a newer arrival was queued")
    run.outcome.expect(run.listed == [0xF1] && !watcher.isReportedGone(id), "after the replug listed \(run.listed), isReportedGone \(watcher.isReportedGone(id))")
    watcher.stop()
    return run
}

/// Review 9, the guide's stop rule: the lookup started at stamp 0, the driver's late first announcement is stamped 1 and still queued
/// (delivery suspended). `deviceGone(observedBefore: 0)` is stale (false), the lookup finds nothing, and `isReportedGone` must be false so
/// the app's loop goes on; when the delivery resumes the card is listed and the next lookup finds it.
private func guideStopRuleRun() -> WatcherRun {
    var run = WatcherRun()
    let c = FakeDevice.synthetic(persistentID: 101, modelName: "Guide Model", displayName: "Guide Card")
    let discovery = FakeDiscovery(devices: [])
    let queue = DispatchQueue(label: "check.watcher.guide")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let id = DeviceID(persistentID: 101)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    let s = watcher.arrivalStamp
    queue.suspend()
    discovery.plug(c)                                // the late first announcement: stamp 1, queued
    let found = watcher.device(id) != nil
    let gone = watcher.deviceGone(id, observedBefore: s)
    run.answer = watcher.isReportedGone(id)
    queue.resume()
    watcher.waitForDelivery()
    run.reached = true
    run.listed = watcher.devices.map(\.id.persistentID)
    run.outcome.expect(!found && !gone, "the lookup found the card (\(found)) or deviceGone answered \(gone), expected nil and false")
    run.outcome.expect(run.answer == false, "isReportedGone answered true while the first announcement was queued: the guide's loop would stop")
    run.outcome.expect(run.listed == [101] && watcher.device(id) != nil && !watcher.isReportedGone(id), "after the delivery listed \(run.listed), isReportedGone \(watcher.isReportedGone(id))")
    watcher.stop()
    return run
}

// MARK: round 11 (Codex review 10, findings 1, 5, 6): unidentified arrivals, ID-0 removals, lookup

/// A fake card whose identity reads failed (e.g. "displayName"): the snapshot keeps the other reads.
private func fakeWithFailedReads(id: Int64, model: String, display: String, failed: [String]) -> FakeDevice {
    var device = FakeDevice.synthetic(persistentID: id, modelName: model, displayName: display)
    guard var root = (try? JSONSerialization.jsonObject(with: device.snapshot)) as? [String: Any],
          var devices = root["devices"] as? [[String: Any]], var first = devices.first,
          var identity = first["identity"] as? [String: Any] else { fatalError("the snapshot of the fake cannot be read") }
    for key in failed { identity[key] = ["ok": false, "hr": "0x80004005"] }
    first["identity"] = identity
    devices[0] = first
    root["devices"] = devices
    device.snapshot = try! JSONSerialization.data(withJSONObject: root)
    if let capabilities = DeckLinkSnapshotParsing.capabilities(fromJSON: device.snapshot).first { device.capabilities = capabilities }
    return device
}

private final class InfoLog: @unchecked Sendable {
    private let lock = NSLock()
    private var infos: [DeviceInfo] = []
    private var events = 0
    func add(_ info: DeviceInfo) { lock.lock(); infos.append(info); lock.unlock() }
    func addEvent() { lock.lock(); events += 1; lock.unlock() }
    var all: [DeviceInfo] { lock.lock(); defer { lock.unlock() }; return infos }
    var eventCount: Int { lock.lock(); defer { lock.unlock() }; return events }
}

private final class NameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    func add(_ id: DeviceID) { lock.lock(); names.append(id.fallback?.displayName ?? "#\(id.persistentID)"); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
}

/// Finding 1 (Codex's regression): A = ID 0, model M, display name NOT read (the model name stands in); B = ID 0 named M. The ID comes
/// from the watcher's ACTUAL callback path (`onArrival`, `onArrivalEvent`, `devices`): nothing may be published for A, because the ID
/// built from it, (0, M, M), is B's identity. A is counted, not stamped.
private func unidentifiedArrivalRun() -> WatcherRun {
    var run = WatcherRun()
    let a = fakeWithFailedReads(id: 0, model: "Model M", display: "Preview", failed: ["displayName"])
    let b = FakeDevice.synthetic(persistentID: 0, modelName: "Model M", displayName: "Model M")
    run.outcome.expect(!a.capabilities.displayNameRead && b.capabilities.displayNameRead, "the fixture is wrong: A must have an unread name and B a read one (not exercised)")
    let discovery = FakeDiscovery(devices: [a, b])
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.unidentified"), discovery: discovery)
    let log = InfoLog()
    watcher.onArrival = { log.add($0) }
    watcher.onArrivalEvent = { _ in log.addEvent() }
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    watcher.waitForDelivery()
    let published = log.all
    run.reached = !a.capabilities.displayNameRead
    run.published = published.count
    run.firstUnread = published.first.map { !$0.capabilities.displayNameRead } ?? false
    run.names = watcher.devices.map(\.displayName)
    run.stamp = watcher.arrivalStamp
    run.unidentified = watcher.unidentifiedArrivals
    run.outcome.expect(published.count == 1 && published.allSatisfy { $0.capabilities.displayNameRead }, "\(published.count) arrival callbacks, the first \(run.firstUnread ? "for the card with the unread name" : "named"): a card without a read name was announced")
    run.outcome.expect(log.eventCount == 1, "\(log.eventCount) arrival events, not 1")
    run.outcome.expect(run.names == ["Model M"] && watcher.devices.count == 1 && watcher.devices.allSatisfy { $0.capabilities.displayNameRead }, "listed \(run.names): a card without a read name is listed")
    run.outcome.expect(published.allSatisfy { DeviceID($0.capabilities) != nil }, "a published card has no identity (DeviceID(capabilities) is nil)")
    run.outcome.expect(run.unidentified == 1, "the unidentified arrival was counted \(run.unidentified) times, not once")
    run.outcome.expect(run.stamp == 1, "arrivalStamp is \(run.stamp), not 1: the unidentified arrival was stamped")
    watcher.stop()
    return run
}

/// Finding 5 (Codex's A/B sequence): A and B are ID-0 cards with distinct names. The app reports A gone by its full key, then A's delayed
/// driver removal arrives with ID 0. It must not remove B and must not call onRemoval(B); it is counted.
private func zeroRemovalSequenceRun() -> WatcherRun {
    var run = WatcherRun()
    let a = FakeDevice.synthetic(persistentID: 0, modelName: "Odd", displayName: "Odd 1")
    let b = FakeDevice.synthetic(persistentID: 0, modelName: "Odd", displayName: "Odd 2")
    let discovery = FakeDiscovery(devices: [a, b])
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.zero.sequence"), discovery: discovery)
    let removals = NameLog()
    watcher.onRemoval = { removals.add($0) }
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 2 }), "the two ID-0 cards did not arrive")
    run.outcome.expect(watcher.deviceGone(DeviceID(persistentID: 0, fallback: .init(modelName: "Odd", displayName: "Odd 1")), observedBefore: watcher.arrivalStamp), "deviceGone(A) queued no removal")
    discovery.reportsZeroOnRemoval = true
    discovery.unplug(persistentID: 0)                // A's delayed removal, ID 0: B is now the one listed ID-0 card
    watcher.waitForDelivery()
    run.entered = watcher.removalEventsSeen
    run.reached = run.entered == 1
    run.names = watcher.devices.map(\.displayName)
    run.unmatched = watcher.unmatchedRemovals
    run.outcome.expect(run.reached, "the watcher processed \(run.entered) removal events, not 1 (not exercised)")
    run.outcome.expect(run.names == ["Odd 2"], "listed \(run.names), not [Odd 2]: B was evicted by A's ID-0 removal")
    run.outcome.expect(removals.all == ["Odd 1"], "removal callbacks \(removals.all), not exactly [Odd 1]")
    run.outcome.expect(run.unmatched == 1, "the ID-0 removal was counted \(run.unmatched) times, not once")
    run.removedNames = removals.all
    watcher.stop()
    return run
}

/// Finding 6a: `device(_:)` uses the watcher's key. A request for (0, M, Program) never returns the card 101; an ID-0 request matches
/// only ID-0 cards with the same model and name, byte-literally (U+1D15E and U+1D157 U+1D165 are two names).
private func lookupRun() -> WatcherRun {
    var run = WatcherRun()
    let real = FakeDevice.synthetic(persistentID: 101, modelName: "M", displayName: "Program")
    let discovery = FakeDiscovery(devices: [real])
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.lookup"), discovery: discovery)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 }), "card 101 did not arrive")
    let zeroID = DeviceID(persistentID: 0, fallback: .init(modelName: "M", displayName: "Program"))
    let found = watcher.device(zeroID)
    run.reached = true
    run.published = found == nil ? 0 : 1
    run.outcome.expect(found == nil, "device((0, M, Program)) returned card \(String(describing: found?.id.persistentID)) that has a real ID")
    run.outcome.expect(watcher.device(DeviceID(persistentID: 101))?.displayName == "Program", "device(101) did not find card 101")
    watcher.stop()
    return run
}

private func literalLookupRun() -> WatcherRun {
    var run = WatcherRun()
    let whole = "\u{1D15E}", split = "\u{1D157}\u{1D165}"
    run.outcome.expect(whole == split && !whole.utf16.elementsEqual(split.utf16), "the fixture is wrong: the two spellings must be canonically equal and byte-different (not exercised)")
    let a = FakeDevice.synthetic(persistentID: 0, modelName: "M", displayName: whole)
    let b = FakeDevice.synthetic(persistentID: 0, modelName: "M", displayName: split)
    let discovery = FakeDiscovery(devices: [a, b])
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.literal"), discovery: discovery)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    watcher.waitForDelivery()
    let listed = watcher.devices
    run.reached = listed.contains { $0.displayName.utf16.elementsEqual(whole.utf16) } || listed.count == 1
    run.published = listed.count
    run.outcome.expect(listed.count == 2, "\(listed.count) cards listed, not 2: two spellings of one name were taken for one card")
    let foundWhole = watcher.device(DeviceID(persistentID: 0, fallback: .init(modelName: "M", displayName: whole)))
    let foundSplit = watcher.device(DeviceID(persistentID: 0, fallback: .init(modelName: "M", displayName: split)))
    run.firstUnread = foundSplit?.displayName.utf16.elementsEqual(whole.utf16) ?? false   // the split request returned the whole spelling
    run.outcome.expect(foundWhole?.displayName.utf16.elementsEqual(whole.utf16) == true, "the request with the one-scalar spelling did not find its card")
    run.outcome.expect(foundSplit?.displayName.utf16.elementsEqual(split.utf16) == true, "the request with the two-scalar spelling did not find its own card")
    watcher.stop()
    return run
}

/// `resolveRemoval` (released, public) keeps its behaviour: the ID, else the one ID-0 device, else the one device there is.
private func resolveRemovalOutcome() -> Outcome {
    var outcome = Outcome()
    func info(_ id: Int64, _ name: String) -> DeviceInfo { DeviceInfo(capabilities: FakeDevice.synthetic(persistentID: id, modelName: "M", displayName: name).capabilities) }
    let a = info(0x11, "A"), b = info(0x22, "B"), z = info(0, "Z")
    outcome.expect(DeviceWatcher.resolveRemoval(reportedID: 0x22, known: [a, b])?.displayName == "B", "an ID did not resolve to its device")
    outcome.expect(DeviceWatcher.resolveRemoval(reportedID: 0, known: [a, b]) == nil, "an ID-0 removal with two devices resolved")
    outcome.expect(DeviceWatcher.resolveRemoval(reportedID: 0, known: [a])?.displayName == "A", "an ID-0 removal did not resolve to the one device there is")
    outcome.expect(DeviceWatcher.resolveRemoval(reportedID: 0, known: [a, z])?.displayName == "Z", "an ID-0 removal did not resolve to the one ID-0 device")
    return outcome
}

// MARK: round 12 (Codex review 11, findings 1 and 2): the delivered watermark, DeviceID equality

/// What one round 12 watcher scenario saw.
private struct ObservationRun {
    var outcome = Outcome()
    var reached = false
    var observed: UInt64 = 0
    var lookupBefore: Bool?
    var answer: Bool?
    var stampAfterReport: UInt64 = 0
    var reported: Bool?
    var listed: [Int64] = []
    var arrivals = 0
    var removals = 0
    var stampAfterDelivery: UInt64 = 0
}

/// Finding 1, first scenario (Codex): the card is not listed; its arrival is stamped and queued. The app reads `arrivalStamp`, looks the
/// card up (nil: delivery is pending), the delivery then lists the card, and only now the app reports it gone. The stamp the app read must
/// predate the arrival, so the report is stale: false, the card stays listed, no onRemoval.
private func deliveredBetweenLookupAndReportRun() -> ObservationRun {
    var run = ObservationRun()
    let c = FakeDevice.synthetic(persistentID: 0x1D1, modelName: "Watermark Model", displayName: "Watermark Card")
    let discovery = FakeDiscovery(devices: [])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.watermark.between")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    let removals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    watcher.onRemoval = { _ in removals.add() }
    let id = DeviceID(persistentID: 0x1D1)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    queue.suspend()
    discovery.plug(c)                                   // stamped, queued, not delivered
    run.observed = watcher.arrivalStamp                 // the app's stamp, read before its lookup
    run.lookupBefore = watcher.device(id) == nil        // the lookup answers "absent": the delivery is pending
    queue.resume()
    watcher.waitForDelivery()                           // the delivery lists the card between the lookup and the report
    run.reached = arrivals.count == 1 && watcher.devices.count == 1
    run.answer = watcher.deviceGone(id, observedBefore: run.observed)
    watcher.waitForDelivery()
    run.listed = watcher.devices.map(\.id.persistentID)
    run.removals = removals.count
    run.outcome.expect(run.reached, "the arrival was not delivered between the lookup and the report (not exercised)")
    run.outcome.expect(run.lookupBefore == true, "the lookup found the card before its delivery (not exercised)")
    run.outcome.expect(run.answer == false, "deviceGone answered \(String(describing: run.answer)) for a card whose arrival was delivered after the app's stamp, expected false")
    run.outcome.expect(run.listed == [0x1D1] && run.removals == 0, "listed \(run.listed), \(run.removals) removals: the attached card was removed")
    watcher.stop()
    return run
}

/// Finding 1, second scenario (Codex): the app read stamp 0 and a lookup said "absent"; then arrival 1 and its callback finish before
/// the report. The report is stale (false), `isReportedGone` is false, and `arrivalStamp` is above the app's stamp, so the retry loop
/// looks again at once and finds the card (no event is needed).
private func drainedBeforeReportRun() -> ObservationRun {
    var run = ObservationRun()
    let c = FakeDevice.synthetic(persistentID: 0x1D2, modelName: "Watermark Model", displayName: "Drained Card")
    let discovery = FakeDiscovery(devices: [])
    discovery.reportsRemovals = false
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.watermark.drained"), discovery: discovery)
    let removals = Counter()
    watcher.onRemoval = { _ in removals.add() }
    let id = DeviceID(persistentID: 0x1D2)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.observed = watcher.arrivalStamp
    run.lookupBefore = watcher.device(id) == nil
    discovery.plug(c)
    watcher.waitForDelivery()                           // arrival 1 and its callbacks are done before the report
    run.answer = watcher.deviceGone(id, observedBefore: run.observed)
    run.reported = watcher.isReportedGone(id)
    run.stampAfterReport = watcher.arrivalStamp
    run.reached = watcher.devices.count == 1
    let again = run.stampAfterReport > run.observed ? watcher.device(id) : nil   // the loop looks again at once
    run.listed = watcher.devices.map(\.id.persistentID)
    run.removals = removals.count
    run.outcome.expect(run.reached, "the arrival was not delivered before the report (not exercised)")
    run.outcome.expect(run.lookupBefore == true, "the first lookup found the card (not exercised)")
    run.outcome.expect(run.answer == false && run.reported == false, "deviceGone answered \(String(describing: run.answer)), isReportedGone \(String(describing: run.reported)), expected false and false")
    run.outcome.expect(run.stampAfterReport > run.observed, "arrivalStamp is \(run.stampAfterReport), not above the app's stamp \(run.observed): the loop would wait for an event that never comes")
    run.outcome.expect(again?.id.persistentID == 0x1D2 && run.removals == 0, "the second lookup found \(String(describing: again?.id.persistentID)) with \(run.removals) removals, expected card 466 and none")
    watcher.stop()
    return run
}

/// Finding 1, suspended delivery: while the arrival is stamped and queued `arrivalStamp` is still the app's stamp (the list does not
/// show the card), so the loop waits a short time; when the delivery runs `arrivalStamp` moves and the card is found.
private func suspendedDeliveryRun() -> ObservationRun {
    var run = ObservationRun()
    let c = FakeDevice.synthetic(persistentID: 0x1D3, modelName: "Watermark Model", displayName: "Suspended Card")
    let discovery = FakeDiscovery(devices: [])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.watermark.suspended")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let id = DeviceID(persistentID: 0x1D3)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.observed = watcher.arrivalStamp
    queue.suspend()
    discovery.plug(c)
    run.answer = watcher.deviceGone(id, observedBefore: run.observed)
    run.reported = watcher.isReportedGone(id)
    run.stampAfterReport = watcher.arrivalStamp
    queue.resume()
    watcher.waitForDelivery()
    run.reached = true
    run.stampAfterDelivery = watcher.arrivalStamp
    run.listed = watcher.devices.map(\.id.persistentID)
    run.outcome.expect(run.answer == false && run.reported == false, "deviceGone answered \(String(describing: run.answer)), isReportedGone \(String(describing: run.reported)) while the arrival was queued, expected false and false")
    run.outcome.expect(run.stampAfterReport == run.observed, "arrivalStamp is \(run.stampAfterReport) while the arrival is queued, not the app's stamp \(run.observed): the list does not show the card yet")
    run.outcome.expect(run.stampAfterDelivery == 1 && run.listed == [0x1D3], "after the delivery arrivalStamp is \(run.stampAfterDelivery) and listed \(run.listed), expected 1 and [467]")
    watcher.stop()
    return run
}

/// Finding 1: an arrival the cutoff drops (the old attachment's late announcement) is still DELIVERED: it moves the watermark, so the
/// app that reads `arrivalStamp` sees it covered and does not wait for a stamp that cannot come.
private func droppedArrivalWatermarkRun() -> ObservationRun {
    var run = ObservationRun()
    let c = FakeDevice.synthetic(persistentID: 0x1D4, modelName: "Watermark Model", displayName: "Dropped Card")
    let discovery = FakeDiscovery(devices: [c])
    discovery.reportsRemovals = false
    let queue = DispatchQueue(label: "check.watcher.watermark.dropped")
    let watcher = DeviceWatcher(queue: queue, discovery: discovery)
    let arrivals = Counter()
    watcher.onArrival = { _ in arrivals.add() }
    let id = DeviceID(persistentID: 0x1D4)
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    run.outcome.expect(wait(seconds: 2, until: { watcher.devices.count == 1 && arrivals.count == 1 }), "the card did not arrive")
    queue.suspend()
    discovery.plug(c)                                   // stamp 2, queued
    watcher.deviceGone(id)                              // cuts at the enqueue counter: the queued arrival is dropped at delivery
    queue.resume()
    watcher.waitForDelivery()
    run.reached = arrivals.count == 1 && watcher.devices.isEmpty
    run.stampAfterDelivery = watcher.arrivalStamp
    run.outcome.expect(run.reached, "the queued arrival was not dropped by the cutoff (\(arrivals.count) arrivals, listed \(watcher.devices.count)): not exercised")
    run.outcome.expect(run.stampAfterDelivery == 2, "arrivalStamp is \(run.stampAfterDelivery) after the dropped arrival was delivered, expected 2")
    watcher.stop()
    return run
}

/// Finding 2: the two cards that the watcher lists separately (two spellings of one name) must have two different `DeviceID`s.
private struct DeviceIDRun {
    var outcome = Outcome()
    var reached = false
    var listed = 0
    var distinct = 0
}

private func deviceIDEqualityRun() -> DeviceIDRun {
    var run = DeviceIDRun()
    let whole = "\u{1D15E}", split = "\u{1D157}\u{1D165}"
    run.outcome.expect(whole == split && !whole.utf16.elementsEqual(split.utf16), "the fixture is wrong: the two spellings must be canonically equal and byte-different (not exercised)")
    let a = FakeDevice.synthetic(persistentID: 0, modelName: "M", displayName: whole)
    let b = FakeDevice.synthetic(persistentID: 0, modelName: "M", displayName: split)
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.deviceid"), discovery: FakeDiscovery(devices: [a, b]))
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    watcher.waitForDelivery()
    let devices = watcher.devices
    run.listed = devices.count
    run.distinct = Set(devices.map(\.id)).count
    run.reached = run.listed == 2
    run.outcome.expect(run.listed == 2, "\(run.listed) cards listed, not 2 (not exercised)")
    run.outcome.expect(run.distinct == 2, "\(run.distinct) distinct DeviceIDs for \(run.listed) listed cards: two outputs have equal IDs")
    if run.distinct == 2 {
        // Only now: a trap here would be the finding itself.
        let byID = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0.displayName) })
        run.outcome.expect(byID.count == 2 && byID[devices[0].id]?.utf16.elementsEqual(devices[0].displayName.utf16) == true && byID[devices[1].id]?.utf16.elementsEqual(devices[1].displayName.utf16) == true,
                           "a dictionary keyed by the listed IDs does not return each card's own name")
        let one = DeviceID(persistentID: 0, fallback: .init(modelName: "M", displayName: whole))
        let same = DeviceID(persistentID: 0, fallback: .init(modelName: "M", displayName: String(decoding: Array(whole.utf16), as: UTF16.self)))
        run.outcome.expect(one == same && one.hashValue == same.hashValue, "an ID is not equal to, or hashes differently from, an identical spelling of itself")
        let coded = (try? JSONDecoder().decode(DeviceID.self, from: JSONEncoder().encode(devices[1].id)))
        run.outcome.expect(coded == devices[1].id, "an ID does not survive a Codable round trip")
    }
    watcher.stop()
    return run
}

// MARK: health

private let psListing = """
    COMMAND
    /sbin/launchd
    /Library/DriverExtensions/com.blackmagic-design.DesktopVideoDriver/BlackmagicIO.DExt
    /Library/Frameworks/BlackmagicIO.Helper
    /usr/bin/ps
    """

private func healthOutcome() -> Outcome {
    var outcome = Outcome()
    outcome.expect(Health.countDExt(inPsOutput: psListing) == 1, "counted \(Health.countDExt(inPsOutput: psListing)) driver processes, not 1")
    outcome.expect(Health.countDExt(inPsOutput: psListing + "\n/x/BlackmagicIO.DExt") == 2, "a second instance is not counted")
    outcome.expect(Health.orphanSuspected(dextInstances: 2, attached: 1), "one more than the attached devices is not an orphan")
    outcome.expect(!Health.orphanSuspected(dextInstances: 1, attached: 1), "an equal count is called an orphan")
    return outcome
}

// MARK: stored settings

private func storedOutcome() -> Outcome {
    var outcome = Outcome()
    let fake = FakeDeckLink(devices: [testDevice])
    StoredSettings.factory = fake
    let logged = NSLock()
    var lines: [String] = []
    StoredSettings.log = { logged.lock(); lines.append($0); logged.unlock() }
    defer {
        StoredSettings.factory = RealOutputBackendFactory.shared
        StoredSettings.log = { FileHandle.standardError.write(Data(("DeckLinkKit: " + $0 + "\n").utf8)) }
    }
    let idle: UInt32 = 0x766F_696F
    outcome.expect(StoredSettings.idleOnExit(testID) == .freeze, "the fake's stored idle is not 'last frame' to start with")
    do {
        try StoredSettings.setIdleOnExit(testID, .black, reason: "operator pressed BLACK ON EXIT")
        outcome.expect(fake.stored(testID.persistentID, id: idle) == 0x626C_6163, "the stored idle is \(String(describing: fake.stored(testID.persistentID, id: idle))), not 'blac'")
        outcome.expect(StoredSettings.idleOnExit(testID) == .black, "reading it back says \(String(describing: StoredSettings.idleOnExit(testID)))")
        logged.lock()
        outcome.expect(lines.count == 1 && lines[0].contains("operator pressed BLACK ON EXIT"), "the write was not logged with its reason: \(lines)")
        logged.unlock()
    } catch {
        outcome.expect(false, "\(error)")
    }
    // A change on a HELD configuration is not stored: it goes away with the session.
    if let session = try? OutputSession.open(testID, factory: fake) {
        session.heldConfiguration()?.set(.idleOperation, .idle(.lastFrame))
        session.close()
    }
    outcome.expect(StoredSettings.idleOnExit(testID) == .black, "a held change leaked into the stored preferences")
    return outcome
}

private func stubsOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do { _ = try StoredSettings.inputConnector(testID); outcome.expect(false, "inputConnector pretended to work") } catch {
        outcome.expect(error.isUnsupported && (error.note ?? "").contains("TODO"), "inputConnector says \(error)")
    }
    do { try StoredSettings.setInputConnector(testID, .sdi, reason: "check"); outcome.expect(false, "setInputConnector pretended to work") } catch {
        outcome.expect(error.isUnsupported && (error.note ?? "").contains("TODO"), "setInputConnector says \(error)")
    }
    let done = DispatchSemaphore(value: 0)
    let box = Counter()
    let session = rig.session
    Task {
        do {
            _ = try await session.warmUp(mode: DisplayMode("Hp50"), pixelFormat: .bgra, frames: 3, waitForCompletions: 2, timeout: .seconds(1))
        } catch {
            if let typed = error as? DeckLinkError, typed.isUnsupported, (typed.note ?? "").contains("TODO") { box.add() }
        }
        done.signal()
    }
    outcome.expect(done.wait(timeout: .now() + 3) == .success && box.count == 1, "warmUp is not an honest .unsupported with a TODO")
    return outcome
}

// MARK: read-back code counter

/// Packs luma codes into a v210 row: six pixels per 16 bytes, Cb Y Cr Y Cb Y Cr Y Cb Y Cr Y as 12 components in four words.
private func v210Frame(width: Int, height: Int, luma: (_ x: Int, _ y: Int) -> Int) -> (Data, Int) {
    let rowBytes = V210Layout.rowBytes(width: width)
    var data = Data(count: rowBytes * height)
    data.withUnsafeMutableBytes { raw in
        for y in 0..<height {
            for group in 0..<(width / 6) {
                var components = [Int](repeating: 512, count: 12)
                for pixel in 0..<6 { components[1 + 2 * pixel] = luma(group * 6 + pixel, y) }
                for word in 0..<4 {
                    let value = UInt32(components[word * 3]) | (UInt32(components[word * 3 + 1]) << 10) | (UInt32(components[word * 3 + 2]) << 20)
                    raw.storeBytes(of: value.littleEndian, toByteOffset: y * rowBytes + group * 16 + word * 4, as: UInt32.self)
                }
            }
        }
    }
    return (data, rowBytes)
}

private func readbackOutcome() -> Outcome {
    var outcome = Outcome()
    // A split ramp: the top half is a 10-bit ramp, the bottom half an 8-bit ramp stored in 10 bits (multiples of 4).
    let width = 1920, height = 80
    let (frame, rowBytes) = v210Frame(width: width, height: height) { x, y in
        y < height / 2 ? 64 + x * 876 / (width - 1) : 64 + 4 * (x * 219 / (width - 1))
    }
    let result = frame.withUnsafeBytes { CodeReadback.splitRamp(v210: $0, width: width, height: height, rowBytes: rowBytes) }
    let expectedTop = Set((0..<width).map { 64 + $0 * 876 / (width - 1) }).count
    let expectedBottom = Set((0..<width).map { 64 + 4 * ($0 * 219 / (width - 1)) }).count
    outcome.expect(result.top.distinct == expectedTop && expectedTop == 877, "top band: \(result.top.distinct) distinct codes, expected \(expectedTop)")
    outcome.expect(result.bottom.distinct == expectedBottom && expectedBottom == 220, "bottom band: \(result.bottom.distinct) distinct codes, expected \(expectedBottom)")
    outcome.expect(result.bottom.multiplesOfFour == result.bottom.distinct, "the 8-bit half has codes that are not multiples of 4")
    outcome.expect(result.top.minimum == 64 && result.top.maximum == 940, "top range \(result.top.minimum)-\(result.top.maximum)")
    // 2vuy: Cb Y Cr Y, 8-bit.
    var two = Data(count: width * 2 * 8)
    for y in 0..<8 { for x in 0..<width { two[y * width * 2 + x * 2 + 1] = UInt8(16 + x * 219 / (width - 1)); two[y * width * 2 + x * 2] = 128 } }
    let codes = two.withUnsafeBytes { CodeReadback.lumaCodes2vuy($0, width: width, rowBytes: width * 2, rows: 0..<8) }
    outcome.expect(codes.count == 220, "2vuy ramp: \(codes.count) codes, not 220")
    return outcome
}

// MARK: no lock on the frame path

private let forbidden = ["NSLock", "OSAllocatedUnfairLock", "DispatchQueue", "DispatchSemaphore", "Task {", "Task(", ".lock()", "NSRecursiveLock", "pthread_mutex", "async "]

/// The tokens a frame-path source must not contain (a lock, a queue hop, a task).
private func lockTokens(in text: String) -> [String] { forbidden.filter { text.contains($0) } }

private func between(_ text: String, _ from: String, _ to: String) -> String {
    guard let a = text.range(of: from), let b = text.range(of: to, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.upperBound..<b.lowerBound])
}

private func framePathOutcome(extra: String = "") -> Outcome {
    var outcome = Outcome()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? String(contentsOf: root.appendingPathComponent("Sources/DeckLinkKit/Output/OutputSession.swift"), encoding: .utf8) else {
        return Outcome(problems: ["OutputSession.swift cannot be read"])
    }
    let schedule = between(text, "// MARK: Schedule (any thread, no lock)", "// MARK: Playback")
    let completion = between(text, "// MARK: The completion path (SDK thread)", "// MARK: - Frames")
    let gate = between(text, "final class CallbackGate", "private let gateThreadKey")
    outcome.expect(!schedule.isEmpty && !completion.isEmpty && !gate.isEmpty, "the frame-path sections of OutputSession.swift were not found")
    for (name, source) in [("schedule", schedule + extra), ("completion", completion), ("gate", gate)] {
        outcome.expect(lockTokens(in: source).isEmpty, "\(name) path contains \(lockTokens(in: source)): a lock, a queue hop or a task on the frame path")
    }
    return outcome
}

// MARK: the tools

private func toolsOutcome() -> Outcome {
    var outcome = Outcome()
    guard let exe = Bundle.main.executableURL else { return Outcome(problems: ["no executable URL"]) }
    let directory = exe.deletingLastPathComponent()
    for tool in ["dlk-probe-output", "dlk-probe-capture"] {
        let url = directory.appendingPathComponent(tool)
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            outcome.expect(false, "\(tool) is not built next to the check runner")
            continue
        }
        let process = Process()
        process.executableURL = url
        process.arguments = ["--self-test-callback-thread"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { outcome.expect(false, "\(tool): \(error)"); continue }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        outcome.expect(process.terminationStatus == 0 && String(decoding: data, as: UTF8.self).contains("callback-thread: OK"), "\(tool) self-test: status \(process.terminationStatus)")
    }
    return outcome
}

// MARK: round 19 (K13): an arrival no read gave a PersistentID for

/// What the K13 scenarios saw.
private struct UnreadIdentityRun {
    var outcome = Outcome()
    var reached = false
    var announced = 0
    var events = 0
    var listedAfterUnread: [Int64] = []
    var unread = 0
    var stampAfterUnread: UInt64 = 0
    var listedAfterReal: [Int64] = []
    var listedAfterGone: [Int64] = []
    var removals: [Int64] = []
}

/// The bridge reports identity source "none" (snapshot ID 0, readable model and name): the card is neither listed nor announced nor
/// stamped, and counted. A later arrival of the same card with its real ID lists it once; `deviceGone(realID)` removes it and no ID-0 entry
/// is left. `source` is the identity source of the first arrival: `.noIdentity` is the defect scenario, `.snapshot` a card that READ ID 0.
private func unreadIdentityRun(source: ArrivalIdentitySource) -> UnreadIdentityRun {
    var run = UnreadIdentityRun()
    let discovery = FakeDiscovery()
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.unread"), discovery: discovery)
    let announced = Counter()
    let events = Counter()
    let removals = RemovalLog()
    watcher.onArrival = { _ in announced.add() }
    watcher.onArrivalEvent = { _ in events.add() }
    watcher.onRemoval = { removals.add($0) }
    run.outcome.expect(watcher.start().isOK, "the watcher did not start")
    let zero = FakeDevice.synthetic(persistentID: 0, modelName: "Unread Model", displayName: "Unread Card")
    run.outcome.expect(zero.capabilities.ref.persistentID == 0 && zero.capabilities.displayNameRead, "the fixture is wrong: ID 0 with a read name expected (not exercised)")
    discovery.plug(zero, identitySource: source)
    watcher.waitForDelivery()
    run.reached = zero.capabilities.ref.persistentID == 0
    run.announced = announced.count
    run.events = events.count
    run.listedAfterUnread = watcher.devices.map(\.id.persistentID)
    run.unread = watcher.unreadIdentityArrivals
    run.stampAfterUnread = watcher.arrivalStamp
    let real = FakeDevice.synthetic(persistentID: 0x2A, modelName: "Unread Model", displayName: "Unread Card")
    discovery.plug(real, identitySource: .snapshot)
    watcher.waitForDelivery()
    run.listedAfterReal = watcher.devices.map(\.id.persistentID)
    watcher.deviceGone(DeviceID(persistentID: 0x2A))
    watcher.waitForDelivery()
    run.listedAfterGone = watcher.devices.map(\.id.persistentID)
    run.removals = removals.all
    watcher.stop()
    return run
}

func runDeviceChecks() {
    section("Devices: arrival, removal by ID, the ID-0 rule (round 10)")
    var good = watcherOutcome()
    check("already attached devices arrive; a removal is matched by ID; an ID-0 removal never removes a card with a real ID (counted instead)", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .zeroRemovalFallsBackToOnlyDevice
    var bad = watcherOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("an ID-0 removal that falls back to \"the one device there is\" removes the real-ID card (listed [], not counted)",
                    caught: !bad.ok && bad.reason.contains("was not counted as unmatched (0)"), reason: bad.reason)
    good = resolveRemovalOutcome()
    check("DeviceWatcher.resolveRemoval keeps its released behaviour (ID, the one ID-0 device, the one device there is)", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .ignoresFallback
    bad = resolveRemovalOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("resolveRemoval that ignores the ID-0 fallback resolves nothing for the one device there is", caught: !bad.ok && bad.reason.contains("did not resolve to the one device there is"), reason: bad.reason)
    good = silentPullOutcome()
    check("a pull the driver does not report: deviceGone takes the device off the list once, the replug lists it again; a late removal by ID is not unmatched", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .ignoresDeviceGone
    bad = silentPullOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a watcher that only believes removal events keeps a pulled device listed (Desktop Video 16.5)", caught: !bad.ok, reason: bad.reason)
    DeviceWatcher.mutation = .countsRemovalWithCutoff
    bad = silentPullOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a late removal of a card the app reported gone counted as unmatched", caught: !bad.ok && bad.reason.contains("counted as unmatched (1)"), reason: bad.reason)
    good = queuedArrivalOutcome()
    check("an arrival already queued when deviceGone is called does not bring the device back or call onArrival; a replug afterwards does", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .resurrectsQueuedArrival
    bad = queuedArrivalOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a watcher whose queued arrival undoes deviceGone", caught: !bad.ok, reason: bad.reason)
    good = lateZeroRemovalOutcome()
    check("a late ID-0 removal of a device the app reported gone removes nothing (the other real-ID card stays) and is counted", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .zeroRemovalFallsBackToOnlyDevice
    bad = lateZeroRemovalOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("an ID-0 removal that falls back to the one device listed evicts the other card", caught: !bad.ok && bad.reason.contains("B was evicted"), reason: bad.reason)
    good = firstArrivalQueuedOutcome()
    check("a FIRST arrival still queued when deviceGone is called for a device not yet listed does not list it or call onArrival; a replug does", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .forgetsGoneOfUnlistedDevice
    bad = firstArrivalQueuedOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a watcher that keeps no cutoff for a device that is not listed yet", caught: !bad.ok, reason: bad.reason)
    good = goneOrderOutcome()
    check("a replug that arrives while deviceGone is between its state change and its removal callback is delivered after the removal", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .enqueuesRemovalAfterUnlock
    var badRun = goneOrderRun()
    DeviceWatcher.mutation = .none
    negativeControl("a deviceGone that queues onRemoval after it released the lock (the inverted sequence arrived, arrived, removed)",
                    caught: badRun.invertedWithHelpers && !badRun.outcome.ok,
                    reason: badRun.invertedWithHelpers && !badRun.outcome.ok ? badRun.outcome.reason : "not the inverted sequence (saw \(badRun.seen), helpers done \(badRun.helpersDone)): \(badRun.outcome.reason)")
    good = duplicateGoneOutcome()
    check("a repeated deviceGone keeps the first cutoff, so the queued replug is the only arrival and is listed", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .advancesCutoffOnDuplicateGone
    bad = duplicateGoneOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a repeated deviceGone that moves the cutoff over the queued replug", caught: !bad.ok && bad.reason.contains("replug was discarded"), reason: bad.reason)
    good = consumedRemovalOutcome(zeroID: false)
    check("a repeated deviceGone after the driver's removal event keeps the cutoff: the queued replug is listed, one more arrival", good.ok, detail: good.reason)
    good = consumedRemovalOutcome(zeroID: true)
    check("the same for a device whose own ID is 0", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .movesCutoffAfterConsumedRemoval
    bad = consumedRemovalOutcome(zeroID: false)
    let badZero = consumedRemovalOutcome(zeroID: true)
    DeviceWatcher.mutation = .none
    negativeControl("a removal event that clears the cutoff lets the repeated deviceGone move it over the queued replug", caught: !bad.ok && bad.reason.contains("replug was discarded"), reason: bad.reason)
    negativeControl("the same for a device whose own ID is 0", caught: !badZero.ok && badZero.reason.contains("replug was discarded"), reason: badZero.reason)
    good = unlistedGonePendingOutcome()
    check("deviceGone for a device not listed yet: its late ID-0 removal removes nothing (no ID-0 card listed), the other real-ID card stays, counted", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .zeroRemovalFallsBackToOnlyDevice
    bad = unlistedGonePendingOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("an ID-0 removal that falls back to the one device listed evicts the other card", caught: !bad.ok && bad.reason.contains("B was evicted"), reason: bad.reason)
    good = concurrentQueueOutcome()
    check("on a concurrent supplied queue the callbacks are still delivered in one order (private serial queue)", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .deliversOnSuppliedQueue
    badRun = concurrentQueueRun()
    DeviceWatcher.mutation = .none
    negativeControl("callbacks delivered directly on a concurrent supplied queue run out of order (arrived, arrived, removed)",
                    caught: badRun.invertedWithHelpers && !badRun.outcome.ok,
                    reason: badRun.invertedWithHelpers && !badRun.outcome.ok ? badRun.outcome.reason : "not the inverted sequence (saw \(badRun.seen), helpers done \(badRun.helpersDone)): \(badRun.outcome.reason)")
    var run = zeroRemovalRun()
    check("an ID-0 removal with two ID-0 cards listed removes nothing and is counted; a removal of an unknown real ID is counted", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .zeroRemovalPicksFirstZeroCard
    run = zeroRemovalRun()
    DeviceWatcher.mutation = .none
    negativeControl("an ID-0 removal that takes the first ID-0 card removes one of two (listed [0, 114], removal callbacks [0], not counted)",
                    caught: run.reached && run.listed == [0, 0x72] && run.removed == [0] && run.unmatched == 0,
                    reason: run.reached ? "listed \(run.listed), removals \(run.removed), unmatched \(run.unmatched)" : "not exercised: \(run.outcome.reason)")
    good = zeroIdentityOutcome()
    check("two ID-0 devices are two cards (keyed by model and name): reporting one gone removes that one only", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .sharesZeroIdentity
    bad = zeroIdentityOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("all ID-0 devices sharing one key remove the wrong card", caught: !bad.ok && bad.reason.contains("the wrong card was removed"), reason: bad.reason)
    good = zeroIDOutcome()
    check("an ambiguous ID-0 removal removes nothing and is counted; a device with ID 0 is found by a unique model + name", good.ok, detail: good.reason)
    good = observedBeforeKeepsLaterArrivalOutcome()
    check("deviceGone(observedBefore:) with an arrival stamped after the app's stamp queued: false, no onRemoval, the device stays listed", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .cutoffIsNow
    bad = observedBeforeKeepsLaterArrivalOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a cutoff at the current stamp drops the replug that came after the app's lookup began", caught: !bad.ok && bad.reason.contains("was dropped"), reason: bad.reason)
    DeviceWatcher.mutation = .ignoresStaleness
    bad = observedBeforeKeepsLaterArrivalOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a staleness test that is off removes the device under a queued newer arrival (arrival, then removal)", caught: !bad.ok && bad.reason.contains("answered true") && bad.reason.contains("onRemoval ran for a device that came back"), reason: bad.reason)
    good = staleGoneOutcome()
    check("a deviceGone(observedBefore:) older than the device's delivered arrival changes nothing and answers false", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .ignoresStaleness
    bad = staleGoneOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a stale deviceGone removes the device that came back", caught: !bad.ok && bad.reason.contains("stale deviceGone"), reason: bad.reason)
    good = goneReturnValueOutcome()
    check("deviceGone(observedBefore:) answers true exactly when it queued onRemoval (listed yes, repeat no, unlisted no)", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .goneAlwaysTrue
    bad = goneReturnValueOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a deviceGone that answers true without having queued a removal", caught: !bad.ok && bad.reason.contains("expected false and 1"), reason: bad.reason)
    good = arrivalEventOutcome()
    check("onArrivalEvent follows onArrival and carries busy and the stamp that arrivalStamp shows", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .eventDropsBusy
    bad = arrivalEventOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("an arrival event that always says not busy", caught: !bad.ok && bad.reason.contains("busy flags [false, false]") && !bad.reason.contains("callback order"), reason: bad.reason)
    DeviceWatcher.mutation = .eventWrongStamp
    bad = arrivalEventOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("an arrival event whose stamp is not the one arrivalStamp shows", caught: !bad.ok && bad.reason.contains("event stamps [2, 3]") && !bad.reason.contains("callback order"), reason: bad.reason)
    DeviceWatcher.mutation = .eventStampIsCurrent
    bad = arrivalEventOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("an arrival event that reads the current stamp at delivery shows [2, 2] for two queued arrivals", caught: !bad.ok && bad.reason.contains("event stamps [2, 2]") && !bad.reason.contains("callback order"), reason: bad.reason)

    section("Devices: the watcher, handlers, newer observations")
    good = sendableTypeOutcome()
    check("onArrivalEvent has a @Sendable closure type (a Swift 6 client's @MainActor closure does not trap on a driver thread)", good.ok, detail: good.reason)
    bad = sendableTypeOutcome(untagged: true)
    negativeControl("the type probe reports a handler type that is not @Sendable (onArrival, released API)", caught: !bad.ok && bad.reason.contains("not @Sendable"), reason: bad.reason)
    good = handlerRaceOutcome()
    check("replacing onArrival while an arrival is delivered: the delivery waits for the write and calls the new handler", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .unsyncedHandlers
    bad = handlerRaceOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("handler properties read without a lock call the old handler inside the owner's write", caught: !bad.ok && bad.reason.contains("while the setter was inside its write"), reason: bad.reason)
    good = newerObservationOutcome()
    check("a second pull observed after the replug was delivered and removed moves the cutoff to the newer observation (isReportedGone true); a later replug still lists", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .keepsFirstCutoffOnNewerObservation
    bad = newerObservationOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("a repeated deviceGone(observedBefore:) that keeps the first cutoff leaves the newer report unstanding", caught: !bad.ok && bad.reason.contains("stayed at the first stamp"), reason: bad.reason)
    good = undecodedArrivalOutcome()
    check("finding 6c: an arrival with undecodable capabilities is counted, not stamped (nothing is listed or delivered): an older lookup still removes the card and the guide's loop ends", good.ok, detail: good.reason)
    DeviceWatcher.mutation = .stampsUndecodedArrival
    bad = undecodedArrivalOutcome()
    DeviceWatcher.mutation = .none
    negativeControl("an undecodable arrival stamped under its ID makes a report stale for a callback that never runs", caught: !bad.ok && bad.reason.contains("did not remove the card (answer false"), reason: bad.reason)

    section("Devices: round 10, one identity per card, isReportedGone, Codex review 9 sequences")
    run = handlerDeinitRun()
    check("replacing a handler lets the displaced closure die outside the handler lock: its subscription's deinit can set another handler", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .releasesHandlerUnderLock
    run = handlerDeinitRun()
    DeviceWatcher.mutation = .none
    negativeControl("a displaced closure released under the handler lock hangs the setter (its deinit started, the setter never returned)",
                    caught: run.reached && run.answer == false,
                    reason: run.reached ? run.outcome.reason : "not exercised: the subscription deinit did not start (\(run.outcome.reason))")
    run = secondPullRun()
    check("finding 4/5: A reported gone twice (the second with a fresh stamp after only B announced again): B's ID-0 removal event is counted, B stays listed, no onRemoval(B)", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .swallowsZeroRemovalAfterAbsentReport
    run = secondPullRun()
    DeviceWatcher.mutation = .none
    negativeControl("an entry left by the report for an absent card swallows B's ID-0 removal uncounted (2 removal events processed, listed [0], removals [337], counted 0)",
                    caught: run.reached && run.entered == 2 && run.listed == [0] && run.removed == [0x151] && run.unmatched == 0,
                    reason: run.reached ? "events \(run.entered), listed \(run.listed), removals \(run.removed), counted \(run.unmatched)" : "not exercised: \(run.outcome.reason)")
    DeviceWatcher.mutation = .zeroRemovalRemovesOnlyZeroCard
    run = secondPullRun()
    DeviceWatcher.mutation = .none
    negativeControl("an ID-0 removal that removes the one listed ID-0 card evicts B (2 removal events processed, listed [], removals [337, 0])",
                    caught: run.reached && run.entered == 2 && run.listed.isEmpty && run.removed == [0x151, 0],
                    reason: run.reached ? "events \(run.entered), listed \(run.listed), removals \(run.removed)" : "not exercised: \(run.outcome.reason)")
    for queued in [false, true] {
        run = realReportZeroArrivalRun(queued: queued)
        check("finding 5\(queued ? " (cutoff variant, the ID-0 announcement queued)" : ""): a real-ID card reported gone that returns as ID 0 is a second card; an ID-0 removal event leaves it listed and is counted", run.outcome.ok, detail: run.outcome.reason)
        DeviceWatcher.mutation = .swallowsZeroRemovalAfterAbsentReport
        run = realReportZeroArrivalRun(queued: queued)
        DeviceWatcher.mutation = .none
        negativeControl("the report for 102 leaves an entry that swallows the ID-0 removal uncounted (1 event processed, listed [0], removals [102], counted 0)",
                        caught: run.reached && run.entered == 1 && run.listed == [0] && run.removed == [102] && run.unmatched == 0,
                        reason: run.reached ? "events \(run.entered), listed \(run.listed), removals \(run.removed), counted \(run.unmatched)" : "not exercised: \(run.outcome.reason)")
        DeviceWatcher.mutation = .zeroRemovalRemovesOnlyZeroCard
        run = realReportZeroArrivalRun(queued: queued)
        DeviceWatcher.mutation = .none
        negativeControl("an ID-0 removal that removes the one listed ID-0 card removes the returned 102 (1 event processed, listed [], removals [102, 0])",
                        caught: run.reached && run.entered == 1 && run.listed.isEmpty && run.removed == [102, 0],
                        reason: run.reached ? "events \(run.entered), listed \(run.listed), removals \(run.removed)" : "not exercised: \(run.outcome.reason)")
    }
    run = fallbackResolvesToRealIDRun()
    check("a report by ID 0 + model/name never removes a card listed under a real ID (no cross-key match)", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .reportMatchesFallbackAcrossIDs
    run = fallbackResolvesToRealIDRun()
    DeviceWatcher.mutation = .none
    negativeControl("a report by ID 0 + model/name that also finds a real-ID card removes 101 (answer true, removals [101], listed [202])",
                    caught: run.reached && run.answer == true && run.removed == [101] && run.listed == [202],
                    reason: run.reached ? "answer \(String(describing: run.answer)), removals \(run.removed), listed \(run.listed)" : "not exercised: \(run.outcome.reason)")
    run = reportedGoneRun()
    check("isReportedGone: false for a listed card and a never reported one, true after a report with nothing newer, false while a newer arrival is queued", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .reportedGoneIgnoresNewerArrival
    run = reportedGoneRun()
    DeviceWatcher.mutation = .none
    negativeControl("isReportedGone that ignores a queued newer arrival answers true (the loop would stop before the replug is listed)",
                    caught: run.reached && run.answer == true && run.listed == [0xF1],
                    reason: run.reached ? "answer \(String(describing: run.answer)), listed \(run.listed)" : "not exercised: \(run.outcome.reason)")
    DeviceWatcher.mutation = .reportedGoneIgnoresCutoff
    run = reportedGoneRun()
    DeviceWatcher.mutation = .none
    negativeControl("isReportedGone that answers true for every card that is not listed says so for a card never reported",
                    caught: run.neverReported == true,
                    reason: run.neverReported == nil ? "not exercised: \(run.outcome.reason)" : "never-reported card answered \(String(describing: run.neverReported))")
    run = guideStopRuleRun()
    check("the guide's stop rule: with the first announcement queued, deviceGone(observedBefore:) is false, the lookup finds nothing and isReportedGone is false; after the delivery the card is listed", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .reportedGoneIgnoresCutoff
    run = guideStopRuleRun()
    DeviceWatcher.mutation = .none
    negativeControl("a stop rule that answers true for any absent card ends the loop while the first announcement is queued, then the card is listed (answer true, listed [101])",
                    caught: run.reached && run.answer == true && run.listed == [101],
                    reason: run.reached ? "answer \(String(describing: run.answer)), listed \(run.listed)" : "not exercised: \(run.outcome.reason)")

    section("Devices: round 11, unidentified arrivals, ID-0 removals, lookup by the watcher's key")
    run = unidentifiedArrivalRun()
    check("finding 1: an ID-0 arrival whose display name was not read is not listed, not announced (onArrival, onArrivalEvent) and not stamped; it is counted, and B (named like the model) is the only card published", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .listsUnidentifiedArrival
    run = unidentifiedArrivalRun()
    DeviceWatcher.mutation = .none
    negativeControl("an unread-name ID-0 card is announced under the model name (2 arrival callbacks, the first for the card without a read name, stamp 2)",
                    caught: run.reached && run.published == 2 && run.firstUnread && run.stamp == 2 && run.unidentified == 0,
                    reason: run.reached ? "published \(run.published), first unread \(run.firstUnread), stamp \(run.stamp), counted \(run.unidentified)" : "not exercised: \(run.outcome.reason)")
    run = zeroRemovalSequenceRun()
    check("finding 5 (A/B): A reported gone by its full key, A's delayed ID-0 removal arrives: B stays listed, no onRemoval(B), the event is counted", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .zeroRemovalRemovesOnlyZeroCard
    run = zeroRemovalSequenceRun()
    DeviceWatcher.mutation = .none
    negativeControl("an ID-0 removal that removes the one listed ID-0 card evicts B (1 event processed, listed [], removal callbacks [Odd 1, Odd 2])",
                    caught: run.reached && run.entered == 1 && run.names.isEmpty && run.removedNames == ["Odd 1", "Odd 2"],
                    reason: run.reached ? "events \(run.entered), listed \(run.names), removals \(run.removedNames)" : "not exercised: \(run.outcome.reason)")
    run = lookupRun()
    check("finding 6a: device((0, M, Program)) does not return the card listed under real ID 101; device(101) does", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .lookupMatchesNameAcrossIDs
    run = lookupRun()
    DeviceWatcher.mutation = .none
    negativeControl("a lookup by ID 0 + model/name that also matches a real-ID card returns 101", caught: run.reached && run.published == 1, reason: run.reached ? "device(0, M, Program) returned card 101" : "not exercised: \(run.outcome.reason)")
    run = literalLookupRun()
    check("finding 6a/9: two ID-0 cards named U+1D15E and U+1D157 U+1D165 are two cards and each request finds its own (byte-literal)", run.outcome.ok, detail: run.outcome.reason)
    DeviceWatcher.mutation = .lookupComparesCanonically
    run = literalLookupRun()
    DeviceWatcher.mutation = .none
    negativeControl("a lookup that compares names canonically returns the one-scalar card for the two-scalar request", caught: run.reached && run.published == 2 && run.firstUnread, reason: run.reached ? "the split request returned the whole spelling" : "not exercised: \(run.outcome.reason)")
    DeviceWatcher.mutation = .keyComparesCanonically
    run = literalLookupRun()
    DeviceWatcher.mutation = .none
    negativeControl("a state key that compares names canonically makes the two spellings one card", caught: run.reached && run.published == 1, reason: run.reached ? "one card listed for two spellings" : "not exercised: \(run.outcome.reason)")
    for listedCard in [false, true] {
        var cached = cachedLookupRun(listedCard: listedCard)
        check("finding 6b (\(listedCard ? "listed card replugged" : "first announcement")): an observation taken after the arrival was stamped but before it was delivered is stale: false, no cutoff, the arrival is delivered", cached.outcome.ok, detail: cached.outcome.reason)
        DeviceWatcher.mutation = .arrivalStampIsEnqueueCounter
        cached = cachedLookupRun(listedCard: listedCard)
        DeviceWatcher.mutation = .none
        negativeControl("an arrivalStamp that runs ahead of the delivered list discards the genuine \(listedCard ? "replug and removes the card" : "first arrival")",
                        caught: cached.reached && cached.listed.isEmpty && (listedCard ? (cached.answer == true && cached.removals == 1) : (cached.reported == true && cached.arrivals == 0)),
                        reason: cached.reached ? "answer \(String(describing: cached.answer)), reported \(String(describing: cached.reported)), listed \(cached.listed), arrivals \(cached.arrivals), removals \(cached.removals)" : "not exercised: \(cached.outcome.reason)")
    }

    section("Devices: round 12, delivered watermark and DeviceID equality")
    var observation = deliveredBetweenLookupAndReportRun()
    check("finding 1 (Codex's first scenario): the arrival is delivered between the lookup and the report: deviceGone(observedBefore:) answers false, the card stays listed, no onRemoval", observation.outcome.ok, detail: observation.outcome.reason)
    DeviceWatcher.mutation = .arrivalStampIsEnqueueCounter
    observation = deliveredBetweenLookupAndReportRun()
    DeviceWatcher.mutation = .none
    negativeControl("an arrivalStamp that is the enqueue counter removes the attached card (answer true, listed [], 1 removal)",
                    caught: observation.reached && observation.lookupBefore == true && observation.answer == true && observation.listed.isEmpty && observation.removals == 1,
                    reason: observation.reached ? "answer \(String(describing: observation.answer)), listed \(observation.listed), removals \(observation.removals)" : "not exercised: \(observation.outcome.reason)")
    observation = drainedBeforeReportRun()
    check("finding 1 (Codex's second scenario): the arrival is drained before the report: false, not reported gone, arrivalStamp is above the app's stamp and the next lookup finds the card", observation.outcome.ok, detail: observation.outcome.reason)
    observation = suspendedDeliveryRun()
    check("finding 1 (suspended delivery): while the arrival is queued the report is false and arrivalStamp is still the app's stamp; after the delivery it moves and the card is listed", observation.outcome.ok, detail: observation.outcome.reason)
    DeviceWatcher.mutation = .arrivalStampIsEnqueueCounter
    observation = suspendedDeliveryRun()
    DeviceWatcher.mutation = .none
    negativeControl("an arrivalStamp that is the enqueue counter moves to 1 while the arrival is still queued and the list does not show the card",
                    caught: observation.reached && observation.observed == 0 && observation.stampAfterReport == 1,
                    reason: observation.reached ? "stamp while queued \(observation.stampAfterReport), the app's stamp \(observation.observed)" : "not exercised: \(observation.outcome.reason)")
    observation = droppedArrivalWatermarkRun()
    check("finding 1: an arrival the cutoff drops is delivered and moves arrivalStamp", observation.outcome.ok, detail: observation.outcome.reason)
    DeviceWatcher.mutation = .watermarkSkipsDroppedArrival
    observation = droppedArrivalWatermarkRun()
    DeviceWatcher.mutation = .none
    negativeControl("a watermark that skips a dropped arrival stays at 1 although arrival 2 was delivered",
                    caught: observation.reached && observation.stampAfterDelivery == 1,
                    reason: observation.reached ? "arrivalStamp \(observation.stampAfterDelivery) after the dropped arrival" : "not exercised: \(observation.outcome.reason)")
    var idRun = deviceIDEqualityRun()
    check("finding 2: two cards listed with canonically equal names (U+1D15E, U+1D157 U+1D165) have two different DeviceIDs; a dictionary over them does not trap; Codable round-trips", idRun.outcome.ok, detail: idRun.outcome.reason)
    DeviceID.wrongComparesFallbackAsStrings = true
    idRun = deviceIDEqualityRun()
    DeviceID.wrongComparesFallbackAsStrings = false
    negativeControl("String equality on the fallback makes the two listed cards one DeviceID (2 listed, 1 distinct)",
                    caught: idRun.reached && idRun.listed == 2 && idRun.distinct == 1,
                    reason: idRun.reached ? "\(idRun.listed) listed, \(idRun.distinct) distinct" : "not exercised: \(idRun.outcome.reason)")

    section("Devices: round 19 (K13), an arrival no read gave a PersistentID for")
    var unread = unreadIdentityRun(source: .noIdentity)
    unread.outcome.expect(unread.announced == 0 && unread.events == 0, "\(unread.announced) arrival callbacks and \(unread.events) events for an arrival no read gave an ID for, expected none")
    unread.outcome.expect(unread.listedAfterUnread.isEmpty, "listed \(unread.listedAfterUnread) after the unread arrival: it is listed under ID 0")
    unread.outcome.expect(unread.unread == 1, "counted \(unread.unread) times in unreadIdentityArrivals, not once")
    unread.outcome.expect(unread.stampAfterUnread == 0, "arrivalStamp is \(unread.stampAfterUnread) after the unread arrival: it was stamped")
    unread.outcome.expect(unread.listedAfterReal == [0x2A], "listed \(unread.listedAfterReal) after the real-ID arrival, expected [42]")
    unread.outcome.expect(unread.listedAfterGone.isEmpty && unread.removals == [0x2A], "after deviceGone(42) listed \(unread.listedAfterGone), removals \(unread.removals): an ID-0 entry is left")
    check("K13: an arrival whose PersistentID no read gave is not listed under ID 0, not announced, not stamped, and counted; the same card with its real ID is listed once and deviceGone(real ID) leaves nothing behind", unread.outcome.ok, detail: unread.outcome.reason)
    DeviceWatcher.mutation = .listsUnreadIdentityAsZero
    unread = unreadIdentityRun(source: .noIdentity)
    DeviceWatcher.mutation = .none
    negativeControl("an unread-ID arrival listed under ID 0 (1 callback, 1 event, listed [0], not counted, then two cards [0, 42] and a leftover [0] after deviceGone)",
                    caught: unread.reached && unread.announced == 1 && unread.events == 1 && unread.listedAfterUnread == [0] && unread.unread == 0
                        && unread.listedAfterReal == [0, 0x2A] && unread.listedAfterGone == [0],
                    reason: unread.reached ? "callbacks \(unread.announced), events \(unread.events), listed \(unread.listedAfterUnread), counted \(unread.unread), then \(unread.listedAfterReal), after gone \(unread.listedAfterGone)" : "not exercised: \(unread.outcome.reason)")
    var readZero = unreadIdentityRun(source: .snapshot)
    readZero.outcome.expect(readZero.announced == 1 && readZero.events == 1, "\(readZero.announced) callbacks and \(readZero.events) events for a card that READ ID 0, expected 1 each")
    readZero.outcome.expect(readZero.listedAfterUnread == [0] && readZero.unread == 0, "listed \(readZero.listedAfterUnread), counted \(readZero.unread): a card that read ID 0 must be listed under ID 0 and not counted")
    readZero.outcome.expect(readZero.stampAfterUnread == 1, "arrivalStamp is \(readZero.stampAfterUnread), expected 1")
    check("K13: an arrival whose ID was READ as 0 (identity source snapshot) is still listed under ID 0 with its model and name (round 11 rule unchanged)", readZero.outcome.ok, detail: readZero.outcome.reason)
    readZero = unreadIdentityRun(source: .callback)
    check("K13: the same for identity source callback", readZero.listedAfterUnread == [0] && readZero.unread == 0 && readZero.announced == 1, detail: "listed \(readZero.listedAfterUnread), counted \(readZero.unread), callbacks \(readZero.announced)")

    section("Health: the driver extension count")
    good = healthOutcome()
    check("BlackmagicIO.DExt lines are counted; one more than the devices is an orphan", good.ok, detail: good.reason)
    Health.mutation = .countsAnyBlackmagicProcess
    bad = healthOutcome()
    Health.mutation = .none
    negativeControl("counting every Blackmagic process", caught: !bad.ok, reason: bad.reason)

    section("Stored settings: explicit, read back, logged")
    good = storedOutcome()
    check("idle-on-exit is written to the stored preferences, read back and logged with its reason; a held change is not stored", good.ok, detail: good.reason)
    StoredSettings.mutation = .skipsWrite
    bad = storedOutcome()
    StoredSettings.mutation = .none
    negativeControl("a write that never reaches the preferences", caught: !bad.ok, reason: bad.reason)
    good = stubsOutcome()
    check("API pieces not built in step 1 (warmUp, the stored input connector) answer .unsupported with a TODO, never a silent success", good.ok, detail: good.reason)

    section("Read-back: distinct luma codes of a captured frame")
    good = readbackOutcome()
    check("a split ramp through v210 reads 877 and 220 codes (the Recorder loop numbers); 2vuy reads 220", good.ok, detail: good.reason)
    CodeReadback.mutation = .readsChromaAsLuma
    bad = readbackOutcome()
    CodeReadback.mutation = .none
    negativeControl("reading the chroma components as luma", caught: !bad.ok, reason: bad.reason)

    section("Frame path: no lock, no queue hop, no task")
    good = framePathOutcome()
    check("the schedule path, the completion path and the gate of OutputSession.swift contain no lock, queue, semaphore or task", good.ok, detail: good.reason)
    bad = framePathOutcome(extra: "\nlock.lock()\n")
    negativeControl("a lock added to the schedule path is found by the scan", caught: !bad.ok, reason: bad.reason)

    section("Tools")
    good = toolsOutcome()
    check("dlk-probe-output and dlk-probe-capture run their hidden foreign-thread self-tests", good.ok, detail: good.reason)
}
