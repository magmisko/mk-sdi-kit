import Foundation
import DeckLinkKitCore

/// The Blackmagic devices of this Mac as the kit sees them (T12): the list as `DeviceCapabilities`, opening one for output, and
/// hot-plug by PersistentID.
///
/// THREADING: `devices()`, `openOutput` and `startMonitoring` / `stopMonitoring` are called from the owner thread. The two
/// monitoring handlers are called ON A DRIVER THREAD; they are `@Sendable` so that a closure written in MainActor code is not
/// MainActor-isolated (the T06c trap). They should only hand the event to the owner's queue. `stopMonitoring()` (and `deinit`)
/// return only after no handler is running.
public final class RealDeckLinkHost: @unchecked Sendable {
    public typealias ArrivalHandler = @Sendable (_ persistentID: Int64, _ capabilities: DeviceCapabilities?) -> Void
    /// `busy` is true when the arrival snapshot skipped the device because another process uses it: `capabilities` then holds
    /// identity only and must not replace better cached capabilities (T38).
    public typealias BusyAwareArrivalHandler = @Sendable (_ persistentID: Int64, _ capabilities: DeviceCapabilities?, _ busy: Bool) -> Void
    public typealias RemovalHandler = @Sendable (_ persistentID: Int64) -> Void

    struct Handlers {
        var arrived: BusyAwareArrivalHandler
        var removed: RemovalHandler
        /// Set by `startMonitoring(onArrivedDetailed:onRemoved:)`; then it is called instead of `arrived`.
        var detailed: DetailedArrivalHandler? = nil
    }

    private let lock = NSLock()
    private var handlers: Handlers?
    private var monitoring = false

    public init() {}

    deinit { stopMonitoring() }

    /// True when the DeckLink runtime (Desktop Video) loads. Opens no device.
    public var runtimeAvailable: Bool { DLKEngineDeckLinkRuntimeAvailable() == 1 }

    /// Every attached device that the capability model can read, both sides, in PersistentID order. Read-only; empty without the
    /// runtime. The daemon does NOT use this (T38): it calls `outputRefresh`.
    ///
    /// LIMIT (v0.2.0): an empty list means "none", "no runtime", "the device list could not be read to the end" or "the document could
    /// not be decoded"; and a device whose entry the capability model cannot decode (for instance an unreadable PersistentID) is
    /// left out silently. An app that must tell these apart calls `devicesResult()`.
    public func devices() -> [DeviceCapabilities] {
        guard let data = DeckLinkSnapshotParsing.take(RealDeckLinkHost.fullSnapshot()) else { return [] }
        return DeckLinkSnapshotParsing.capabilities(fromJSON: data)
    }

    /// The full snapshot (both sides of every device) that `devices()` takes. Not the daemon's refresh (T38); a check replaces it
    /// with a recorder.
    nonisolated(unsafe) public static var fullSnapshot: () -> UnsafeMutablePointer<CChar>? = { DLKEngineDeviceSnapshotJSON() }

    /// The snapshot call that `outputRefresh` makes. Always the engine's scoped snapshot; a check replaces it with a recorder (it
    /// never reaches a device).
    nonisolated(unsafe) public static var scopedSnapshot: (UnsafePointer<DLKDeviceSnapshotOptions>) -> UnsafeMutablePointer<CChar>? = {
        DLKEngineDeviceSnapshotJSONWithOptions($0)
    }

    /// The full snapshot with its status (`DLK_SNAPSHOT_*`): what `devicesResult()` takes. A check replaces it.
    nonisolated(unsafe) public static var fullSnapshotChecked: (UnsafeMutablePointer<Int32>) -> UnsafeMutablePointer<CChar>? = {
        DLKEngineDeviceSnapshotJSONWithStatus(nil, $0)
    }

