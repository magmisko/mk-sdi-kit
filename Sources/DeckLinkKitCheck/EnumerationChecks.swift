import DeckLinkKit
import DeckLinkKitCore
import DeckLinkKitTesting
import Foundation

// v0.2.0, round 7 part C (K3, K5, K9, K11, K12): enumeration and identity in the bridge. The REAL snapshot producer, the real output
// and input opens and the hub's real arrival code run over a fake device iterator (DLKEngineSnapshotFakeIteratorBegin) and fake
// devices whose PersistentID read can fail (K9). No runtime and no card is touched while a fake is on. Each rule has a NEGATIVE
// CONTROL: DLKEngineSnapshotSetMutation switches the old behaviour back on in the bridge itself.

private let enumerationFailed = Int32(bitPattern: 0x80FF_0007)
private let noDevice = Int32(bitPattern: 0x80FF_0001)

private enum Mutation {
    static let dropUnreadableID: Int32 = 1
    static let failureIsEnd: Int32 = 2
    static let separateIDReads: Int32 = 4
    static let unreadableIsAbsent: Int32 = 8
    static let removalPrefersOwnRead: Int32 = 16
    static let zeroReadIsFailed: Int32 = 32
    static let replayKeepsOldIdentity: Int32 = 64
    static let endItemLeaked: Int32 = 128
}

/// A negative control counts as caught only when the failure is the one the control is about (`text` is in a problem), not any
/// failure: a fixture that did not run would otherwise pass for a caught mutation.
func bridgeControlCaught(_ outcome: Outcome, _ text: String) -> Bool {
    // Round 10: a control whose scenario was not reached ("not exercised") is never caught, whatever else it says.
    !outcome.problems.contains { $0.contains("not exercised") } && outcome.problems.contains { $0.contains(text) }
}

/// Runs `body` with the fake iterator on and the mutation `mutation` set; both are put back before it returns.
private func withFakeIterator<T>(devices: Int32, unreadable: UInt32 = 0, failAtStep: Int32 = -1, mutation: Int32 = 0, _ body: () -> T) -> T {
    mkdl_debug_set_no_runtime(0)
    DLKEngineSnapshotFakeIteratorBegin(devices, unreadable, failAtStep)
    DLKEngineSnapshotSetMutation(mutation)
    defer {
        DLKEngineSnapshotSetMutation(0)
        DLKEngineSnapshotFakeIteratorEnd()
    }
    return body()
}

private func scopedSnapshot(ids: [Int64]) -> (status: Int32, snapshot: DeviceSnapshot?) {
    var status: Int32 = -1
    let raw: UnsafeMutablePointer<CChar>? = ids.withUnsafeBufferPointer { buffer in
        var options = DLKDeviceSnapshotOptions(outputOnly: 1, skipBusy: 0, persistentIDs: buffer.baseAddress,
                                               persistentIDCount: Int32(buffer.count))
        return DLKEngineDeviceSnapshotJSONWithStatus(&options, &status)
    }
    guard let data = DeckLinkSnapshotParsing.take(raw) else { return (status, nil) }
    return (status, try? DeviceSnapshot.decode(data))
}

// MARK: K3 / K9: a scoped snapshot keeps a device whose ID cannot be read

/// Three devices 101, 102 (ID unreadable), 103; the daemon asks for 101 only. The document must hold 101 and the device that could not
/// be identified (it may be the card the app wants), and not 103.
private func unreadableIDKeptOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    withFakeIterator(devices: 3, unreadable: 0b010, mutation: mutation) {
        let (status, snapshot) = scopedSnapshot(ids: [101])
        outcome.expect(status == 0, "the snapshot answered status \(String(format: "0x%08X", UInt32(bitPattern: status)))")
        guard let snapshot else { outcome.expect(false, "no document"); return }
        let ids = snapshot.devices.map { $0.persistentID }
        let unreadable = snapshot.devices.filter { !$0.identity.persistentID.ok }
        outcome.expect(ids.contains(101), "device 101 is not in the scoped document (\(ids))")
        outcome.expect(!ids.contains(103), "device 103, outside the filter, is in the document (\(ids))")
        outcome.expect(unreadable.count == 1, "the device whose PersistentID read failed is not in the scoped document (\(snapshot.devices.count) entries, \(unreadable.count) unreadable)")
    }
    return outcome
}

/// The same through the app's call: `outputRefreshResult` returns the entry in `undecodable`, `outputRefresh` (as before) drops it.
private func refreshResultOutcome() -> Outcome {
    var outcome = Outcome()
    withFakeIterator(devices: 3, unreadable: 0b010) {
        let host = RealDeckLinkHost()
        switch host.outputRefreshResult(persistentIDs: [101], skipBusy: false) {
        case .failure(let error):
            outcome.expect(false, "outputRefreshResult failed: \(error)")
        case .success(let listing):
            outcome.expect(listing.devices.map { $0.ref.persistentID } == [101], "decodable devices \(listing.devices.map { $0.ref.persistentID })")
            outcome.expect(listing.undecodable.count == 1, "\(listing.undecodable.count) undecodable entries, not 1")
        }
        let plain = host.outputRefresh(persistentIDs: [101], skipBusy: false)
        outcome.expect(plain.devices.map { $0.ref.persistentID } == [101], "outputRefresh changed: \(plain.devices.map { $0.ref.persistentID })")
    }
    return outcome
}

// MARK: K3: an iterator failure is an error, not the end of the list

private func iteratorFailureOutcome(failAt: Int32, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    withFakeIterator(devices: 3, failAtStep: failAt, mutation: mutation) {
        let (status, snapshot) = scopedSnapshot(ids: [])
        outcome.expect(status == enumerationFailed, "a failed iterator step answered status \(String(format: "0x%08X", UInt32(bitPattern: status))) with \(snapshot?.devices.count ?? -1) devices, not ENUMERATION_FAILED")
        outcome.expect(snapshot == nil, "a failed iterator step still produced a document of \(snapshot?.devices.count ?? 0) devices")
        let host = RealDeckLinkHost()
        switch host.devicesResult() {
        case .success(let listing):
            outcome.expect(false, "devicesResult answered a list of \(listing.devices.count) after a failed step")
        case .failure(let error):
            outcome.expect(error.isEnumerationFailed, "devicesResult failed with \(error), not a could-not-enumerate error")
            outcome.expect(!error.isDeviceGone, "a failed step was reported as a device gone")
        }
    }
    return outcome
}

/// The documented end of a complete list (S_FALSE) is the end: the list is whole, no error.
private func completeListOutcome() -> Outcome {
    var outcome = Outcome()
    withFakeIterator(devices: 3) {
        let (status, snapshot) = scopedSnapshot(ids: [])
        outcome.expect(status == 0, "a complete list answered status \(String(format: "0x%08X", UInt32(bitPattern: status)))")
        outcome.expect(snapshot?.devices.map { $0.persistentID } == [101, 102, 103], "complete list read as \(String(describing: snapshot?.devices.map { $0.persistentID }))")
    }
    return outcome
}

