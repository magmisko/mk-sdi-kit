import Foundation

// Devices: the list, arrival and removal by persistent ID, the ID-0 fallback, and the driver health check.

/// The hot-plug source behind `DeviceWatcher`: the real one is the DeckLink discovery, the fake one is in DeckLinkKitTesting.
public protocol DiscoveryBackend: AnyObject {
    /// The arrival handler is also called once for each device that is already attached. `busy` is true when the arrival snapshot
    /// skipped the device because another process uses it (identity only). Both handlers run on a driver thread.
    func start(onArrived: @escaping @Sendable (_ persistentID: Int64, _ capabilities: DeviceCapabilities?, _ busy: Bool) -> Void,
               onRemoved: @escaping @Sendable (_ persistentID: Int64) -> Void) -> DeckLinkResult
    /// As `start(onArrived:onRemoved:)`, and every arrival also says where its PersistentID was read (nil: the backend does not know).
    /// The watcher calls this one. The default forwards to `start(onArrived:onRemoved:)` with no source, so an existing backend keeps working.
    func start(onArrivedDetailed: @escaping @Sendable (_ persistentID: Int64, _ capabilities: DeviceCapabilities?, _ busy: Bool,
                                                       _ identitySource: ArrivalIdentitySource?) -> Void,
               onRemoved: @escaping @Sendable (_ persistentID: Int64) -> Void) -> DeckLinkResult
    func stop()
}