    /// The scoped snapshot with its status: what `outputRefreshResult` takes. A check replaces it with a recorder.
    nonisolated(unsafe) public static var scopedSnapshotChecked: (UnsafePointer<DLKDeviceSnapshotOptions>, UnsafeMutablePointer<Int32>)
        -> UnsafeMutablePointer<CChar>? = { DLKEngineDeviceSnapshotJSONWithStatus($0, $1) }

    /// NEGATIVE CONTROL for the checks only: true decodes every arrival document twice, as the trampoline did before round 8.
    nonisolated(unsafe) public static var wrongDecodesArrivalTwice = false

    /// NEGATIVE CONTROL for the checks only: true reproduces the old refresh (the full snapshot of every device, both sides).
    nonisolated(unsafe) public static var wrongRefreshesWithFullSnapshot = false

    /// The options of the daemon's refresh (T38): output side only, optionally skipping busy devices, for these PersistentIDs
    /// (empty = all).
    public static func refreshOptions(persistentIDs: Set<Int64>, skipBusy: Bool) -> (outputOnly: Bool, skipBusy: Bool, ids: [Int64]) {
        (true, skipBusy, persistentIDs.sorted())
    }

    /// The daemon's device refresh (T38): the output side only; with `skipBusy` a device that another process uses is reported with
    /// identity only and listed in `busy`. Read-only; empty without the runtime. Never the engine thread.
    ///
    /// LIMIT (v0.2.0): an empty answer also stands for "the device list could not be read to the end" and "the document could not be
    /// decoded", and a device whose entry cannot be decoded (an unreadable PersistentID) is left out silently. An app that must not
    /// take any of these for "the card is gone" calls `outputRefreshResult`.
    public func outputRefresh(persistentIDs: Set<Int64> = [], skipBusy: Bool = true) -> (devices: [DeviceCapabilities], busy: Set<Int64>) {
        if RealDeckLinkHost.wrongRefreshesWithFullSnapshot {
            return (devices(), [])
        }
        let scope = RealDeckLinkHost.refreshOptions(persistentIDs: persistentIDs, skipBusy: skipBusy)
        let raw: UnsafeMutablePointer<CChar>? = scope.ids.withUnsafeBufferPointer { ids in
            var options = DLKDeviceSnapshotOptions(outputOnly: scope.outputOnly ? 1 : 0, skipBusy: scope.skipBusy ? 1 : 0,
                                                      persistentIDs: ids.baseAddress, persistentIDCount: Int32(ids.count))
            return RealDeckLinkHost.scopedSnapshot(&options)
        }
        guard let data = DeckLinkSnapshotParsing.take(raw), let snapshot = try? DeviceSnapshot.decode(data) else {
            return ([], [])
        }
        var devices: [DeviceCapabilities] = []
        var busy = Set<Int64>()
        for device in snapshot.devices {
            guard let capabilities = try? DeviceCapabilities(device) else { continue }
            devices.append(capabilities)
            if skipBusy, RealDeckLinkHost.isSkippedAsBusy(device) { busy.insert(capabilities.ref.persistentID) }
        }
        return (devices, busy)
    }

    /// What a snapshot call that can fail answers (v0.2.0, K3). `devices` are the entries the capability model could decode;
    /// `undecodable` are the entries it could not (most often a device whose PersistentID read failed: `identity.persistentID.ok`
    /// is false). An undecodable entry is a device that EXISTS: an app must not read its absence from `devices` as "gone".
    public struct Listing: Sendable {
        public var devices: [DeviceCapabilities]
        /// The PersistentIDs of `devices` that another process uses and the snapshot skipped (only with `skipBusy`). v0.2.0 (K15): also a
        /// device whose busy probe FAILED (not known to be free); `DeviceCapabilities.busy == .unknown` tells it from a really busy one.
        /// A device busy in one direction only keeps the other direction's capabilities (K14) and is STILL in `busy` (round 20: the
        /// released meaning, "another process uses this card"): read `DeviceCapabilities.busy` for the direction.
        public var busy: Set<Int64>
        public var undecodable: [DeviceSnapshot.Device]