/// `devicesResult` maps the bridge's two failures (no runtime, could not enumerate) and a missing document; a recorder replaces the
/// bridge so that no runtime is touched.
private func statusMappingOutcome() -> Outcome {
    var outcome = Outcome()
    let saved = RealDeckLinkHost.fullSnapshotChecked
    defer { RealDeckLinkHost.fullSnapshotChecked = saved }
    let host = RealDeckLinkHost()
    func answer(_ status: Int32) -> Result<RealDeckLinkHost.Listing, DeckLinkError> {
        RealDeckLinkHost.fullSnapshotChecked = { $0.pointee = status; return nil }
        return host.devicesResult()
    }
    if case .failure(let error) = answer(Int32(bitPattern: 0x80FF_0002)) {
        outcome.expect(error.isDeviceGone, "no runtime is not a gone-style error: \(error)")
    } else { outcome.expect(false, "no runtime gave a list") }
    if case .failure(let error) = answer(enumerationFailed) {
        outcome.expect(error.isEnumerationFailed, "could-not-enumerate was mapped to \(error)")
    } else { outcome.expect(false, "could-not-enumerate gave a list") }
    return outcome
}

// MARK: K12: the opens

private func outputOpenOutcome(failAt: Int32, target: Int64, unreadable: UInt32 = 0, mutation: Int32 = 0, expected: Int32) -> Outcome {
    var outcome = Outcome()
    withFakeIterator(devices: 3, unreadable: unreadable, failAtStep: failAt, mutation: mutation) {
        var handle: OpaquePointer?
        let hr = mkdl_output_open(target, &handle)
        if hr == 0 { mkdl_output_close(handle) }
        outcome.expect(hr == expected, "mkdl_output_open(\(target)) answered \(String(format: "0x%08X", UInt32(bitPattern: hr))), not \(String(format: "0x%08X", UInt32(bitPattern: expected)))")
    }
    return outcome
}

private func inputOpenOutcome(failAt: Int32, target: Int64, unreadable: UInt32 = 0, mutation: Int32 = 0, expected: Int32) -> Outcome {
    var outcome = Outcome()
    withFakeIterator(devices: 3, unreadable: unreadable, failAtStep: failAt, mutation: mutation) {
        var handle: OpaquePointer?
        let hr = mkdl_input_open(target, &handle)
        if hr == 0 { mkdl_input_close(handle) }
        outcome.expect(hr == expected, "mkdl_input_open(\(target)) answered \(String(format: "0x%08X", UInt32(bitPattern: hr))), not \(String(format: "0x%08X", UInt32(bitPattern: expected)))")
    }
    return outcome
}

// MARK: K5 / K11: one identity per arrival

private final class ArrivalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivals: [RealDeckLinkHost.Arrival] = []
    private var removals: [Int64] = []
    func arrived(_ arrival: RealDeckLinkHost.Arrival) { lock.lock(); arrivals.append(arrival); lock.unlock() }
    func removed(_ id: Int64) { lock.lock(); removals.append(id); lock.unlock() }
    var last: RealDeckLinkHost.Arrival? { lock.lock(); defer { lock.unlock() }; return arrivals.last }
    var removedIDs: [Int64] { lock.lock(); defer { lock.unlock() }; return removals }
}

/// A fake device arrives through the hub's own arrival code; its i-th PersistentID read fails when bit i of `mask` is set
/// (0: the callback's read, 1: the snapshot's, 2: the removal's). Returns what the host heard.
private func arrival(mask: UInt32, thenRemove: Bool = false, mutation: Int32 = 0) -> (arrival: RealDeckLinkHost.Arrival?, removed: [Int64]) {
    guard mkdl_debug_hub_fake_begin() == 0 else { return (nil, []) }
    defer { mkdl_debug_hub_fake_end() }
    DLKEngineSnapshotSetMutation(mutation)
    defer { DLKEngineSnapshotSetMutation(0) }
    let log = ArrivalLog()
    let host = RealDeckLinkHost()
    guard host.startMonitoring(onArrivedDetailed: { log.arrived($0) }, onRemoved: { log.removed($0) }).isOK else { return (nil, []) }
    defer { host.stopMonitoring() }
    mkdl_debug_hub_fake_device_arrive(0x65, mask)
    if thenRemove { mkdl_debug_hub_fake_device_remove() }
    return (log.last, log.removedIDs)
}

private func jsonID(_ arrival: RealDeckLinkHost.Arrival) -> Int64? { arrival.capabilities?.ref.persistentID }

private func identityOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    // The callback's read fails (it would have given 0), the snapshot's works: the snapshot's ID, from "snapshot".
    let a = arrival(mask: 0b001, mutation: mutation)
    outcome.expect(a.arrival?.persistentID == 0x65, "callback read failed, snapshot readable: the host got ID \(String(describing: a.arrival?.persistentID)), not 0x65")
    outcome.expect(a.arrival.flatMap(jsonID) == 0x65, "the JSON's ID is \(String(describing: a.arrival.flatMap(jsonID))), not 0x65")
    outcome.expect(a.arrival?.identitySource == .snapshot, "the source is \(String(describing: a.arrival?.identitySource)), not snapshot")
    // The snapshot's read fails, the callback's works: the callback's ID, from "callback", in the JSON too.
    let b = arrival(mask: 0b010, mutation: mutation)
    outcome.expect(b.arrival?.persistentID == 0x65, "snapshot read failed, callback readable: the host got ID \(String(describing: b.arrival?.persistentID)), not 0x65")
    outcome.expect(b.arrival.flatMap(jsonID) == 0x65, "the JSON's ID is \(String(describing: b.arrival.flatMap(jsonID))) when only the callback read, not 0x65")
    outcome.expect(b.arrival?.identitySource == .callback, "the source is \(String(describing: b.arrival?.identitySource)), not callback")
    // Neither read works: no identity, and it says so.
    let c = arrival(mask: 0b011, mutation: mutation)
    outcome.expect(c.arrival?.persistentID == 0, "both reads failed: the host got ID \(String(describing: c.arrival?.persistentID)), not 0")
    outcome.expect(c.arrival?.identitySource == .noIdentity, "the source is \(String(describing: c.arrival?.identitySource)), not none")
    return outcome
}

/// Runs `body` over a fake hub (no SDK call) with the snapshot mutation `mutation`; an output stays subscribed when `holdOutput`
/// (the discovery then installs with no host, as an output-first start does).
private func withFakeHub(mutation: Int32, holdOutput: Bool = false, _ body: () -> Void) -> Bool {
    mkdl_debug_set_no_runtime(0)
    guard mkdl_debug_hub_fake_begin() == 0 else { return false }
    defer { mkdl_debug_hub_fake_end() }
    DLKEngineSnapshotSetMutation(mutation)
    defer { DLKEngineSnapshotSetMutation(0) }
    if holdOutput { mkdl_debug_hub_hold_output(1) }
    defer { if holdOutput { mkdl_debug_hub_hold_output(0) } }
    body()
    return true
}

/// Starts a host over the fake hub that logs into `log`; the caller stops it.
private func startLoggingHost(_ log: ArrivalLog) -> RealDeckLinkHost? {
    let host = RealDeckLinkHost()
    guard host.startMonitoring(onArrivedDetailed: { log.arrived($0) }, onRemoved: { log.removed($0) }).isOK else { return nil }
    return host
}

/// A successful read of 0 is a read: the arrival announces 0 from the "callback" when the snapshot's read fails. Round 14: the hub
/// keeps no record, so the removal reports its own read (the leaving device then answers 101).
private func zeroReadOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    let ran = withFakeHub(mutation: mutation) {
        let log = ArrivalLog()
        guard let host = startLoggingHost(log) else { outcome.expect(false, "the host did not start"); return }
        defer { host.stopMonitoring() }
        mkdl_debug_hub_fake_device_arrive(0, 0b010)   // the callback reads 0; the snapshot's read fails
        outcome.expect(log.last != nil, "not exercised: no arrival reached the host")
        outcome.expect(log.last?.identitySource == .callback, "a successful callback read of 0: the source is \(String(describing: log.last?.identitySource)), not callback")
        outcome.expect(log.last.flatMap(jsonID) == 0, "the JSON's ID is \(String(describing: log.last.flatMap(jsonID))) after a successful callback read of 0, not 0")
        mkdl_debug_hub_fake_device_set_id(101)
        mkdl_debug_hub_fake_device_remove()
        outcome.expect(!log.removedIDs.isEmpty, "not exercised: no removal reached the host")
        outcome.expect(log.removedIDs == [101], "the removal named \(log.removedIDs), not its own read [101]")
    }
    outcome.expect(ran, "a real discovery is installed; the check cannot run")
    return outcome
}