extension DiscoveryBackend {
    public func start(onArrivedDetailed: @escaping @Sendable (Int64, DeviceCapabilities?, Bool, ArrivalIdentitySource?) -> Void,
                      onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult {
        start(onArrived: { id, capabilities, busy in onArrivedDetailed(id, capabilities, busy, nil) }, onRemoved: onRemoved)
    }
}

/// What the discovery reported for one arrival (`DeviceWatcher.onArrivalEvent`).
public struct DeviceArrival: Sendable {
    /// The device as listed after this arrival.
    public var info: DeviceInfo
    /// True when the arrival snapshot skipped the device because another process uses it (identity only).
    public var busy: Bool
    /// The arrival's stamp. Inside the handlers `DeviceWatcher.arrivalStamp` equals it (the arrival is already applied to the list).
    public var stamp: UInt64
    public init(info: DeviceInfo, busy: Bool, stamp: UInt64) { self.info = info; self.busy = busy; self.stamp = stamp }
}

public final class RealDiscovery: DiscoveryBackend, @unchecked Sendable {
    private let host = RealDeckLinkHost()
    public init() {}
    public func start(onArrived: @escaping @Sendable (Int64, DeviceCapabilities?, Bool) -> Void,
                      onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult {
        host.startMonitoring(onArrivedBusyAware: onArrived, onRemoved: onRemoved)
    }
    public func start(onArrivedDetailed: @escaping @Sendable (Int64, DeviceCapabilities?, Bool, ArrivalIdentitySource?) -> Void,
                      onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult {
        host.startMonitoring(onArrivedDetailed: { onArrivedDetailed($0.persistentID, $0.capabilities, $0.busy, $0.identitySource) },
                             onRemoved: onRemoved)
    }
    public func stop() { host.stopMonitoring() }
}

/// One per process. Arrivals and removals are delivered on `queue`; `devices` is readable from any thread.
///
/// Delivery fence: the callbacks do not run directly on `queue` but on a private serial queue that targets it, so they run one at a time
/// and in the order they were queued even when `queue` is concurrent. `queue.sync {}` therefore does NOT wait for them: use
/// nothing public (the checks use a package-only fence). Work the app submits to `queue` itself is not ordered against the callbacks.
///
/// Identity (one rule, no cross-key matching): a card is its persistent ID when that is not 0, else its model and display name, both
/// compared byte-literally (UTF-16 code units, no Unicode equivalence). `device(_:)`, `deviceGone`, `isReportedGone` and the stored
/// state all use that one key.
/// Trimmed paths (round 11): an ID-0 arrival whose display name was not read has no safe identity (the model name that stands in for it
/// can equal another card's real name): it is neither listed nor announced, only counted (`unidentifiedArrivals`). An ID-0 removal
/// event never removes any card, whatever is listed (it cannot be attributed): it is counted in `unmatchedRemovals`. A card that reads
/// ID 0 on removal leaves the list only through `deviceGone` or a removal event with its real ID.
/// Round 19 (K13): an arrival whose PersistentID NO read gave (`ArrivalIdentitySource.noIdentity`; the snapshot then carries 0) is
/// neither listed nor announced nor stamped: it is counted (`unreadIdentityArrivals`). An ID that was READ as 0 keeps the rule above.
/// A backend that does not report the source (nil) keeps the old behaviour.
/// Known limit: a card announced once with ID 0 and once with ID 101 is TWO cards to the watcher (both are listed).
public final class DeviceWatcher: @unchecked Sendable {
    public enum Mutation: Sendable { case none
        /// Round 10: no longer used by the watcher (an ID-0 removal never falls back to "the one device there is"). Still read by
        /// `resolveRemoval`, which keeps its released behaviour.
        case ignoresFallback
        case ignoresDeviceGone, resurrectsQueuedArrival
        /// Round 10: no-op (the pending-removal set no longer exists).
        case ignoresGonePending
        /// Review 3 (D1): `deviceGone` records its cutoff only for a device already listed (v0.2.0 before review 3).
        case forgetsGoneOfUnlistedDevice
        /// Review 3 (D2): `deviceGone` enqueues `onRemoval` after it released the lock (v0.2.0 before review 3).
        case enqueuesRemovalAfterUnlock
        /// Round 10: no-op (the pending-removal set no longer exists).
        case consumesLowestPending
        /// Review 3 (D3): the state is keyed by the persistent ID alone, so all ID-0 devices share one key.
        case sharesZeroIdentity
        /// Review 4 (W1): a repeated `deviceGone` for a device that was reported gone and has not arrived again moves its cutoff to the
        /// current stamp, which discards the genuine replug queued in between (v0.2.0 before review 4).
        case advancesCutoffOnDuplicateGone
        /// Round 10: no-op (the pending-removal set no longer exists).
        case forgetsPendingOfUnlistedDevice
        /// Review 4 (W3): the callbacks run directly on the supplied queue, not on a private serial queue that targets it.
        case deliversOnSuppliedQueue
        /// Review 5 (W6), round 10 form: a removal event clears the cutoff of the card it names (all cutoffs for an ID-0 event), so the
        /// next repeated `deviceGone` looks new and moves the cutoff over a queued replug.
        case movesCutoffAfterConsumedRemoval
        /// Round 7 (K10): `deviceGone(_:observedBefore:)` cuts at the current stamp, not at the app's stamp, so an arrival stamped after the
        /// app's lookup began is dropped.
        case cutoffIsNow
        /// Round 7 (K10): `deviceGone(_:observedBefore:)` removes a device whose latest arrival is stamped after the app's stamp.
        case ignoresStaleness
        /// Round 10: no-op (the staleness test reads the stamped arrival, which includes queued ones, by construction).
        case staleIgnoresQueuedArrival
        /// Round 7 (K10): `deviceGone(_:observedBefore:)` answers true even when it queued no `onRemoval`.
        case goneAlwaysTrue
        /// Round 7 (K4): `onArrivalEvent` always reports `busy == false`.
        case eventDropsBusy
        /// Round 7 (K10): `onArrivalEvent` carries a stamp that is not the one `arrivalStamp` shows.
        case eventWrongStamp
        /// Round 8 (K10): `onArrivalEvent` carries the watcher's CURRENT stamp read at delivery, not the arrival's own stamp.
        case eventStampIsCurrent
        /// Round 8: a repeated `deviceGone(_:observedBefore:)` for an unlisted device keeps the first cutoff although the app's newer
        /// observation is later, so a replug stamped in between is delivered and lists the card again.
        case keepsFirstCutoffOnNewerObservation
        /// Round 10: no-op (no second key exists).
        case fallbackKeyNotRecorded
        /// Round 8: no-op since round 11 (an undecodable arrival is never stamped; `stampsUndecodedArrival` restores the old stamping).
        case dropsUndecodableArrival
        /// Round 8: the handler properties are read and written without a lock.
        case unsyncedHandlers
        /// Round 9 (finding 2): a handler setter lets the displaced closure die under `handlerLock`; its captured objects' `deinit`
        /// may set another handler on the same thread and wait for the non-recursive lock for ever.
        case releasesHandlerUnderLock
        /// Round 10: no-op (the pending-removal set no longer exists).
        case noPendingOnNewerObservation
        /// Round 10: no-op (no second key exists).
        case arrivalConsultsOwnKeyOnly
        /// Round 10: no-op (no name map exists).
        case fallbackLookupSkipsNameMap
        /// Round 10: no-op (an undecodable ID-0 announcement carries no identity and is not attributed to any card).
        case undecodedZeroUnconsulted
        /// Round 10: an ID-0 removal event removes the one listed card there is (`resolveRemoval`), also a card with a real ID.
        case zeroRemovalFallsBackToOnlyDevice
        /// Round 10: an ID-0 removal event removes the first listed ID-0 card although several are listed.
        case zeroRemovalPicksFirstZeroCard
        /// Round 10: an ID-0 removal event is swallowed (nothing removed, NOT counted) while the app has reported an absent card gone, the
        /// "pending entry" of the old design (review 9 findings 4 and 5).
        case swallowsZeroRemovalAfterAbsentReport
        /// Round 11 (finding 5): an ID-0 removal event removes the one listed ID-0 card (round 10), although it cannot be attributed.
        case zeroRemovalRemovesOnlyZeroCard
        /// Round 11 (finding 1): an ID-0 arrival whose display name was not read is listed and announced under the model name.
        case listsUnidentifiedArrival
        /// Round 11 (finding 6a): `device(_:)` with an ID-0 request also matches a card that has a real ID (name match across IDs).
        case lookupMatchesNameAcrossIDs
        /// Round 11 (finding 9 family): `device(_:)` compares model and name by Unicode canonical equivalence, not byte-literally.
        case lookupComparesCanonically
        /// Round 11 (finding 9 family): the state key compares model and name by Unicode canonical equivalence, not byte-literally.
        case keyComparesCanonically
        /// Round 12: no-op (the delivered watermark replaced the "undelivered" rule; `arrivalStampIsEnqueueCounter` restores the old hole).
        case ignoresUndeliveredStamp
        /// Round 11 (finding 6c): an undecodable arrival is stamped under its ID (it schedules no callback).
        case stampsUndecodedArrival
        /// Round 10: a removal event with a real ID for a card that is not listed is counted as unmatched also when the app reported it gone.
        case countsRemovalWithCutoff
        /// Round 10: a report by ID 0 + model and name also finds a listed card that has a real ID (the old cross-key match).
        case reportMatchesFallbackAcrossIDs
        /// Round 10: `isReportedGone` answers true for every card that is not listed (the guide's stop rule that ends too early).
        case reportedGoneIgnoresCutoff
        /// Round 10: `isReportedGone` ignores a newer arrival that is queued and answers true once a cutoff exists.
        case reportedGoneIgnoresNewerArrival
        /// Round 12 (finding 1): `arrivalStamp` is the enqueue counter (the round 7 to 11 rule), so it can be ahead of the list and a
        /// report taken from it removes a card whose arrival was delivered after the lookup.
        case arrivalStampIsEnqueueCounter
        /// Round 12 (finding 1): the delivered watermark does not advance for an arrival the cutoff drops.
        case watermarkSkipsDroppedArrival
        /// Round 19 (K13): an arrival whose PersistentID no read gave is listed and announced under ID 0 (model and name), as before.
        case listsUnreadIdentityAsZero
        /// Round 20 (K13): an arrival whose capabilities do not decode is counted as undecoded before its identity source is looked at.
        case checksDecodeBeforeIdentity
        /// Round 21 (review 20): a busy arrival of a listed card leaves its cached busy state and word as they were.
        case busyArrivalKeepsStaleState
    }
    /// Checks only: runs inside a handler property's setter, after the lock is taken and before the new value is stored.
    package nonisolated(unsafe) static var handlerWriteBarrier: (() -> Void)?
    /// Checks only: runs inside `deviceGone`, after the state change and before `onRemoval` is queued. The check holds a replug there.
    /// It runs under the watcher's lock, which is not recursive: it must not call back into the watcher (`devices`, `device(_:)`,
    /// `deviceGone`, `start`, `stop`, `unmatchedRemovals`), or it deadlocks. Arrivals from other threads just wait for the lock.
    nonisolated(unsafe) public static var goneBarrier: (() -> Void)?
    /// NEGATIVE CONTROL for the checks only.
    nonisolated(unsafe) public static var mutation: Mutation = .none

    private let queue: DispatchQueue
    /// Private serial queue that targets the supplied one: the callbacks run on the supplied queue's threads, one at a time and in the
    /// order they were queued, whatever kind of queue the app supplied (a concurrent one would run them out of order).
    private let delivery: DispatchQueue
    private var deliveryQueue: DispatchQueue { DeviceWatcher.mutation == .deliversOnSuppliedQueue ? queue : delivery }
    private let discovery: DiscoveryBackend
    private let lock = NSLock()
    private var known: [DeviceInfo] = []
    private var started = false
    /// Removals that matched no listed card and that the app had not reported gone (no cutoff for them), and every ID-0 removal (it is
    /// never attributed to a card). A check reads it.
    public var unmatchedRemovals: Int { lock.lock(); defer { lock.unlock() }; return unmatchedCount }
    private var unmatchedCount = 0
    /// ID-0 arrivals whose display name was not read: not listed, not announced, not stamped (round 11).
    public var unidentifiedArrivals: Int { lock.lock(); defer { lock.unlock() }; return unidentifiedCount }
    private var unidentifiedCount = 0
    /// Arrivals whose capabilities did not decode: not listed, not announced, not stamped (round 11).
    public var undecodedArrivals: Int { lock.lock(); defer { lock.unlock() }; return undecodedCount }
    private var undecodedCount = 0
    /// Arrivals whose PersistentID no read gave (identity source "none"): not listed, not announced, not stamped (round 19, K13). The
    /// card is not in `devices`, so the app can look again (a later arrival, or a rescan of its own). An ID read as 0 is not counted here.
    public var unreadIdentityArrivals: Int { lock.lock(); defer { lock.unlock() }; return unreadIdentityCount }
    private var unreadIdentityCount = 0
    /// Checks only: how many removal events entered the removal path (counted first, whatever the outcome). Tells a swallowed event from
    /// one that was never delivered.
    package var removalEventsSeen: Int { lock.lock(); defer { lock.unlock() }; return removalEvents }
    private var removalEvents = 0
    /// Counts the discovery callbacks in the order the driver delivered them (stamped before the hop to `queue`). Internal: the app sees
    /// `delivered`.
    private var enqueued: UInt64 = 0
    /// The delivered watermark (`arrivalStamp`): the stamp of the latest arrival whose delivery step has run, also for an arrival the
    /// cutoff drops. Deliveries are serial in stamp order, so every arrival stamped at or below it is already reflected in `known`.
    private var delivered: UInt64 = 0
    /// Per card (`key`) the stamp of its latest STAMPED arrival, set when the arrival is queued (delivered or not, even one the cutoff
    /// will drop). Only an arrival that schedules a callback is stamped: an undecodable or unidentified one is not.
    private var lastStamp: [WatcherKey: UInt64] = [:]
    /// Per card the stamp at which the app said it is gone. An arrival stamped at or before it was already in flight then: it is the
    /// driver's late announcement of the old attachment, not a replug, and is dropped at delivery. Also kept for a card that is not
    /// listed yet (its first arrival can still be queued). Never cleared: a newer arrival is simply newer.
    private var cutoff: [WatcherKey: UInt64] = [:]
    /// The delivery callbacks. Own lock: the owner may replace them while the delivery queue reads them. Copied before a call; no lock
    /// is held while app code runs.
    private let handlerLock = NSLock()
    private var arrivalHandler: ((DeviceInfo) -> Void)?
    private var removalHandler: ((DeviceID) -> Void)?
    private var arrivalEventHandler: (@Sendable (DeviceArrival) -> Void)?

    private func readHandler<T>(_ read: () -> T) -> T {
        if DeviceWatcher.mutation == .unsyncedHandlers { return read() }
        handlerLock.lock(); defer { handlerLock.unlock() }
        return read()
    }
    /// Swaps the handler in under the lock and lets the displaced closure die AFTER the unlock: its captured objects may run a `deinit`
    /// that sets another handler (the lock is not recursive).
    private func writeHandler<T>(_ slot: ReferenceWritableKeyPath<DeviceWatcher, T>, _ new: T) {
        if DeviceWatcher.mutation == .unsyncedHandlers { DeviceWatcher.handlerWriteBarrier?(); self[keyPath: slot] = new; return }
        handlerLock.lock()
        DeviceWatcher.handlerWriteBarrier?()
        if DeviceWatcher.mutation == .releasesHandlerUnderLock {
            self[keyPath: slot] = new   // the old value dies here, under the lock
            handlerLock.unlock()
            return
        }
        let displaced = self[keyPath: slot]
        self[keyPath: slot] = new
        handlerLock.unlock()
        withExtendedLifetime(displaced) {}
    }

    /// Checks only (package access, not public API): blocks until every callback queued so far (`onArrival`, `onRemoval`) has returned.
    /// It runs on the target `queue`, so calling it from that queue (for example the main thread when `queue` is `.main`), from a
    /// callback, or while `queue` is suspended never returns. An app that needs a fence queues its own block after the callbacks
    /// instead, without waiting synchronously.
    package func waitForDelivery() { deliveryQueue.sync {} }

    /// Also called for a device that is already in `devices`: treat that as an update, not as proof of a replug. The driver sends its
    /// own first arrival for each attached device a few milliseconds after the discovery is installed, on its thread, and it can come
    /// after the app went on air. An arrival after `deviceGone` (or after a removal event) for that device can be its replug or the old
    /// attachment's late announcement: open the card before trusting it (see `deviceGone(_:observedBefore:)`).
    /// Runs on the private delivery queue (see the class note), one callback at a time, in the order the driver reported them.
    public var onArrival: ((DeviceInfo) -> Void)? {
        get { readHandler { arrivalHandler } }
        set { writeHandler(\.arrivalHandler, newValue) }
    }
    /// A removal event names a listed card by its persistent ID; an event with ID 0 names no card (it is counted, `unmatchedRemovals`).
    /// Also called once after `deviceGone`. Runs on the private delivery queue, like `onArrival`.
    public var onRemoval: ((DeviceID) -> Void)? {
        get { readHandler { removalHandler } }
        set { writeHandler(\.removalHandler, newValue) }
    }

    /// `queue` is the target of the private delivery queue; see the class note for the fence.
    public init(queue: DispatchQueue, discovery: DiscoveryBackend = RealDiscovery()) {
        self.queue = queue
        self.delivery = DispatchQueue(label: "DeckLinkKit.DeviceWatcher.delivery", target: queue)
        self.discovery = discovery
    }

    deinit { stop() }

    public var devices: [DeviceInfo] {
        lock.lock()
        defer { lock.unlock() }
        return known
    }

    /// The listed card with exactly this key (see the class note): a non-zero ID matches that ID only; an ID-0 request matches only
    /// ID-0 cards with the same model and display name (byte-literal). Never a card with a real ID.
    public func device(_ id: DeviceID) -> DeviceInfo? {
        DeviceWatcher.find(id, in: devices, acrossIDs: DeviceWatcher.mutation == .lookupMatchesNameAcrossIDs)
    }

    private static func literal(_ a: String, _ b: String) -> Bool {
        mutation == .lookupComparesCanonically ? a == b : a.utf16.elementsEqual(b.utf16)
    }

    /// `acrossIDs` is the old rule (a name match among all listed cards that is unique), kept for the negative controls.
    private static func find(_ id: DeviceID, in list: [DeviceInfo], acrossIDs: Bool = false) -> DeviceInfo? {
        if id.persistentID != 0 { return list.first { $0.id.persistentID == id.persistentID } }
        guard let fallback = id.fallback else { return nil }
        if acrossIDs {
            let matches = list.filter { $0.modelName == fallback.modelName && $0.displayName == fallback.displayName }
            return matches.count == 1 ? matches[0] : nil
        }
        return list.first { $0.id.persistentID == 0 && literal($0.modelName, fallback.modelName) && literal($0.displayName, fallback.displayName) }
    }

    /// Starts hot-plug notifications. Already attached devices arrive once each.
    @discardableResult
    public func start() -> DeckLinkResult {
        lock.lock()
        let already = started
        started = true
        lock.unlock()
        if already { return .ok }
        let result = discovery.start(
            onArrivedDetailed: { [weak self] persistentID, capabilities, busy, identitySource in
                guard let self else { return }
                // Round 20 (K13): the unread identity is checked BEFORE the decode guard. The bridge's arrival for a card no read gave an ID
                // for carries a failed PersistentID query, so its capabilities do not decode: it must still count as an unread identity.
                if identitySource == .noIdentity, DeviceWatcher.mutation != .listsUnreadIdentityAsZero,
                   DeviceWatcher.mutation != .checksDecodeBeforeIdentity {
                    self.countUnreadIdentity()
                    return
                }
                guard let capabilities else {
                    // Capabilities did not decode: nothing is listed or delivered, so nothing is stamped (a stamp would make an older
                    // report stale for a callback that never runs). Counted.
                    if DeviceWatcher.mutation == .stampsUndecodedArrival { self.stampUndecoded(persistentID) } else { self.countUndecoded() }
                    return
                }
                // No read gave the PersistentID (the snapshot carries 0): listing it under 0 would key a card no removal can name.
                if identitySource == .noIdentity, DeviceWatcher.mutation != .listsUnreadIdentityAsZero {   // reached only by the old order
                    self.countUnreadIdentity()
                    return
                }
                // An ID-0 card whose display name was not read has no safe identity: another ID-0 card can be named like the model.
                if capabilities.ref.persistentID == 0, !capabilities.displayNameRead, DeviceWatcher.mutation != .listsUnidentifiedArrival {
                    self.countUnidentified()
                    return
                }
                self.enqueueArrival(capabilities, busy: busy)
            },
            onRemoved: { [weak self] persistentID in
                guard let self else { return }
                self.deliveryQueue.async { self.removed(persistentID) }
            })
        if !result.isOK {
            lock.lock()
            started = false
            lock.unlock()
        }
        return result
    }

    /// The one identity the watcher keeps state under: the persistent ID, and for ID 0 the model and name (all ID-0 devices must not share
    /// one). Model and name are UTF-16 code units: no Unicode equivalence.
    fileprivate struct WatcherKey: Hashable {
        var persistentID: Int64
        var model: [UInt16]?
        var name: [UInt16]?
    }

    private static func key(_ id: DeviceID) -> WatcherKey {
        guard id.persistentID == 0, let fallback = id.fallback, mutation != .sharesZeroIdentity else {
            return WatcherKey(persistentID: id.persistentID, model: nil, name: nil)
        }
        func units(_ text: String) -> [UInt16] {
            Array((mutation == .keyComparesCanonically ? text.decomposedStringWithCanonicalMapping : text).utf16)
        }
        return WatcherKey(persistentID: 0, model: units(fallback.modelName), name: units(fallback.displayName))
    }

    private func countUndecoded() { lock.lock(); undecodedCount += 1; lock.unlock() }
    private func countUnreadIdentity() { lock.lock(); unreadIdentityCount += 1; lock.unlock() }
    private func countUnidentified() { lock.lock(); unidentifiedCount += 1; lock.unlock() }

    /// Stamps an arrival and queues it under one lock, so the queue order is the stamp order and `deviceGone` cannot slip in between.
    private func enqueueArrival(_ capabilities: DeviceCapabilities, busy: Bool) {
        lock.lock()
        enqueued += 1
        let stamped = enqueued
        lastStamp[DeviceWatcher.key(DeviceInfo(capabilities: capabilities).id)] = stamped
        deliveryQueue.async { self.arrived(capabilities, busy: busy, stamp: stamped) }
        lock.unlock()
    }

    /// Only for the mutation `stampsUndecodedArrival`.
    private func stampUndecoded(_ persistentID: Int64) {
        lock.lock()
        enqueued += 1
        lastStamp[DeviceWatcher.key(DeviceID(persistentID: persistentID))] = enqueued
        undecodedCount += 1
        lock.unlock()
    }

    /// The app says a device is gone: an open or re-open of it answered "no device" (`DeckLinkError.isNoDevice`; not `isDeviceGone`, which also takes NO_RUNTIME). Desktop Video 16.5
    /// sends NO removal for a Thunderbolt cable pull, not even to the raw SDK (measured on the UltraStudio Monitor 3G, 2026-11-22), so
    /// without this call a pulled device stays in `devices` until it is plugged in again. The device leaves `devices` at once and
    /// `onRemoval` runs once on `queue`; its next arrival (the replug) is an ordinary arrival. A second call, or a removal event that
    /// comes after all, changes nothing. An arrival that was already queued when this was called is the driver's late announcement of the
    /// old attachment: it is ignored (no listing, no `onArrival`). Callable from any thread.
    ///
    /// For a card that is not listed the call still records the cutoff (its first announcement can be queued). A repeat keeps the FIRST
    /// cutoff, so a replug queued between two reports survives.
    ///
    /// Known limit: a removal event for the PREVIOUS attachment that is delivered after the device has replugged carries the same
    /// ID as the replugged one and removes it (Desktop Video 16.5 sends no removal for a Thunderbolt pull, so this does not occur there).
    ///
    /// This form cuts at the enqueue counter (every arrival stamped so far, delivered or not). An app whose lookup can be overtaken by a
    /// replug uses `deviceGone(_:observedBefore:)`.
    public func deviceGone(_ id: DeviceID) { _ = gone(id, observedBefore: nil) }

    /// `observedBefore` nil: the cutoff is the enqueue counter (the old behaviour).
    private func gone(_ id: DeviceID, observedBefore: UInt64?) -> Bool {
        if DeviceWatcher.mutation == .ignoresDeviceGone { return false }
        lock.lock()
        let k = DeviceWatcher.key(id)
        // The app's stamp counts at most as the delivered watermark (a stamp above it names nothing the app could have seen).
        let watermark = DeviceWatcher.mutation == .arrivalStampIsEnqueueCounter ? enqueued : delivered
        let seen = DeviceWatcher.mutation == .cutoffIsNow ? enqueued : (observedBefore.map { min($0, watermark) } ?? enqueued)
        // An arrival stamped after the app's stamp, queued or delivered, means the card came back after the lookup began (or its
        // delivery is still pending, which the lookup cannot have seen): the report is about the old state. Nothing changes. The old
        // `deviceGone(_:)` cuts at the enqueue counter, so it is never stale.
        let latest = lastStamp[k] ?? 0
        if DeviceWatcher.mutation != .ignoresStaleness, latest > seen {
            lock.unlock()
            return DeviceWatcher.mutation == .goneAlwaysTrue
        }
        let match = DeviceWatcher.mutation == .reportMatchesFallbackAcrossIDs ? DeviceWatcher.find(id, in: known, acrossIDs: true)
                                                                              : known.first { DeviceWatcher.key($0.id) == k }
        if let match {
            known.removeAll { DeviceWatcher.key($0.id) == DeviceWatcher.key(match.id) }
            cutoff[k] = max(cutoff[k] ?? 0, seen)
        } else if DeviceWatcher.mutation != .forgetsGoneOfUnlistedDevice {
            if let first = cutoff[k] {
                if DeviceWatcher.mutation == .advancesCutoffOnDuplicateGone { cutoff[k] = enqueued }
                else if observedBefore != nil, DeviceWatcher.mutation != .keepsFirstCutoffOnNewerObservation { cutoff[k] = max(first, seen) }
            } else {
                cutoff[k] = seen
            }
        }
        if DeviceWatcher.mutation == .enqueuesRemovalAfterUnlock {
            lock.unlock()
            DeviceWatcher.goneBarrier?()
            if let match { deliveryQueue.async { self.onRemoval?(match.id) } }
            return match != nil || DeviceWatcher.mutation == .goneAlwaysTrue
        }
        // Queued before the lock is released: an arrival stamped after this call is queued after the removal.
        DeviceWatcher.goneBarrier?()
        if let match { deliveryQueue.async { self.onRemoval?(match.id) } }
        lock.unlock()
        return match != nil || DeviceWatcher.mutation == .goneAlwaysTrue
    }

    /// The DELIVERED watermark: the stamp of the latest arrival whose delivery has been applied to the list (0 before the first), also an
    /// arrival the cutoff dropped. Deliveries are serial in stamp order, so every arrival stamped at or below it is already reflected in
    /// `devices` and `device(_:)`; an arrival stamped but still queued is not counted. It is set before the app's handlers run, so inside
    /// `onArrival` and `onArrivalEvent` it equals the arrival's own stamp. An app that decides "the device is absent" from its own lookup
    /// (an open that answered "no device", a presence query) reads this BEFORE the lookup and passes it to
    /// `deviceGone(_:observedBefore:)` afterwards.
    public var arrivalStamp: UInt64 { lock.lock(); defer { lock.unlock() }; return DeviceWatcher.mutation == .arrivalStampIsEnqueueCounter ? enqueued : delivered }

    /// Like `deviceGone(_:)`, for a lookup that began when `arrivalStamp` was `observedBefore`: the cutoff is that stamp, never "now".
    /// An arrival stamped after it is NEVER dropped, whether it is still queued or already delivered. If the card's latest stamped
    /// arrival is newer than `observedBefore`, the card came back after the lookup began (or its arrival was queued and not yet listed
    /// when the lookup ran): the call is stale, changes nothing (also for a card that is not listed yet) and returns false. A stamp above
    /// `arrivalStamp` counts as `arrivalStamp`. An arrival that decoded to nothing, or whose ID-0 card has no read display name, is never
    /// stamped (it schedules no callback), so it never makes a call stale.
    /// Returns true exactly when it queued an `onRemoval` (a listed card, not stale); the removal is queued under the lock.
    /// Callable from any thread.
    ///
    /// The app's loop for "is this card still there?": read `s = arrivalStamp`, look the card up, and when the lookup finds it, stop.
    /// When the lookup says "no device", call this with `s`. Stop when it answers true or when `isReportedGone` answers true. Otherwise
    /// (false and not yet reported gone) a newer arrival of the card is stamped (it can be the driver's late announcement of the old
    /// attachment): ALWAYS schedule a retry after a short delay (e.g. 100 to 250 ms); an `onArrivalEvent` may only make it sooner,
    /// never replace it (the event can run before the app arms its wait). Each retry reads a fresh `arrivalStamp` and looks again.
    /// The retry repeats the SAME kind of lookup that said "no device": after a failed open, open again (hardware); `device(_:)` only
    /// shows what the watcher listed, and a late announcement lists a card that is already unplugged. A listed card is never proof of
    /// presence: an arrival that follows a confirmed loss can be the driver's late announcement of the old attachment (captured before
    /// the report). Open the card before using it; when that open answers `isNoDevice`, run the loop again with a fresh stamp.
    @discardableResult
    public func deviceGone(_ id: DeviceID, observedBefore: UInt64) -> Bool { gone(id, observedBefore: observedBefore) }

    /// True when the app's report for this card stands: the card is not listed, a cutoff exists for it, and no arrival of it was stamped
    /// after that cutoff (so none is queued or delivered that could list it again). False for a listed card, for a card never reported,
    /// and while a newer arrival is queued (stamped, delivered or not). The key is the same as everywhere: the ID, for ID 0 the model and
    /// name (byte-literal).
    public func isReportedGone(_ id: DeviceID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let k = DeviceWatcher.key(id)
        if known.contains(where: { DeviceWatcher.key($0.id) == k }) { return false }
        if DeviceWatcher.mutation == .reportedGoneIgnoresCutoff { return true }
        guard let cut = cutoff[k] else { return false }
        return DeviceWatcher.mutation == .reportedGoneIgnoresNewerArrival || (lastStamp[k] ?? 0) <= cut
    }

    /// Called right after `onArrival` for the same arrival, on the same delivery queue. It carries what the discovery reported: `busy` is
    /// true when the arrival snapshot skipped the device because another process uses it (identity only, `info` then holds no better
    /// capabilities), and `stamp` is the arrival's stamp (what `arrivalStamp` showed right after it was stamped). Both callbacks may be set.
    /// The closure type is `@Sendable`: it runs on a delivery thread, and a closure assigned from a `@MainActor` method must not inherit
    /// that isolation (Swift 6 would trap on the executor check).
    public var onArrivalEvent: (@Sendable (DeviceArrival) -> Void)? {
        get { readHandler { arrivalEventHandler } }
        set { writeHandler(\.arrivalEventHandler, newValue) }
    }

    public func stop() {
        lock.lock()
        let was = started
        started = false
        lock.unlock()
        if was { discovery.stop() }
    }

    private func arrived(_ capabilities: DeviceCapabilities, busy: Bool, stamp stamped: UInt64) {
        let info = DeviceInfo(capabilities: capabilities)
        lock.lock()
        let infoKey = DeviceWatcher.key(info.id)
        let dropped = DeviceWatcher.mutation != .resurrectsQueuedArrival && (cutoff[infoKey].map { stamped <= $0 } ?? false)
        // The watermark moves before any handler runs, also for an arrival the cutoff drops.
        if !(dropped && DeviceWatcher.mutation == .watermarkSkipsDroppedArrival) { delivered = max(delivered, stamped) }
        if dropped {
            lock.unlock()
            return
        }
        if let index = known.firstIndex(where: { DeviceWatcher.key($0.id) == infoKey }) {
            // A busy arrival holds identity only: it must not replace better capabilities. Round 21: its busy state and word do replace
            // the cached ones, so `device(id)` says what the latest arrival said (another process may have started or stopped).
            if !busy {
                known[index] = info
            } else if DeviceWatcher.mutation != .busyArrivalKeepsStaleState {
                // Round 22: both copied as they came, nil included (an app's backend may send no probe): a busy card is never left `.free`.
                known[index].capabilities.busy = info.capabilities.busy
                known[index].capabilities.busyWord = info.capabilities.busyWord
            }
        } else {
            known.append(info)
        }
        let current = self.enqueued
        lock.unlock()
        onArrival?(info)
        let eventStamp = DeviceWatcher.mutation == .eventWrongStamp ? stamped + 1 : (DeviceWatcher.mutation == .eventStampIsCurrent ? current : stamped)
        let event = DeviceArrival(info: info, busy: DeviceWatcher.mutation == .eventDropsBusy ? false : busy, stamp: eventStamp)
        onArrivalEvent?(event)
    }

    /// Which known device a removal means. By persistent ID; when the ID reads 0, by the one device whose own ID is 0, else by the one
    /// device there is. Nil when it cannot be told (two devices and no ID). Released API, unchanged; the watcher itself no longer uses
    /// the "one device there is" fallback (see `onRemoval`).
    public static func resolveRemoval(reportedID: Int64, known: [DeviceInfo]) -> DeviceInfo? {
        if reportedID != 0 { return known.first { $0.id.persistentID == reportedID } }
        if mutation == .ignoresFallback { return nil }
        let zero = known.filter { $0.id.persistentID == 0 }
        if zero.count == 1 { return zero[0] }
        if zero.isEmpty, known.count == 1 { return known[0] }
        return nil
    }

    /// A removal event: a real ID removes the listed card with it; ID 0 removes NOTHING (it cannot be attributed to a card) and is counted.
    /// A real-ID event for a card that is not listed is counted unless the app had reported that ID gone (a cutoff exists for it). No
    /// state but `known` changes.
    private func removed(_ reportedID: Int64) {
        lock.lock()
        removalEvents += 1
        let zero = known.filter { $0.id.persistentID == 0 }
        var match: DeviceInfo?
        switch DeviceWatcher.mutation {
        case .zeroRemovalFallsBackToOnlyDevice where reportedID == 0: match = DeviceWatcher.resolveRemoval(reportedID: 0, known: known)
        case .zeroRemovalPicksFirstZeroCard where reportedID == 0: match = zero.first
        case .zeroRemovalRemovesOnlyZeroCard where reportedID == 0: match = zero.count == 1 ? zero[0] : nil
        default: match = reportedID != 0 ? known.first { $0.id.persistentID == reportedID } : nil
        }
        let reportedKey = DeviceWatcher.key(DeviceID(persistentID: reportedID))
        if DeviceWatcher.mutation == .movesCutoffAfterConsumedRemoval {
            if reportedID != 0 { cutoff[reportedKey] = nil } else { cutoff.removeAll() }
        }
        if DeviceWatcher.mutation == .swallowsZeroRemovalAfterAbsentReport, reportedID == 0,
           cutoff.keys.contains(where: { k in !known.contains { DeviceWatcher.key($0.id) == k } }) {
            match = nil
        } else if match == nil, reportedID == 0 || cutoff[reportedKey] == nil || DeviceWatcher.mutation == .countsRemovalWithCutoff {
            unmatchedCount += 1
        }
        if let match { known.removeAll { DeviceWatcher.key($0.id) == DeviceWatcher.key(match.id) } }
        lock.unlock()
        if let match { onRemoval?(match.id) }
    }
}


/// The guide's health check: `ps -axo comm | grep -c BlackmagicIO.DExt` must equal the number of attached Blackmagic devices. One more
/// is an orphaned driver instance (an IOUserServer with no device under it) and a Mac restart is due.
public enum Health {
    public enum Mutation: Sendable { case none, countsAnyBlackmagicProcess }
    /// NEGATIVE CONTROL for the checks only.
    nonisolated(unsafe) public static var mutation: Mutation = .none
    public static let dextName = "BlackmagicIO.DExt"

    public static func dextInstances() -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "comm"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return 0 }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return countDExt(inPsOutput: String(decoding: data, as: UTF8.self))
    }

    /// The pure part: how many lines of a `ps -axo comm` listing are the Blackmagic driver extension.
    public static func countDExt(inPsOutput text: String) -> Int {
        text.split(separator: "\n").filter { $0.contains(mutation == .countsAnyBlackmagicProcess ? "Blackmagic" : dextName) }.count
    }

    public static func orphanSuspected(attached: Int) -> Bool { orphanSuspected(dextInstances: dextInstances(), attached: attached) }

    public static func orphanSuspected(dextInstances: Int, attached: Int) -> Bool { dextInstances > attached }
}