        /// Round 9: public, so an app's own factory can build the successful answer of its own enumeration.
        public init(devices: [DeviceCapabilities] = [], busy: Set<Int64> = [], undecodable: [DeviceSnapshot.Device] = []) {
            self.devices = devices
            self.busy = busy
            self.undecodable = undecodable
        }
    }

    /// As `devices()`, but a failure is an error and not an empty list: `isDeviceGone` (`MKDL_E_NO_RUNTIME`), `isEnumerationFailed`
    /// (the device list could not be read to the end: some device may be missing from it, so say nothing about any device), or an
    /// error of the document itself. Entries that cannot be decoded are returned in `undecodable`, not dropped. Never the engine thread.
    public func devicesResult() -> Result<Listing, DeckLinkError> {
        var status: Int32 = 0
        let raw = RealDeckLinkHost.fullSnapshotChecked(&status)
        return RealDeckLinkHost.listing(raw: raw, status: status, skipBusy: false)
    }

    /// As `outputRefresh`, but a failure is an error and not an empty answer, and an entry the capability model cannot decode is
    /// returned in `undecodable` (a PersistentID filter keeps a device whose ID could not be read). Same scope rules as `outputRefresh`.
    public func outputRefreshResult(persistentIDs: Set<Int64> = [], skipBusy: Bool = true) -> Result<Listing, DeckLinkError> {
        let scope = RealDeckLinkHost.refreshOptions(persistentIDs: persistentIDs, skipBusy: skipBusy)
        var status: Int32 = 0
        let raw: UnsafeMutablePointer<CChar>? = scope.ids.withUnsafeBufferPointer { ids in
            var options = DLKDeviceSnapshotOptions(outputOnly: scope.outputOnly ? 1 : 0, skipBusy: scope.skipBusy ? 1 : 0,
                                                      persistentIDs: ids.baseAddress, persistentIDCount: Int32(ids.count))
            return RealDeckLinkHost.scopedSnapshotChecked(&options, &status)
        }
        return RealDeckLinkHost.listing(raw: raw, status: status, skipBusy: skipBusy)
    }

    static func listing(raw: UnsafeMutablePointer<CChar>?, status: Int32, skipBusy: Bool) -> Result<Listing, DeckLinkError> {
        let call = "DeviceSnapshot"
        guard let data = DeckLinkSnapshotParsing.take(raw) else {
            if status == DeckLinkHRMapping.hr(DLK_SNAPSHOT_NO_RUNTIME) {
                return .failure(DeckLinkError(hresult: status, call: call, note: "the DeckLink runtime is not installed"))
            }
            if status == DeckLinkHRMapping.hr(DLK_SNAPSHOT_ENUMERATION_FAILED) {
                return .failure(DeckLinkError(hresult: status, call: call, note: "the device list could not be read to the end"))
            }
            return .failure(DeckLinkError(hresult: DeckLinkHRMapping.hr(MKDL_E_NO_MEMORY), call: call, note: "no snapshot was produced"))
        }
        guard let snapshot = try? DeviceSnapshot.decode(data) else {
            return .failure(DeckLinkError(hresult: Int32(bitPattern: 0x8000_4005), call: call, note: "the snapshot could not be decoded"))
        }
        var listing = Listing(devices: [], busy: [], undecodable: [])
        for device in snapshot.devices {
            guard let capabilities = try? DeviceCapabilities(device) else {
                listing.undecodable.append(device)
                continue
            }
            listing.devices.append(capabilities)
            if skipBusy, isSkippedAsBusy(device) { listing.busy.insert(capabilities.ref.persistentID) }
        }
        return .success(listing)
    }

    /// NEGATIVE CONTROL for the checks only: true reproduces the round 19 rule, where a card whose output side was kept (busy in capture
    /// only) was not reported as busy.
    nonisolated(unsafe) public static var wrongBusyFollowsKeptSide = false