/// An announced 0 from FAILED reads is no identity: a removal whose own read works reports that read.
private func failedAnnouncementOutcome() -> Outcome {
    var outcome = Outcome()
    let ran = withFakeHub(mutation: 0) {
        let log = ArrivalLog()
        guard let host = startLoggingHost(log) else { outcome.expect(false, "the host did not start"); return }
        defer { host.stopMonitoring() }
        mkdl_debug_hub_fake_device_arrive(101, 0b011)   // both arrival reads fail
        outcome.expect(log.last?.persistentID == 0 && log.last?.identitySource == .noIdentity, "not exercised: both reads failed: \(String(describing: log.last))")
        mkdl_debug_hub_fake_device_remove()             // read 2 works: 101
        outcome.expect(!log.removedIDs.isEmpty, "not exercised: no removal reached the host")
        outcome.expect(log.removedIDs == [101], "an announced 0 from failed reads beat the removal's successful read: the removal named \(log.removedIDs), not [101]")
    }
    outcome.expect(ran, "a real discovery is installed; the check cannot run")
    return outcome
}

// MARK: K3 (round 8): display-mode and profile walks, and an end that carries an item

private func fakeQuery(kind: Int32, count: Int32, failAt: Int32, mutation: Int32 = 0) -> (ok: Bool, items: Int, hr: String?)? {
    DLKEngineSnapshotSetMutation(mutation)
    defer { DLKEngineSnapshotSetMutation(0) }
    guard let data = DeckLinkSnapshotParsing.take(DLKEngineSnapshotFakeQueryJSON(kind, count, failAt)),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let ok = object["ok"] as? Bool else { return nil }
    return (ok, (object["value"] as? [Any])?.count ?? 0, object["hr"] as? String)
}

private func walkFailureOutcome(kind: Int32, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    let what = kind == 0 ? "display-mode" : "profile"
    guard let whole = fakeQuery(kind: kind, count: 3, failAt: -1), let broken = fakeQuery(kind: kind, count: 3, failAt: 1, mutation: mutation) else {
        return Outcome(problems: ["the fake \(what) walk gave no document"])
    }
    outcome.expect(whole.ok && whole.items == 3, "a complete \(what) walk gave ok \(whole.ok) with \(whole.items) items, not 3")
    outcome.expect(!broken.ok && broken.hr != nil, "a failed step of the \(what) walk was read as a list of \(broken.items) (ok \(broken.ok)), not as a failed query")
    return outcome
}

private func endItemOutcome(mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    DLKEngineSnapshotSetMutation(mutation)
    defer { DLKEngineSnapshotSetMutation(0) }
    let releases = DLKEngineSnapshotFakeEndItemReleases()
    outcome.expect(releases == 1, "an item that came with the end of the list was released \(releases) times, not once")
    return outcome
}

/// Round 8: an arrival's document is decoded once on the driver thread (under the hub's lock), not once for the capabilities and
/// again for the identity source.
private func decodeOnceOutcome(wrong: Bool = false) -> Outcome {
    var outcome = Outcome()
    RealDeckLinkHost.wrongDecodesArrivalTwice = wrong
    defer { RealDeckLinkHost.wrongDecodesArrivalTwice = false }
    let ran = withFakeHub(mutation: 0) {
        let log = ArrivalLog()
        guard let host = startLoggingHost(log) else { outcome.expect(false, "the host did not start"); return }
        defer { host.stopMonitoring() }
        let before = DeviceSnapshot.decodeCount
        mkdl_debug_hub_fake_device_arrive(101, 0)
        let decodes = DeviceSnapshot.decodeCount - before
        outcome.expect(log.last?.persistentID == 101, "the arrival was not delivered")
        outcome.expect(decodes == 1, "one arrival document was decoded \(decodes) times, not once")
    }
    outcome.expect(ran, "a real discovery is installed; the check cannot run")
    return outcome
}

/// Round 8: a device whose display-mode query FAILED is told apart from a device without modes. The synthetic document is edited
/// (its output side keeps its modes, then loses them to a failed query) and read through DeviceCapabilities.
private func modeQueryFailureOutcome(wrong: Bool = false) -> Outcome {
    var outcome = Outcome()
    DeviceCapabilities.wrongFailedModeQueryIsEmptyList = wrong
    defer { DeviceCapabilities.wrongFailedModeQueryIsEmptyList = false }
    guard let data = DeckLinkSnapshotParsing.take(DLKEngineDeviceSnapshotSyntheticJSON()),
          var document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          var devices = document["devices"] as? [[String: Any]], var device = devices.first,
          var output = device["output"] as? [String: Any], var side = output["value"] as? [String: Any] else {
        return Outcome(problems: ["the synthetic document could not be read"])
    }
    func capabilities(_ document: [String: Any]) -> DeviceCapabilities? {
        guard let data = try? JSONSerialization.data(withJSONObject: document),
              let snapshot = try? DeviceSnapshot.decode(data), let first = snapshot.devices.first else { return nil }
        return try? DeviceCapabilities(first)
    }
    guard let whole = capabilities(document) else { return Outcome(problems: ["the synthetic device did not decode"]) }
    outcome.expect(!whole.outputModesQueryFailed && whole.outputModes.count == 1, "a readable mode list: failed \(whole.outputModesQueryFailed), \(whole.outputModes.count) modes")
    outcome.expect(!whole.inputModesQueryFailed, "a device without an input side was reported as a failed input mode query")
    let intactDocument = document
    let intactSide = side
    side["displayModes"] = ["ok": false, "hr": "0x80004005"]
    output["value"] = side
    device["output"] = output
    devices[0] = device
    document["devices"] = devices
    guard let broken = capabilities(document) else { return Outcome(problems: ["the edited document did not decode"]) }
    outcome.expect(broken.outputModes.isEmpty, "a failed mode query listed \(broken.outputModes.count) modes")
    outcome.expect(broken.outputModesQueryFailed, "a failed display-mode query is not marked as failed (outputModes is empty)")
    // The input side: a device that HAS one (same side as the output's), whose display-mode query failed; its output side is intact.
    var failedInputSide = intactSide
    failedInputSide["displayModes"] = ["ok": false, "hr": "0x80004005"]
    var inputDevice = (intactDocument["devices"] as? [[String: Any]])?.first ?? [:]
    inputDevice["input"] = ["ok": true, "value": failedInputSide]
    var inputDocument = intactDocument
    inputDocument["devices"] = [inputDevice]
    guard let brokenInput = capabilities(inputDocument) else { return Outcome(problems: ["the document with a failed input mode query did not decode"]) }
    outcome.expect(brokenInput.canInput && brokenInput.inputModes.isEmpty, "a failed input mode query: canInput \(brokenInput.canInput), \(brokenInput.inputModes.count) input modes")
    outcome.expect(brokenInput.inputModesQueryFailed, "a failed input display-mode query is not marked as failed (inputModes is empty)")
    outcome.expect(!brokenInput.outputModesQueryFailed && brokenInput.outputModes.count == 1, "the intact output side of that device was reported as failed or lost its modes")
    return outcome
}

/// Round 9 (review 8, public API): an app's own factory builds a successful `Listing` from its own enumeration. This file is another
/// module than DeckLinkKit, so it compiles only when `Listing` has a public initializer.
private func listingInitOutcome() -> Outcome {
    var outcome = Outcome()
    guard let data = DeckLinkSnapshotParsing.take(DLKEngineDeviceSnapshotSyntheticJSON()),
          let snapshot = try? DeviceSnapshot.decode(data), let first = snapshot.devices.first,
          let capabilities = try? DeviceCapabilities(first) else { return Outcome(problems: ["the synthetic device did not decode"]) }
    let listing = RealDeckLinkHost.Listing(devices: [capabilities], busy: [1], undecodable: [first])
    outcome.expect(listing.devices.count == 1 && listing.busy == [1] && listing.undecodable.count == 1, "a Listing built by an external module lost its fields")
    let empty = RealDeckLinkHost.Listing()
    outcome.expect(empty.devices.isEmpty && empty.busy.isEmpty && empty.undecodable.isEmpty, "an empty Listing is not empty")
    return outcome
}

func runEnumerationChecks() {
    section("Enumeration and identity (v0.2.0: K3, K5, K9, K11, K12) over fake iterators and fake devices")

    var good = unreadableIDKeptOutcome()
    check("a scoped snapshot keeps the device whose PersistentID read failed (and drops a read ID outside the filter)", good.ok, detail: good.reason)
    var bad = unreadableIDKeptOutcome(mutation: Mutation.dropUnreadableID)
    negativeControl("a PersistentID filter that drops the device whose ID read failed (before v0.2.0)", caught: bridgeControlCaught(bad, "is not in the scoped document"), reason: bad.reason)
    good = refreshResultOutcome()
    check("outputRefreshResult lists the unreadable device as undecodable; outputRefresh is as before", good.ok, detail: good.reason)

    good = completeListOutcome()
    check("the documented end of a complete list (S_FALSE) is the end: a whole document, status 0", good.ok, detail: good.reason)
    good = iteratorFailureOutcome(failAt: 1)
    check("a failed iterator step in the middle of the list is ENUMERATION_FAILED, not a shorter list", good.ok, detail: good.reason)
    good = iteratorFailureOutcome(failAt: 3)
    check("a failed step where the end should be is ENUMERATION_FAILED too", good.ok, detail: good.reason)
    bad = iteratorFailureOutcome(failAt: 1, mutation: Mutation.failureIsEnd)
    negativeControl("a snapshot that takes a failed iterator step for the end of the list (before v0.2.0)", caught: bridgeControlCaught(bad, "a failed iterator step answered status"), reason: bad.reason)
    good = statusMappingOutcome()
    check("devicesResult maps no runtime and could-not-enumerate to their errors", good.ok, detail: good.reason)

    good = outputOpenOutcome(failAt: 1, target: 103, expected: enumerationFailed)
    check("mkdl_output_open answers ENUMERATION_FAILED when Next fails before the card (never NO_DEVICE)", good.ok, detail: good.reason)
    bad = outputOpenOutcome(failAt: 1, target: 103, mutation: Mutation.failureIsEnd, expected: enumerationFailed)
    negativeControl("an output open that takes a failed Next for the end of the list answers NO_DEVICE (before v0.2.0)", caught: bridgeControlCaught(bad, "mkdl_output_open(103) answered 0x80FF0001"), reason: bad.reason)
    good = outputOpenOutcome(failAt: -1, target: 999, expected: noDevice)
    check("mkdl_output_open answers NO_DEVICE only after a complete list without the card", good.ok, detail: good.reason)
    good = outputOpenOutcome(failAt: -1, target: 999, unreadable: 0b100, expected: enumerationFailed)
    check("mkdl_output_open does not say NO_DEVICE when a device in the list could not be identified", good.ok, detail: good.reason)
    bad = outputOpenOutcome(failAt: -1, target: 999, unreadable: 0b100, mutation: Mutation.unreadableIsAbsent, expected: enumerationFailed)
    negativeControl("an output open that treats an unidentifiable device as absent answers NO_DEVICE", caught: bridgeControlCaught(bad, "mkdl_output_open(999) answered 0x80FF0001"), reason: bad.reason)

    good = inputOpenOutcome(failAt: 1, target: 103, expected: enumerationFailed)
    check("mkdl_input_open answers ENUMERATION_FAILED when Next fails before the card (never NO_DEVICE)", good.ok, detail: good.reason)
    bad = inputOpenOutcome(failAt: 1, target: 103, mutation: Mutation.failureIsEnd, expected: enumerationFailed)
    negativeControl("an input open that takes a failed Next for the end of the list answers NO_DEVICE (before v0.2.0)", caught: bridgeControlCaught(bad, "mkdl_input_open(103) answered 0x80FF0001"), reason: bad.reason)
    good = inputOpenOutcome(failAt: -1, target: 999, expected: noDevice)
    check("mkdl_input_open answers NO_DEVICE only after a complete list without the card", good.ok, detail: good.reason)

    good = identityOutcome()
    check("an arrival carries ONE identity: the snapshot's when readable, else the callback's, with its source, same ID in the JSON", good.ok, detail: good.reason)
    bad = identityOutcome(mutation: Mutation.separateIDReads)
    negativeControl("an arrival that reports the callback's own read next to the snapshot's (before v0.2.0)", caught: bridgeControlCaught(bad, "callback read failed, snapshot readable"), reason: bad.reason)
    // Round 14: the removal reports its own read, else 0 (HubChecks: ownReadFails, ownReadDiffers, late removal, retains nothing).
    // Round 8 (review 7): identity through every path, and the walks that the fake device cannot reach.
    good = zeroReadOutcome()
    check("a successful callback read of 0 is a read: announced as 0 from the callback; the removal reports its own read", good.ok, detail: good.reason)
    bad = zeroReadOutcome(mutation: Mutation.zeroReadIsFailed)
    negativeControl("an arrival that takes a successful read of 0 for a failed read", caught: bridgeControlCaught(bad, "a successful callback read of 0: the source is"), reason: bad.reason)
    good = failedAnnouncementOutcome()
    check("an announced 0 from two failed reads is no identity: the removal reports its own successful read", good.ok, detail: good.reason)

    good = walkFailureOutcome(kind: 0)
    check("a failed step of a display-mode walk is a failed query, a complete walk is the whole list", good.ok, detail: good.reason)
    bad = walkFailureOutcome(kind: 0, mutation: Mutation.failureIsEnd)
    negativeControl("a display-mode walk that takes a failed step for the end of the list", caught: bridgeControlCaught(bad, "a failed step of the display-mode walk"), reason: bad.reason)
    good = walkFailureOutcome(kind: 1)
    check("a failed step of a profile walk is a failed query, a complete walk is the whole list", good.ok, detail: good.reason)
    bad = walkFailureOutcome(kind: 1, mutation: Mutation.failureIsEnd)
    negativeControl("a profile walk that takes a failed step for the end of the list", caught: bridgeControlCaught(bad, "a failed step of the profile walk"), reason: bad.reason)
    good = endItemOutcome()
    check("an iterator step that answers the end together with an item releases the item", good.ok, detail: good.reason)
    bad = endItemOutcome(mutation: Mutation.endItemLeaked)
    negativeControl("a walk that drops the item that came with the end of the list", caught: bridgeControlCaught(bad, "was released 0 times"), reason: bad.reason)
    good = inputOpenOutcome(failAt: -1, target: 999, unreadable: 0b100, expected: enumerationFailed)
    check("mkdl_input_open does not say NO_DEVICE when a device in the list could not be identified", good.ok, detail: good.reason)
    bad = inputOpenOutcome(failAt: -1, target: 999, unreadable: 0b100, mutation: Mutation.unreadableIsAbsent, expected: enumerationFailed)
    negativeControl("an input open that treats an unidentifiable device as absent answers NO_DEVICE", caught: bridgeControlCaught(bad, "mkdl_input_open(999) answered 0x80FF0001"), reason: bad.reason)

    good = decodeOnceOutcome()
    check("an arrival's document is decoded once on the driver thread", good.ok, detail: good.reason)
    bad = decodeOnceOutcome(wrong: true)
    negativeControl("a trampoline that decodes the arrival document twice (before round 8)", caught: bridgeControlCaught(bad, "decoded 2 times"), reason: bad.reason)
    good = modeQueryFailureOutcome()
    check("DeviceCapabilities marks a failed display-mode query (an empty list is then 'not read'), not only an empty list", good.ok, detail: good.reason)
    bad = modeQueryFailureOutcome(wrong: true)
    negativeControl("a capability model that reads a failed display-mode query as a device without modes (before round 8)", caught: bridgeControlCaught(bad, "a failed display-mode query is not marked as failed"), reason: bad.reason)
    negativeControl("a capability model that reads a failed INPUT display-mode query as a device without modes (before round 8)", caught: bridgeControlCaught(bad, "a failed input display-mode query is not marked as failed"), reason: bad.reason)
    good = listingInitOutcome()
    check("RealDeckLinkHost.Listing can be built by an app's own factory (public initializer)", good.ok, detail: good.reason)

    runBusyDirectionChecks()
    runRound20BridgeChecks()
}