    /// True when another process uses the card: the whole-card meaning of the released `busy` flag and `Listing.busy`. Round 20: any
    /// busy state but `.free` (capture, playback, both, unknown), whatever side the snapshot kept; the directional availability is
    /// `DeviceCapabilities.busy` and the sides that are present. Without a busy probe in the document: a non-zero status busy word and
    /// no output side, as before v0.2.0.
    static func isSkippedAsBusy(_ device: DeviceSnapshot.Device) -> Bool {
        // v0.2.0 (K15): a failed busy probe (`.unknown`) is skipped like a busy device: it is not known to be free.
        if let state = device.busyState { return state != .free && (!wrongBusyFollowsKeptSide || !device.hasOutput) }
        return (device.status.value?["bmdDeckLinkStatusBusy"]?.value?.intValue ?? 0) != 0 && !device.hasOutput
    }

    /// The one-device snapshot of an arrival: its capabilities (identity only when skipped as busy) and whether it was skipped.
    public static func parseArrival(_ data: Data) -> (capabilities: DeviceCapabilities?, busy: Bool) {
        guard let snapshot = try? DeviceSnapshot.decode(data), let device = snapshot.devices.first else { return (nil, false) }
        return (try? DeviceCapabilities(device), isSkippedAsBusy(device))
    }

    /// The one-device snapshot of an arrival decoded ONCE (round 8): capabilities, busy flag and identity source. The driver-thread
    /// trampoline calls this under the hub's lock, so the document is not decoded twice there.
    public static func parseArrivalDocument(_ data: Data) -> (capabilities: DeviceCapabilities?, busy: Bool, identitySource: ArrivalIdentitySource?) {
        guard let snapshot = try? DeviceSnapshot.decode(data), let device = snapshot.devices.first else { return (nil, false, nil) }
        return (try? DeviceCapabilities(device), isSkippedAsBusy(device), device.arrivalIdentitySource)
    }

    /// Where the PersistentID of an arrival came from (K5, K11): the arrival snapshot's `identitySource`, nil when the document is
    /// missing or has none.
    public static func parseArrivalIdentitySource(_ data: Data) -> ArrivalIdentitySource? {
        (try? DeviceSnapshot.decode(data))?.devices.first?.arrivalIdentitySource
    }

    /// One arrival with everything the bridge reported (v0.2.0). `persistentID` is the ONE identity of this arrival: the same value
    /// the one-device snapshot carries. The removal reports its own read of the device, else 0, so it can differ. `identitySource` says where it was read:
    /// `.snapshot` (the snapshot's own read), `.callback` (the snapshot's read failed, the arrival callback's worked) or `.none`
    /// (`.noIdentity`: neither read worked, `persistentID` is 0, do not key anything by it). nil when the bridge sent no snapshot.
    public struct Arrival: Sendable {
        public var persistentID: Int64
        public var capabilities: DeviceCapabilities?
        public var busy: Bool
        public var identitySource: ArrivalIdentitySource?
    }
    public typealias DetailedArrivalHandler = @Sendable (Arrival) -> Void

    /// Starts hot-plug notifications. The arrival handler is also called once for each device that is already attached. That replay runs
    /// synchronously on the CALLING thread, inside this call, not on a driver thread; arrivals after it, and removals, come on a driver
    /// thread. A handler must therefore only hand the event to the owner's queue (as `DeviceWatcher` does) and never block. A device that
    /// arrives while the host is being registered can be delivered twice: treat a repeated arrival of a PersistentID as an update
    /// (`DeviceWatcher` upserts). The replay reads a snapshot of every attached device (a slow card makes it longer) and holds the
    /// hub's lock, which also delays a removal for an open output: call it from the owner thread, never from the thread that schedules
    /// frames.
    public func startMonitoring(onArrived: @escaping ArrivalHandler, onRemoved: @escaping RemovalHandler) -> DeckLinkResult {
        startMonitoring(onArrivedBusyAware: { id, capabilities, _ in onArrived(id, capabilities) }, onRemoved: onRemoved)
    }