// MARK: K14 (round 19): a busy snapshot says which direction is busy and keeps the free direction

/// One fake device with busy word `word`, read with `skipBusy` (and `outputOnly` as the daemon's refresh does). The fake answers
/// E_NOINTERFACE (0x80000004) to a side it is asked for and the snapshot writes 0x80004004 for a side it did not ask for, so the
/// document itself says which side was queried; the QueryInterface counts say the same from the bridge's side.
private func busySnapshot(word: Int32, outputOnly: Bool, mutation: Int32 = 0)
    -> (device: DeckLinkDeviceDocument?, queriedOutput: Int64, queriedInput: Int64) {
    DLKEngineSnapshotSetMutation(mutation)
    defer { DLKEngineSnapshotSetMutation(0) }
    DLKEngineSnapshotCallCountsReset()
    var options = DLKDeviceSnapshotOptions(outputOnly: outputOnly ? 1 : 0, skipBusy: 1, persistentIDs: nil, persistentIDCount: 0)
    let raw = DLKEngineDeviceSnapshotFakeBusyJSON(&options, word)
    var counts = DLKSnapshotCallCounts()
    DLKEngineSnapshotCallCountsGet(&counts)
    guard let data = DeckLinkSnapshotParsing.take(raw), let snapshot = try? DeviceSnapshot.decode(data) else {
        return (nil, counts.queryInterfaceOutput, counts.queryInterfaceInput)
    }
    return (snapshot.devices.first, counts.queryInterfaceOutput, counts.queryInterfaceInput)
}

extension DeviceBusyState {
    /// 0 free, 1 capture, 2 playback, 3 both (the check's own mapping, independent of the kit's).
    static func fromWord(_ word: Int) -> DeviceBusyState { [.free, .capture, .playback, .both][word] }
}

/// The document of one busy fake device as the arrival parser takes it.
private func arrivalDocument(word: Int32, outputOnly: Bool) -> Data {
    var options = DLKDeviceSnapshotOptions(outputOnly: outputOnly ? 1 : 0, skipBusy: 1, persistentIDs: nil, persistentIDCount: 0)
    return DeckLinkSnapshotParsing.take(DLKEngineDeviceSnapshotFakeBusyJSON(&options, word)) ?? Data()
}

private typealias DeckLinkDeviceDocument = DeviceSnapshot.Device

private let sideAsked = "0x80000004"     // the fake's E_NOINTERFACE (macOS COM): the side was queried
private let sideNotQueried = "0x80004004"  // E_ABORT: the side was deliberately not queried

private func busyDirectionOutcome(word: Int32, outputOnly: Bool, output: Bool, input: Bool, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    let scope = "busy word \(word), outputOnly \(outputOnly)"
    let result = busySnapshot(word: word, outputOnly: outputOnly, mutation: mutation)
    guard let device = result.device else { outcome.expect(false, "\(scope): the document did not decode"); return outcome }
    // A scenario that did not run asks for nothing and says so: never a pass for a negative control.
    let expectedState: DeviceBusyState = word < 0 ? .unknown : DeviceBusyState.fromWord(Int(word))
    outcome.expect(device.busy != nil, "not exercised: \(scope): the document carries no busy probe")
    outcome.expect(device.busyState == expectedState, "\(scope): the document says busy \(String(describing: device.busyState)), expected \(expectedState)")
    if word < 0 {
        let expectedHR = word == -1 ? "0x80000008" : "0x80000004"
        outcome.expect(device.busy?.ok == false && device.busy?.hr == expectedHR, "\(scope): the busy probe reads \(String(describing: device.busy)), expected a failed query \(expectedHR)")
        outcome.expect(RealDeckLinkHost.parseArrival(arrivalDocument(word: word, outputOnly: outputOnly)).busy,
                       "\(scope): a failed busy probe is not listed as busy (it reads as free)")
    }
    outcome.expect(device.output.hr == (output ? sideAsked : sideNotQueried),
                   "\(scope): the output side reads \(String(describing: device.output.hr)), expected \(output ? "queried" : "not queried")")
    outcome.expect(device.input.hr == (input ? sideAsked : sideNotQueried),
                   "\(scope): the input side reads \(String(describing: device.input.hr)), expected \(input ? "queried" : "not queried")")
    outcome.expect(result.queriedOutput == (output ? 1 : 0), "\(scope): QueryInterface(IDeckLinkOutput) was called \(result.queriedOutput) times")
    outcome.expect(result.queriedInput == (input ? 1 : 0), "\(scope): QueryInterface(IDeckLinkInput) was called \(result.queriedInput) times")
    if let capabilities = try? DeviceCapabilities(device) {
        outcome.expect(capabilities.busy == expectedState, "\(scope): DeviceCapabilities.busy is \(String(describing: capabilities.busy))")
    } else {
        outcome.expect(false, "\(scope): DeviceCapabilities did not decode")
    }
    if word != 0 {
        // Profiles, configuration and the rest of the status stay unread on a busy device (shared between the two directions).
        outcome.expect(device.profiles.hr == sideNotQueried, "\(scope): the profiles of a busy device were read")
        outcome.expect(device.configuration.hr == sideNotQueried, "\(scope): the configuration of a busy device was read")
        outcome.expect(word < 0 ? !device.status.ok : device.status.value?.keys.sorted() == ["bmdDeckLinkStatusBusy"],
                       "\(scope): the status holds more than the busy word")
    }
    return outcome
}

private func olderDocumentOutcome() -> Outcome {
    var outcome = Outcome()
    // A document without the busy field (an older kit, or a snapshot without skipBusy) decodes as before, busy nil.
    DLKEngineSnapshotCallCountsReset()
    var options = DLKDeviceSnapshotOptions(outputOnly: 0, skipBusy: 0, persistentIDs: nil, persistentIDCount: 0)
    guard let data = DeckLinkSnapshotParsing.take(DLKEngineDeviceSnapshotFakeBusyJSON(&options, 2)),
          let snapshot = try? DeviceSnapshot.decode(data), let device = snapshot.devices.first else {
        outcome.expect(false, "the snapshot without skipBusy did not decode"); return outcome
    }
    outcome.expect(device.busy == nil, "a snapshot without skipBusy carries a busy word (\(String(describing: device.busy)))")
    outcome.expect(device.busyState == nil, "busyState is not nil without a busy probe")
    outcome.expect((try? DeviceCapabilities(device))?.busy == nil, "DeviceCapabilities.busy is not nil without a busy word")
    return outcome
}

/// A fake device from the bridge's busy fixture (PersistentID 101, output interface answers, full duplex).
private func busyFakeDevice(word: Int32) -> FakeDevice? {
    var options = DLKDeviceSnapshotOptions(outputOnly: 0, skipBusy: 1, persistentIDs: nil, persistentIDCount: 0)
    guard let data = DeckLinkSnapshotParsing.take(DLKEngineDeviceSnapshotFakeBusyJSON2(&options, word, 1, 0)),
          let snapshot = try? DeviceSnapshot.decode(data), let device = snapshot.devices.first,
          let capabilities = try? DeviceCapabilities(device) else { return nil }
    return FakeDevice(capabilities: capabilities, snapshot: data)
}

/// Round 21 (review 20, finding 1): a busy arrival of a card the watcher lists keeps the cached capabilities (a busy snapshot reads less)
/// but must carry its busy state and word into the list: otherwise `device(id)` says free while the event says another process captures.
private func busyArrivalUpdatesStateOutcome(_ mutation: DeviceWatcher.Mutation = .none, probeless: Bool = false) -> Outcome {
    var outcome = Outcome()
    DeviceWatcher.mutation = mutation
    defer { DeviceWatcher.mutation = .none }
    guard let free = busyFakeDevice(word: 0), let capture = busyFakeDevice(word: 1) else {
        return Outcome(problems: ["not exercised: the busy fixtures did not decode"])
    }
    guard free.capabilities.busy == .free, capture.capabilities.busy == .capture, capture.capabilities.busyWord == 1 else {
        return Outcome(problems: ["not exercised: the fixtures read \(String(describing: free.capabilities.busy)) and \(String(describing: capture.capabilities.busy))"])
    }
    // Round 22 (review 21): an app's backend may forward a busy arrival WITHOUT the probe (busy nil, word nil); its model name differs, so
    // a busy arrival that replaced the whole cached entry would show.
    let busyArrival = probeless ? FakeDevice.synthetic(persistentID: 101, modelName: "Probeless Busy Model", displayName: "Probeless Busy") : capture
    guard !probeless || (busyArrival.capabilities.ref.modelName != free.capabilities.ref.modelName && busyArrival.capabilities.busy == nil) else {
        return Outcome(problems: ["not exercised: the busy arrival fixture is not distinct from the free one or carries a probe"])
    }
    let discovery = FakeDiscovery()
    let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.busystate"), discovery: discovery)
    defer { watcher.stop() }
    outcome.expect(watcher.start().isOK, "not exercised: the watcher did not start")
    let id = DeviceID(persistentID: 101)
    discovery.plug(free)
    watcher.waitForDelivery()
    guard watcher.device(id)?.capabilities.busy == .free else {
        outcome.expect(false, "not exercised: the free arrival was not listed as free (\(String(describing: watcher.device(id)?.capabilities.busy)))")
        return outcome
    }
    discovery.plug(busyArrival, busy: true)
    watcher.waitForDelivery()
    let after = watcher.device(id)
    let wantState: DeviceBusyState? = probeless ? nil : .capture
    let wantWord: Int64? = probeless ? nil : 1
    outcome.expect(after?.capabilities.busy == wantState && after?.capabilities.busyWord == wantWord,
                   "after a busy arrival the watcher's lookup says \(String(describing: after?.capabilities.busy)) word \(String(describing: after?.capabilities.busyWord)), not \(String(describing: wantState)) and \(String(describing: wantWord)) (stale)")
    outcome.expect(after?.capabilities.ref.modelName == free.capabilities.ref.modelName,
                   "a busy arrival replaced the cached capabilities (model \(after?.capabilities.ref.modelName ?? "nil"), not \(free.capabilities.ref.modelName))")
    return outcome
}

func runBusyDirectionChecks() {
    section("A busy arrival updates the watcher's busy state (v0.2.0 round 21)")
    let stale = busyArrivalUpdatesStateOutcome()
    check("a busy arrival of a listed card carries its busy state and word into the watcher's list (the lookup matches the event)", stale.ok, detail: stale.reason)
    let probeless = busyArrivalUpdatesStateOutcome(probeless: true)
    check("a busy arrival without the probe (an app's backend) clears the cached free state instead of leaving it, and keeps the other cached capabilities", probeless.ok, detail: probeless.reason)
    let staleBad = busyArrivalUpdatesStateOutcome(.busyArrivalKeepsStaleState)
    negativeControl("a busy arrival that leaves the cached busy state as it was (round 20)",
                    caught: !staleBad.problems.contains { $0.contains("not exercised") } && staleBad.problems.contains { $0.contains("(stale)") },
                    reason: staleBad.reason)

    section("A busy snapshot says which direction is busy and keeps the free one (v0.2.0 round 19: K14)")
    let dropAll: Int32 = 512  // DLK_SNAPSHOT_MUTATION_BUSY_DROPS_ALL

    var good = busyDirectionOutcome(word: 1, outputOnly: true, output: true, input: false)
    check("a card busy in CAPTURE only (word 1): the daemon's scope keeps the output side, the document says busy 1", good.ok, detail: good.reason)
    var bad = busyDirectionOutcome(word: 1, outputOnly: true, output: true, input: false, mutation: dropAll)
    negativeControl("a busy snapshot that drops both sides for any busy word (before round 19): the output side of a capture-busy card is gone",
                    caught: bridgeControlCaught(bad, "the output side reads Optional(\"0x80004004\")"), reason: bad.reason)
    good = busyDirectionOutcome(word: 1, outputOnly: false, output: true, input: false)
    check("a card busy in capture only, full scope: the output side is kept, the busy input side is not queried", good.ok, detail: good.reason)
    good = busyDirectionOutcome(word: 2, outputOnly: false, output: false, input: true)
    check("a card busy in PLAYBACK only (word 2), full scope: the input side is kept, the busy output side is not queried", good.ok, detail: good.reason)
    bad = busyDirectionOutcome(word: 2, outputOnly: false, output: false, input: true, mutation: dropAll)
    negativeControl("a busy snapshot that drops both sides for any busy word (before round 19): the input side of a playback-busy card is gone",
                    caught: bridgeControlCaught(bad, "the input side reads Optional(\"0x80004004\")"), reason: bad.reason)
    good = busyDirectionOutcome(word: 2, outputOnly: true, output: false, input: false)
    check("a card busy in playback only, outputOnly scope (the daemon): nothing is queried, as before; the document says busy 2", good.ok, detail: good.reason)
    good = busyDirectionOutcome(word: 3, outputOnly: false, output: false, input: false)
    check("a card busy in BOTH directions (word 3): identity and busy word only, as before", good.ok, detail: good.reason)
    good = busyDirectionOutcome(word: 0, outputOnly: false, output: true, input: true)
    check("an idle card read with skipBusy (word 0): both sides queried, the document says busy 0", good.ok, detail: good.reason)
    // K15: a failed busy probe is unknown (never free): identity only, nothing else queried, listed as busy.
    let failedControl: Int32 = 1024  // DLK_SNAPSHOT_MUTATION_FAILED_PROBE_IS_FREE
    for (word, what) in [(Int32(-1), "the busy read fails"), (Int32(-2), "the status interface is refused")] {
        good = busyDirectionOutcome(word: word, outputOnly: false, output: false, input: false)
        check("a skipBusy snapshot where \(what): the state is unknown, identity only, listed as busy (not read as free)", good.ok, detail: good.reason)
        good = busyDirectionOutcome(word: word, outputOnly: true, output: false, input: false)
        check("a skipBusy output-only snapshot where \(what): unknown too, no output-mode matrix", good.ok, detail: good.reason)
    }
    bad = busyDirectionOutcome(word: -1, outputOnly: true, output: false, input: false, mutation: failedControl)
    negativeControl("a failed busy probe that reads as free: the full row with the output-mode matrix (before round 19)",
                    caught: bridgeControlCaught(bad, "QueryInterface(IDeckLinkOutput) was called 1 times"), reason: bad.reason)
    good = olderDocumentOutcome()
    check("a document without a busy word decodes as before (busy nil)", good.ok, detail: good.reason)
}