    /// As `startMonitoring(onArrived:onRemoved:)`, and the arrival says whether the device was skipped as busy (T38).
    public func startMonitoring(onArrivedBusyAware: @escaping BusyAwareArrivalHandler, onRemoved: @escaping RemovalHandler) -> DeckLinkResult {
        startMonitoring(handlers: Handlers(arrived: onArrivedBusyAware, removed: onRemoved))
    }

    /// As `startMonitoring(onArrivedBusyAware:onRemoved:)`, and every arrival also says where its PersistentID was read
    /// (`Arrival.identitySource`, v0.2.0). Same threading rules.
    public func startMonitoring(onArrivedDetailed: @escaping DetailedArrivalHandler, onRemoved: @escaping RemovalHandler) -> DeckLinkResult {
        startMonitoring(handlers: Handlers(arrived: { _, _, _ in }, removed: onRemoved, detailed: onArrivedDetailed))
    }

    private func startMonitoring(handlers newHandlers: Handlers) -> DeckLinkResult {
        lock.lock()
        handlers = newHandlers
        let wasMonitoring = monitoring
        monitoring = true
        lock.unlock()
        if wasMonitoring { return .ok }
        var table = mkdl_discovery_callbacks(context: Unmanaged.passUnretained(self).toOpaque(),
                                             arrived: dlkDeckLinkArrived, removed: dlkDeckLinkRemoved)
        let status = mkdl_discovery_start(&table)
        if status != 0 {
            lock.lock()
            monitoring = false
            handlers = nil
            lock.unlock()
        }
        return DeckLinkHRMapping.result(hr: status)
    }

    public func stopMonitoring() {
        lock.lock()
        let was = monitoring
        monitoring = false
        lock.unlock()
        if was { mkdl_discovery_stop() }
        lock.lock()
        handlers = nil
        lock.unlock()
    }

    fileprivate func currentHandlers() -> Handlers? {
        lock.lock()
        defer { lock.unlock() }
        return handlers
    }
}

// Driver-thread trampolines of the host: top-level `nonisolated` functions (see RealDeckLinkDevice).

nonisolated func dlkDeckLinkArrived(_ context: UnsafeMutableRawPointer?, _ persistentID: Int64, _ json: UnsafePointer<CChar>?) {
    guard let context else { return }
    let host = Unmanaged<RealDeckLinkHost>.fromOpaque(context).takeUnretainedValue()
    var parsed: (capabilities: DeviceCapabilities?, busy: Bool) = (nil, false)
    var source: ArrivalIdentitySource?
    if let json {
        let data = Data(bytes: json, count: strlen(json))
        let document = RealDeckLinkHost.parseArrivalDocument(data)
        parsed = (document.capabilities, document.busy)
        source = document.identitySource
        // NEGATIVE CONTROL for the checks only: the old trampoline decoded the same document again for the identity source.
        if RealDeckLinkHost.wrongDecodesArrivalTwice { _ = RealDeckLinkHost.parseArrivalIdentitySource(data) }
    }
    guard let handlers = host.currentHandlers() else { return }
    if let detailed = handlers.detailed {
        detailed(RealDeckLinkHost.Arrival(persistentID: persistentID, capabilities: parsed.capabilities, busy: parsed.busy,
                                          identitySource: source))
    } else {
        handlers.arrived(persistentID, parsed.capabilities, parsed.busy)
    }
}

nonisolated func dlkDeckLinkRemoved(_ context: UnsafeMutableRawPointer?, _ persistentID: Int64) {
    guard let context else { return }
    Unmanaged<RealDeckLinkHost>.fromOpaque(context).takeUnretainedValue().currentHandlers()?.removed(persistentID)
}