// MARK: round 20 (review 19): the K13 counter on the real path, the released busy flag, duplex, the serial-port bit

/// One fake device read with `skipBusy`. `sides`: bit 0 the output interface answers, bit 1 the input interface; `duplex`: 0 full, 1 half,
/// 2 simplex, 3 inactive, -1 unreadable.
private struct BusyRead {
    var device: DeviceSnapshot.Device?
    var data = Data()
    var queriedOutput: Int64 = 0
    var queriedInput: Int64 = 0
}

private func busyRead(word: Int32, sides: Int32 = 0, duplex: Int32 = 0, outputOnly: Bool, mutation: Int32 = 0) -> BusyRead {
    DLKEngineSnapshotSetMutation(mutation)
    defer { DLKEngineSnapshotSetMutation(0) }
    DLKEngineSnapshotCallCountsReset()
    var options = DLKDeviceSnapshotOptions(outputOnly: outputOnly ? 1 : 0, skipBusy: 1, persistentIDs: nil, persistentIDCount: 0)
    let raw = DLKEngineDeviceSnapshotFakeBusyJSON2(&options, word, sides, duplex)
    var counts = DLKSnapshotCallCounts()
    DLKEngineSnapshotCallCountsGet(&counts)
    var read = BusyRead(queriedOutput: counts.queryInterfaceOutput, queriedInput: counts.queryInterfaceInput)
    guard let data = DeckLinkSnapshotParsing.take(raw), let snapshot = try? DeviceSnapshot.decode(data) else { return read }
    read.data = data
    read.device = snapshot.devices.first
    return read
}

private func stateName(_ state: DeviceBusyState?) -> String { state.map { "\($0)" } ?? "nil" }

/// K13 (review 19, finding 1): the bridge's arrival for a card no read gave a PersistentID for carries a failed PersistentID query, so its
/// capabilities do not decode. Through the REAL discovery (fake hub) the watcher must still count it as an unread identity.
private func realUnreadIdentityOutcome(mutation: DeviceWatcher.Mutation = .none) -> Outcome {
    var outcome = Outcome()
    let ran = withFakeHub(mutation: 0) {
        let watcher = DeviceWatcher(queue: DispatchQueue(label: "check.watcher.real-unread"), discovery: RealDiscovery())
        let announced = Counter()
        watcher.onArrival = { _ in announced.add() }
        DeviceWatcher.mutation = mutation
        defer { DeviceWatcher.mutation = .none; watcher.stop() }
        guard watcher.start().isOK else { outcome.expect(false, "not exercised: the watcher did not start"); return }
        mkdl_debug_hub_fake_device_arrive(101, 0b011)   // both PersistentID reads of the arrival fail
        watcher.waitForDelivery()
        outcome.expect(watcher.unreadIdentityArrivals + watcher.undecodedArrivals > 0, "not exercised: the arrival reached neither counter")
        outcome.expect(watcher.unreadIdentityArrivals == 1, "unreadIdentityArrivals is \(watcher.unreadIdentityArrivals) after an arrival no read gave an ID for, expected 1")
        outcome.expect(watcher.undecodedArrivals == 0, "undecodedArrivals is \(watcher.undecodedArrivals) for an arrival whose identity source is none, expected 0")
        outcome.expect(watcher.devices.isEmpty && announced.count == 0, "the unread arrival was listed \(watcher.devices.count) times and announced \(announced.count) times")
    }
    outcome.expect(ran, "not exercised: a real discovery is installed; the check cannot run")
    return outcome
}

/// K14 follow-up (review 19, finding 2): a card another process captures from is still `busy` for the released whole-card flag and
/// `Listing.busy`, although its output side is kept; the directional answer is `DeviceCapabilities.busy` and the sides present.
private func conservativeBusyOutcome(word: Int32, expected: DeviceBusyState, keepsOutput: Bool, wrong: Bool = false) -> Outcome {
    var outcome = Outcome()
    RealDeckLinkHost.wrongBusyFollowsKeptSide = wrong
    defer { RealDeckLinkHost.wrongBusyFollowsKeptSide = false }
    let scope = "busy word \(word), the output interface answers"
    let read = busyRead(word: word, sides: 1, outputOnly: true)
    guard let device = read.device, let capabilities = try? DeviceCapabilities(device) else {
        outcome.expect(false, "not exercised: \(scope): the document did not decode"); return outcome
    }
    outcome.expect(device.output.ok == keepsOutput, "not exercised: \(scope): the output side is \(device.output.ok ? "kept" : "not kept"), expected \(keepsOutput ? "kept" : "not kept")")
    outcome.expect(capabilities.busy == expected && capabilities.busyWord == Int64(word),
                   "\(scope): DeviceCapabilities.busy is \(stateName(capabilities.busy)) with word \(String(describing: capabilities.busyWord)), expected \(expected)")
    outcome.expect(capabilities.canOutput == keepsOutput, "\(scope): canOutput is \(capabilities.canOutput), expected \(keepsOutput)")
    let arrival = RealDeckLinkHost.parseArrivalDocument(read.data)
    outcome.expect(arrival.busy, "\(scope): the arrival says busy false for a card another process uses")
    // The listing the daemon's refresh reads: the same document through `outputRefreshResult`.
    let saved = RealDeckLinkHost.scopedSnapshotChecked
    RealDeckLinkHost.scopedSnapshotChecked = { options, status in
        status.pointee = 0
        return DLKEngineDeviceSnapshotFakeBusyJSON2(options, word, 1, 0)
    }
    defer { RealDeckLinkHost.scopedSnapshotChecked = saved }
    switch RealDeckLinkHost().outputRefreshResult() {
    case .success(let listing):
        outcome.expect(listing.devices.map(\.ref.persistentID) == [101], "not exercised: \(scope): the listing holds \(listing.devices.map(\.ref.persistentID))")
        outcome.expect(listing.busy.contains(101), "\(scope): Listing.busy is \(listing.busy.sorted()), the card another process uses is missing")
    case .failure(let error):
        outcome.expect(false, "not exercised: \(scope): the refresh failed: \(error)")
    }
    return outcome
}

/// K14 follow-up (review 19, finding 3): a direction is kept only on a card that reports FULL duplex.
private func duplexOutcome(duplex: Int32, word: Int32, mutation: Int32 = 0) -> Outcome {
    var outcome = Outcome()
    let scope = "duplex \(duplex), busy word \(word), both side interfaces answer"
    let read = busyRead(word: word, sides: 3, duplex: duplex, outputOnly: false, mutation: mutation)
    guard let device = read.device else { outcome.expect(false, "not exercised: \(scope): the document did not decode"); return outcome }
    outcome.expect(device.busyState == DeviceBusyState.fromWord(Int(word)), "not exercised: \(scope): the busy state is \(stateName(device.busyState))")
    let full = duplex == 0
    let freeQueries: Int64 = full ? 1 : 0
    let freeSide: Int64 = word == 1 ? read.queriedOutput : read.queriedInput
    let freeName = word == 1 ? "IDeckLinkOutput" : "IDeckLinkInput"
    outcome.expect(freeSide == freeQueries,
                   "\(scope): QueryInterface(\(freeName)) was called \(freeSide) times on a \(full ? "full-duplex" : "half-duplex or unreadable-duplex") card, expected \(freeQueries)")
    let busySide: Int64 = word == 1 ? read.queriedInput : read.queriedOutput
    outcome.expect(busySide == 0, "\(scope): the busy side was queried \(busySide) times")
    outcome.expect(RealDeckLinkHost.parseArrivalDocument(read.data).busy, "\(scope): the arrival says busy false")
    return outcome
}

/// K15 follow-up (review 19, finding 4): words 4..7 carry the serial-port bit; only bits 0 and 1 are video busyness.
private func serialBitOutcome(word: Int32, mutation: Int32 = 0, wrongSwift: Bool = false) -> Outcome {
    var outcome = Outcome()
    DeviceBusyState.wrongSerialBitIsVideo = wrongSwift
    defer { DeviceBusyState.wrongSerialBitIsVideo = false }
    let table: [Int32: (state: DeviceBusyState, output: Int64, input: Int64)] = [4: (.free, 1, 1), 5: (.capture, 1, 0), 6: (.playback, 0, 1), 7: (.both, 0, 0)]
    guard let want = table[word] else { return Outcome(problems: ["not exercised: no expectation for word \(word)"]) }
    let scope = "busy word \(word)"
    let read = busyRead(word: word, outputOnly: false, mutation: mutation)
    guard let device = read.device, let capabilities = try? DeviceCapabilities(device) else {
        outcome.expect(false, "not exercised: \(scope): the document did not decode"); return outcome
    }
    outcome.expect(device.busy?.ok == true, "not exercised: \(scope): the document carries no busy probe")
    outcome.expect(capabilities.busy == want.state, "\(scope): busy state is \(stateName(capabilities.busy)), expected \(want.state)")
    outcome.expect(capabilities.busyWord == Int64(word), "\(scope): the raw word is \(String(describing: capabilities.busyWord))")
    outcome.expect(read.queriedOutput == want.output, "\(scope): QueryInterface(IDeckLinkOutput) was called \(read.queriedOutput) times, expected \(want.output)")
    outcome.expect(read.queriedInput == want.input, "\(scope): QueryInterface(IDeckLinkInput) was called \(read.queriedInput) times, expected \(want.input)")
    if want.state == .free {
        outcome.expect(device.profiles.hr == sideAsked, "\(scope): the profiles were not read: the serial-port bit made the card busy")
        outcome.expect(!RealDeckLinkHost.parseArrivalDocument(read.data).busy, "\(scope): the arrival says busy for a card whose video sides are free")
    }
    return outcome
}

func runRound20BridgeChecks() {
    section("Round 20: K13 on the real path, the released busy flag, duplex and the serial-port bit")
    var good = realUnreadIdentityOutcome()
    check("K13: an arrival no read gave a PersistentID for, through the real discovery, counts in unreadIdentityArrivals (not undecodedArrivals) and is not listed", good.ok, detail: good.reason)
    var bad = realUnreadIdentityOutcome(mutation: .checksDecodeBeforeIdentity)
    negativeControl("a watcher that decodes before it looks at the identity source counts the real unread arrival as undecoded (unread 0, undecoded 1)",
                    caught: bridgeControlCaught(bad, "unreadIdentityArrivals is 0 after an arrival no read gave an ID for"), reason: bad.reason)

    good = conservativeBusyOutcome(word: 1, expected: .capture, keepsOutput: true)
    check("a card busy in capture whose output side is KEPT is still busy: arrival busy true, in Listing.busy, DeviceCapabilities.busy == .capture, word 1", good.ok, detail: good.reason)
    good = conservativeBusyOutcome(word: 3, expected: .both, keepsOutput: false)
    check("a card busy in both directions is busy: arrival busy true, in Listing.busy", good.ok, detail: good.reason)
    bad = conservativeBusyOutcome(word: 1, expected: .capture, keepsOutput: true, wrong: true)
    negativeControl("a busy flag that follows the kept side (round 19): the arrival of the capture-busy card says busy false",
                    caught: bridgeControlCaught(bad, "the arrival says busy false for a card another process uses"), reason: bad.reason)
    negativeControl("the same rule leaves the capture-busy card out of Listing.busy",
                    caught: bridgeControlCaught(bad, "the card another process uses is missing"), reason: bad.reason)

    for (duplex, name) in [(Int32(1), "half"), (Int32(2), "simplex"), (Int32(3), "inactive"), (Int32(-1), "unreadable")] {
        good = duplexOutcome(duplex: duplex, word: 1)
        check("a \(name)-duplex card busy in capture keeps no output side (the output interface is not queried), and is busy", good.ok, detail: good.reason)
    }
    good = duplexOutcome(duplex: 1, word: 2)
    check("a half-duplex card busy in playback keeps no input side", good.ok, detail: good.reason)
    good = duplexOutcome(duplex: 0, word: 1)
    check("a full-duplex card busy in capture keeps its output side (queried once)", good.ok, detail: good.reason)
    good = duplexOutcome(duplex: 0, word: 2)
    check("a full-duplex card busy in playback keeps its input side (queried once)", good.ok, detail: good.reason)
    bad = duplexOutcome(duplex: 1, word: 1, mutation: 2048)  // DLK_SNAPSHOT_MUTATION_IGNORES_DUPLEX
    negativeControl("a snapshot that keeps the free direction whatever the duplex says (round 19): the half-duplex card's output interface is queried",
                    caught: bridgeControlCaught(bad, "QueryInterface(IDeckLinkOutput) was called 1 times on a half-duplex"), reason: bad.reason)

    for word in Int32(4)...7 {
        good = serialBitOutcome(word: word)
        check("busy word \(word) (serial-port bit \(word & 3 == 0 ? "alone" : "with video bits")): the state and the kept sides follow bits 0 and 1 only, the raw word is kept", good.ok, detail: good.reason)
    }
    bad = serialBitOutcome(word: 4, mutation: 4096)  // DLK_SNAPSHOT_MUTATION_SERIAL_BIT_IS_VIDEO
    negativeControl("a bridge that reads the serial-port bit as video busyness (round 19): word 4 reads the card as busy and leaves its profiles unread",
                    caught: bridgeControlCaught(bad, "the serial-port bit made the card busy"), reason: bad.reason)
    bad = serialBitOutcome(word: 6, wrongSwift: true)
    negativeControl("a Swift busy state that reads the whole word (round 19): word 6 is unknown, not playback",
                    caught: bridgeControlCaught(bad, "busy state is unknown, expected playback"), reason: bad.reason)
    bad = serialBitOutcome(word: 4, wrongSwift: true)
    negativeControl("a Swift busy state that reads the whole word (round 19): word 4 is unknown, not free",
                    caught: bridgeControlCaught(bad, "busy state is unknown, expected free"), reason: bad.reason)
}
