import CoreVideo
import DeckLinkKitCore
import Foundation
import os
import Synchronization

// The low-level output session: the app owns the frames, the stream times and the clock; the kit owns the device, the held
// configuration, the callback gate and the counters that the watchdog judge needs.
//
// THREADS (binding; the README repeats this contract under "Threads")
//  - `schedule`, `scheduleWithAudioSpan`, `scheduleAudio`, `startPlayback`, `beginAudioPreroll`, `endAudioPreroll` may be called from ANY
//    thread, including inside `onCompletion` (the card's completion is MK Studio's clock). The kit adds NO lock and no queue hop on
//    the video or audio path: a completion costs two atomic operations (the gate) and one atomic add for a flushed frame.
//  - Everything else (open, enable, disable, release, close, settings) belongs to one owner thread of the app.
//  - `close()` never holds a lock that `onCompletion` can wait on. It first closes the callback gate, then waits until the callbacks that
//    are running have returned, then releases.
//  - FORBIDDEN inside a callback: `close()` (and so `deinit`), `releaseOutput()`, `disableVideo()`, `stopPlayback()`, `detachObserver()`.
//    They wait for the callbacks that run, and a stop or release made on the SDK's completion thread can hang the driver. HOP TO THE
//    OWNER THREAD to close, stop or release. The session turns the mistake into `OutputSession.misuseHandler` (a precondition failure).
//  - Callbacks (`onCompletion`, `onDeviceRemoved`, `onProfile...`) and the observer run on the SDK's threads. They must not block. They
//    may be set only before the first `enableVideo` or while the gate is closed (after `releaseOutput`, `disableVideo`); anything else
//    is a misuse. `onCompletion` and the observer are plain variables that the SDK threads read without a lock (the frame path); the
//    rare `onDeviceRemoved` and `onProfile...` sit behind a short lock, because a cable pull can read them right after `open`.
//    `detachObserver()` is the safe way to remove an observer from a live session.
//  - The device's events (`onDeviceRemoved`, `onProfile...`) arrive from `open` until `close()`, also while the output is disabled or
//    released: after a forced profile change the app disables the output and still hears `onProfileActivated`.
//  - NEVER LET A CALLBACK HOLD THE LAST STRONG REFERENCE to the session (or to the guard): a `deinit` on an SDK thread is the one
//    misuse that depends on timing, and it frees the session while its callback is still on the stack.
//  - A `FramePool` dies with `releaseOutput` / `disableVideo` / `close` (`acquire` then answers nil): make a new one after `enableVideo`,
//    and before the first schedule (`makeFramePool` drops completions for the instant it takes to publish the pool).
//  - `sessionDidStart` runs after StartScheduledPlayback returned, so a completion that arrives in between is part of the baseline the
//    judge starts from. Harmless at 50p; it never makes a healthy start look silent.

public enum FrameResult: Sendable, Equatable {
    case completed, displayedLate, dropped, flushed

    public init(_ result: DeckLinkFrameResult) {
        switch result {
        case .completed: self = .completed
        case .late: self = .displayedLate
        case .dropped: self = .dropped
        case .flushed: self = .flushed
        }
    }
}

public struct Completion: Sendable {
    /// The app's frame tag (`FramePool.Frame.tag` at the time of `schedule`). A flushed frame comes back with its tag.
    public var tag: UInt64
    public var result: FrameResult
    /// `mach_absolute_time` at the callback: the raw timing.
    public var hostTime: UInt64
    /// The pool frame; it is free again when this is delivered.
    public var frame: FramePool.Frame?

    public init(tag: UInt64, result: FrameResult, hostTime: UInt64, frame: FramePool.Frame? = nil) {
        self.tag = tag
        self.result = result
        self.hostTime = hostTime
        self.frame = frame
    }
}

/// What the watchdog guard hears from a session. All calls but `sessionDidStart` and `sessionDidStop` come on the SDK's threads and must
/// be lock-free.
public protocol OutputSessionObserver: AnyObject {
    func sessionDidStart(hostTime: UInt64)
    func sessionDidStop()
    func sessionDidComplete(_ completion: Completion)
    /// `ScheduleVideoFrame` (or the kit's check before it) refused a frame: the device may be going away (guide rule 5).
    func sessionScheduleRefused(_ error: DeckLinkError)
}

/// Faults that the kit's checks build into the session (NEGATIVE CONTROLS). Production uses `.none`.
public enum OutputSessionMutation: Sendable {
    case none
    /// `close()` releases without waiting for the running callbacks.
    case closeSkipsDrain
    /// A flushed completion is not reported to the observer's counters.
    case flushedNotCounted
    /// A refused schedule is not reported.
    case refusedNotCounted
    /// The gate is not closed first: callbacks go on while the device is released.
    case closeSkipsGate
    /// The value read back is the value that was asked for, whatever the driver says.
    case readBackEchoesRequest
    /// `enableVideo` does not open the gate again after a `releaseOutput`.
    case enableDoesNotReopenGate
    /// `startPlayback` ends the audio preroll by itself, first (the order is the app's).
    case endPrerollBeforeStart
    /// A completion does not carry the tag of its frame.
    case completionLosesTag
    /// The SDI Level is written before the video output is enabled (the kit's order is after).
    case levelWrittenEarly
    /// `detachObserver()` only clears the observer: an SDK thread that is already inside the observer keeps running.
    case detachSkipsDrain
    /// `stopPlayback()` tells the observer before the SDK answered, and also when the stop failed.
    case stopNotifiesBeforeResult
    /// The pool is published while the gate is open (a data race with the completion path).
    case poolStoredWhileGateOpen
    /// The callbacks and the observer may be set on a live session.
    case allowsLiveCallbackSet
    /// `close()` and the other waiting calls are allowed inside a callback.
    case allowsCallInsideCallback
    /// `enableVideo` does not switch the held keyer on again (a re-open would then play fill without key).
    case enableForgetsHeldKeyer
    /// v0.2.0: a live keyer change that the card refuses drops the held keyer, whatever the card still keys (the v0.1.5 behaviour).
    case refusedKeyerChangeDropsHeld
    /// v0.2.0: the keyer is written whatever the pixel format and mode (no alpha, or a mode the device cannot key).
    case keyerSkipsFormatCheck
    /// v0.2.0: `disableKeyer()` reports success whatever the card answered.
    case disableKeyerHidesResult
    /// v0.2.0: `enableVideo` writes the held SDI Level before the held keyer.
    case levelBeforeKeyer
    /// v0.2.0 audit: a refused `enableVideo` on an output that is already enabled forgets the held keyer (the keyable pre-check cleared it
    /// while the card kept keying).
    case enableRefusalForgetsHeldKeyer
    /// v0.2.0 review: the driver's thread reads `onDeviceRemoved` and the profile callbacks without the lock (a cable pull right after
    /// `open` raced the app setting them).
    case rareCallbacksUnlocked
    /// v0.2.0 review (MK Wall): the device's events pass the frame gate, so after `disableVideo` / `releaseOutput` a profile activation
    /// and a cable pull are dropped until the next `enableVideo` (the v0.1.x behaviour).
    case deviceEventsBehindFrameGate
    /// v0.2.0 review 2: a device event reads its gate through the session before entering it (a dead session after `close()` and the
    /// last release). The check run does not touch the dead session: it counts the touch in `deadSessionTouches` and returns.
    case deviceEventsReadGateThroughSelf
    /// v0.2.0 review 2: `storeRare` destroys the displaced closure under `rareLock`. The check run does not re-enter the lock: it counts
    /// the re-entry in `rareLockReentries` and reads an empty set.
    case rareStoreReleasesUnderLock
    /// Review 3 (G): `deviceEventsReadGateThroughSelf` confined to one device event, so a check can tell which closure regressed.
    case removedEventReadsGateThroughSelf, profileChangingEventReadsGateThroughSelf, profileActivatedEventReadsGateThroughSelf
    /// Round 7 (K1): a re-opened session copies the handlers after it registered the device events (a pull or profile event in between
    /// finds no handler and is lost).
    case inheritsHandlersAfterRegister
    /// Round 8 (K1): the handlers are copied after `registerEvents()` returned but before the probe (an event that arrives while the
    /// device events are being registered finds no handler).
    case inheritsHandlersBetweenRegisterAndProbe
    /// Round 8 (K12): an ID-0 open resolves its model and name fallback through the lossy `attachedDevices()` (a failed device walk
    /// then reads as "no such device").
    case openResolvesThroughLossyDevices
    /// Round 9 (finding 1): the old rule: an ID-0 open asks the factory for PersistentID 0 alone (the bridge takes the first output that
    /// reads 0) and does not compare the identity of what it got.
    case zeroIDOpensByIDOnly
    /// Round 9: the session does not compare the identity of the opened device with the request.
    case openSkipsIdentityVerification
    /// Round 10 (finding 1): the old rule: the identity check accepts a display name that was NOT read (the model name stands in for it).
    case openTrustsSubstitutedName
    /// Round 10: the old rule: a snapshot whose PersistentID read failed is "could not be read" (UNSUPPORTED), not "cannot verify".
    case unreadableSnapshotIDIsUnsupported
    /// Round 11 (finding 4): the old Swift two-call fallback for ID 0: list the attached devices, take the unique name match, then
    /// `openOutput(persistentID: 0)` (a card that attached in between is opened instead of the listed one).
    case zeroIDTwoCallFallback
    /// Round 10 (finding 6): no-op since round 11 (the Swift ID-0 fallback it changed is removed); kept so code that names it compiles.
    case fallbackMatchesNamesOnly
    /// Round 11 (finding 9): the old name rule of the identity check: canonical equivalence (Swift String `==`) instead of the
    /// code units, so two distinct spellings of one name count as the same card.
    case namesCompareCanonically
    /// Round 15 (review 14, finding 2): the old rule: a failed configuration open throws `MKDL_E_NO_DEVICE` whatever the bridge
    /// answered (a re-open of an attached card whose configuration query failed then reads as "no device").
    case configFailureIsNoDevice
}

/// The hardware keyer setting (v0.1.5): external = fill on one SDI output, key on the other; level 0-255 (255 = fully keyed).
public struct KeyerSetting: Sendable, Equatable {
    public var external: Bool
    public var level: UInt8
    public init(external: Bool, level: UInt8 = 255) {
        self.external = external
        self.level = level
    }
}

public final class OutputSession: @unchecked Sendable {
    nonisolated(unsafe) public static var mutation: OutputSessionMutation = .none
    /// A check sees whether the gate is open at the moment the pool is published.
    nonisolated(unsafe) public static var poolStoreProbe: ((_ gateOpen: Bool) -> Void)?

    /// For the checks only (an app leaves it nil): called by `detachObserver()` on the calling thread just before it closes the gate and
    /// waits for the observer to drain. Not called when the drain is skipped.
    nonisolated(unsafe) public static var detachDrainProbe: (() -> Void)?
    /// A check runs this while `onDeviceRemoved`, `onProfileChanging` or `onProfileActivated` is being stored, inside the store's lock.
    nonisolated(unsafe) public static var callbackStoreProbe: (() -> Void)?
    /// Checks only (mutations `deviceEventsReadGateThroughSelf`, `rareStoreReleasesUnderLock`): how often the old behaviour was hit.
    public static let deadSessionTouches = OSAllocatedUnfairLock(initialState: 0)
    public static let rareLockReentries = OSAllocatedUnfairLock(initialState: 0)

    /// Checks only: called right after `registerEvents()` of a session being created (an app leaves it nil). A check fires a device
    /// event from here to prove that the handlers are in place before the events can arrive.
    nonisolated(unsafe) public static var registerEventsProbe: (() -> Void)?

    private static let generationCounter = Atomic<UInt64>(0)
    /// A process-unique, increasing number for a new session (never 0).
    static func reserveGeneration() -> UInt64 { generationCounter.add(1, ordering: .relaxed).newValue }

    public let id: DeviceID
    /// A process-unique number, increasing with every session that is created (never 0). The tagged device handlers
    /// (`onDeviceRemovedTagged`, `onProfileChangingTagged`, `onProfileActivatedTagged`) pass it, so an app can tell the events of an
    /// old session from the new one's after `OutputGuard.reopen`. See `OutputGuard.sessionGeneration`.
    public let generation: UInt64
    /// The device description. Written on the driver's thread by a profile change and read on the owner's thread, so it lives in a lock
    /// (this is not the frame path: it is touched once per profile change).
    private let infoBox: UnfairBox<DeviceInfo>
    public var info: DeviceInfo { infoBox.withLock { $0 } }
    public let clock: KitClock

    /// Called with the reason when a rule of the threading contract is broken. The default is a precondition failure; a check replaces it.
    nonisolated(unsafe) public static var misuseHandler: (String) -> Void = { message in preconditionFailure("DeckLinkKit: \(message)") }

    // Callbacks (SDK threads). Set on the owner thread before the first `enableVideo`, or while the gate is closed.
    public var onCompletion: ((Completion) -> Void)? { willSet { requireCallbacksQuiet("onCompletion") } }
    // The rare ones (a cable pull, a profile change) are stored behind a short lock: the app sets them right after `open`, and a cable
    // pull can already read them on the driver's thread then. The lock is held only to copy the closure; it is called outside it.
    public var onDeviceRemoved: (() -> Void)? {
        get { readRare { $0.deviceRemoved } }
        set { requireCallbacksQuiet("onDeviceRemoved"); storeRare { $0.deviceRemoved = newValue } }
    }
    public var onProfileChanging: ((_ streamsWillBeForcedToStop: Bool) -> Void)? {
        get { readRare { $0.profileChanging } }
        set { requireCallbacksQuiet("onProfileChanging"); storeRare { $0.profileChanging = newValue } }
    }
    public var onProfileActivated: ((DeviceCapabilities) -> Void)? {
        get { readRare { $0.profileActivated } }
        set { requireCallbacksQuiet("onProfileActivated"); storeRare { $0.profileActivated = newValue } }
    }
    /// The tagged handlers are `@Sendable` (round 8): the driver's thread calls them, so a closure that inherits the isolation of
    /// the place it was written must not compile in a Swift 6 client. Like `onDeviceRemoved`, additionally told the generation of the session that raised the event. Called right after the untagged
    /// handler. After a re-open the guard copies it to the new session; the old session can still raise events until `close()` drained
    /// them, and then the generation is the old one (not `OutputGuard.sessionGeneration`): the app drops those.
    public var onDeviceRemovedTagged: (@Sendable (_ generation: UInt64) -> Void)? {
        get { readRare { $0.deviceRemovedTagged } }
        set { requireCallbacksQuiet("onDeviceRemovedTagged"); storeRare { $0.deviceRemovedTagged = newValue } }
    }
    /// Tagged variant of `onProfileChanging` (see `onDeviceRemovedTagged`).
    public var onProfileChangingTagged: (@Sendable (_ streamsWillBeForcedToStop: Bool, _ generation: UInt64) -> Void)? {
        get { readRare { $0.profileChangingTagged } }
        set { requireCallbacksQuiet("onProfileChangingTagged"); storeRare { $0.profileChangingTagged = newValue } }
    }
    /// Tagged variant of `onProfileActivated` (see `onDeviceRemovedTagged`).
    public var onProfileActivatedTagged: (@Sendable (DeviceCapabilities, _ generation: UInt64) -> Void)? {
        get { readRare { $0.profileActivatedTagged } }
        set { requireCallbacksQuiet("onProfileActivatedTagged"); storeRare { $0.profileActivatedTagged = newValue } }
    }
    private struct RareCallbacks {
        var deviceRemoved: (() -> Void)?
        var profileChanging: ((Bool) -> Void)?
        var profileActivated: ((DeviceCapabilities) -> Void)?
        var deviceRemovedTagged: (@Sendable (UInt64) -> Void)?
        var profileChangingTagged: (@Sendable (Bool, UInt64) -> Void)?
        var profileActivatedTagged: (@Sendable (DeviceCapabilities, UInt64) -> Void)?
    }
    private let rareLock = OSAllocatedUnfairLock()
    private var rare = RareCallbacks()

    private func readRare<Value>(_ body: (RareCallbacks) -> Value) -> Value {
        if OutputSession.mutation == .rareCallbacksUnlocked { return body(rare) }
        if OutputSession.mutation == .rareStoreReleasesUnderLock {
            guard let value = rareLock.withLockIfAvailable({ body(rare) }) else {
                OutputSession.rareLockReentries.withLock { $0 += 1 }
                return body(RareCallbacks())
            }
            return value
        }
        rareLock.lock()
        defer { rareLock.unlock() }
        return body(rare)
    }

    private func storeRare(_ body: (inout RareCallbacks) -> Void) {
        rareLock.lock()
        OutputSession.callbackStoreProbe?()   // checks only: an event fired from here must wait for this store
        if OutputSession.mutation == .rareStoreReleasesUnderLock {
            body(&rare)   // the displaced closures are destroyed here, under the lock
            rareLock.unlock()
            return
        }
        // The displaced closures stay alive until after the unlock: one may hold the last reference to an app object whose deinit reads
        // a rare callback of this session, which would take the (non-recursive) lock again.
        let displaced = rare
        body(&rare)
        rareLock.unlock()
        withExtendedLifetime(displaced) {}
    }
    /// The watchdog guard. Not retained: the guard owns the session. Set it before the first `enableVideo` or while the gate is closed;
    /// remove it from a live session with `detachObserver()`.
    public var observer: OutputSessionObserver? {
        get { observerRef }
        set {
            requireCallbacksQuiet("observer")
            observerRef = newValue
        }
    }
    // The SDK thread reads the observer without a reference-count round trip; `detachObserver()` clears it behind the gate.
    private unowned(unsafe) var observerRef: OutputSessionObserver?

    let backend: OutputBackend
    private let gate = CallbackGate()
    /// The device's own events (cable pull, profile change) pass a gate of their own that only `close()` shuts: an app that disabled or
    /// released the output after a forced profile change must still hear the activation, and a cable pull.
    private let deviceEventGate = CallbackGate()
    private var eventGate: CallbackGate { OutputSession.mutation == .deviceEventsBehindFrameGate ? gate : deviceEventGate }
    private(set) var pool: FramePool?
    private var closed = false
    private var videoEnabled = false
    private var audioEnabled = false
    public private(set) var modeInfo: BackendModeInfo?
    public private(set) var pixelFormat: PixelFormat?
    public private(set) var displayMode: DisplayMode?

    /// Settings the app set on the held configuration; a re-open applies them again (guide rule 4).
    public private(set) var heldConnector: VideoConnector?
    public private(set) var heldLevel: SDILevel?
    /// The keyer the app asked for; written after `enableVideo` and again after a re-open, like the level.
    public private(set) var heldKeyer: KeyerSetting?

    private let flushed = Atomic<Int>(0)
    private let refused = Atomic<Int>(0)
    private let completionsDelivered = Atomic<Int>(0)

    // MARK: Opening

    /// Opens the output side of the device: a fresh iterator, matched by PersistentID (or, when the ID reads 0, by the unique fallback of
    /// model and display name, through the factory's identity open only: a factory without one refuses an ID-0 request). Enables
    /// nothing and writes nothing. Known limit: a card whose opened snapshot never reads its PersistentID cannot be verified and is
    /// refused (ENUMERATION_FAILED) on every retry.
    public static func open(_ id: DeviceID, factory: OutputBackendFactory = RealOutputBackendFactory.shared,
                            clock: KitClock = .mach) throws(DeckLinkError) -> OutputSession {
        try open(id, factory: factory, clock: clock, generation: nil, inheriting: nil)
    }

    /// The re-open's variant (the guard): `inheriting` hands over the callbacks BEFORE the device events are registered, and `generation`
    /// is the number the guard announced before it closed the old session.
    static func open(_ id: DeviceID, factory: OutputBackendFactory, clock: KitClock, generation: UInt64?,
                     inheriting old: OutputSession?) throws(DeckLinkError) -> OutputSession {
        var persistentID = id.persistentID
        var opened: (backend: OutputBackend?, hr: Int32)?
        if persistentID == 0 {
            guard let fallback = id.fallback else {
                throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE), call: "open",
                                    note: "the device ID is 0 and has no model and name fallback")
            }
            // Round 11: an ID-0 open goes ONLY through the identity selector, which holds the selected object through the open. Several
            // outputs may read ID 0, and any listing-then-open in two calls can open a card that attached in between. A factory without
            // identity open (the default) refuses before it opens anything: ID-0 cards need a factory with identity open;
            // RealOutputBackendFactory has it.
            let twoCall = OutputSession.mutation == .zeroIDTwoCallFallback || OutputSession.mutation == .openResolvesThroughLossyDevices
            if !twoCall, OutputSession.mutation != .zeroIDOpensByIDOnly {
                opened = factory.openOutputByIdentity(modelName: fallback.modelName, displayName: fallback.displayName)
                if opened == nil {
                    throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_ENUMERATION_FAILED), call: "open",
                                        note: "the device ID is 0 and the factory cannot open by model and display name: an ID-0 card needs a factory with identity open")
                }
            } else if twoCall {
                // (checks only: the old rules) the names alone select, from a lossy list, in a call of their own.
                let matches = factory.attachedDevices().filter {
                    OutputSession.sameName($0.ref.modelName, fallback.modelName) && OutputSession.sameName($0.ref.displayName, fallback.displayName)
                }
                guard matches.count == 1 else {
                    throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE), call: "open",
                                        note: "\(matches.count) devices match \(fallback.modelName) / \(fallback.displayName), not exactly one")
                }
                persistentID = matches[0].ref.persistentID
            }
        }
        let result = opened ?? factory.openOutput(persistentID: persistentID)
        guard let backend = result.backend else { throw DeckLinkError(hresult: result.hr, call: "open") }
        let document = backend.snapshotJSON()
        guard let document, let capabilities = DeckLinkSnapshotParsing.capabilities(fromJSON: document).first else {
            backend.close()
            // Round 10: a snapshot of the opened card whose PersistentID read failed cannot be verified: the card may be the right one
            // (a retry may read it), so ENUMERATION_FAILED, not "unsupported".
            if OutputSession.mutation != .unreadableSnapshotIDIsUnsupported, OutputSession.mutation != .openSkipsIdentityVerification,
               let document, let decoded = try? DeviceSnapshot.decode(document), decoded.devices.contains(where: { $0.persistentID == nil }) {
                throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_ENUMERATION_FAILED), call: "open",
                                    note: "the PersistentID of the opened device could not be read, so it cannot be verified")
            }
            throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED), call: "open",
                                note: "the capability snapshot of the device could not be read")
        }
        // Round 9: the card that was opened must be the card that was asked for, whatever the factory did.
        if OutputSession.mutation != .openSkipsIdentityVerification, OutputSession.mutation != .zeroIDOpensByIDOnly {
            let ref = capabilities.ref
            var other: String?
            if id.persistentID != 0 {
                if ref.persistentID != id.persistentID { other = "PersistentID \(ref.persistentID) (\(ref.modelName) / \(ref.displayName))" }
            } else if let fallback = id.fallback,
                      ref.persistentID != 0 || !OutputSession.sameName(ref.modelName, fallback.modelName)
                          || !OutputSession.sameName(ref.displayName, fallback.displayName) {
                other = "PersistentID \(ref.persistentID) (\(ref.modelName) / \(ref.displayName))"
            } else if !capabilities.displayNameRead, OutputSession.mutation != .openTrustsSubstitutedName {
                // The display name that matched is the model name standing in for a failed read: it names no output.
                other = "a device whose display name could not be read (\(ref.displayName) is the model name)"
            }
            if let other {
                backend.close()
                throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_ENUMERATION_FAILED), call: "open",
                                    note: "the output that was opened is \(other), not the one asked for")
            }
        }
        return OutputSession(id: id, backend: backend, capabilities: capabilities, clock: clock, generation: generation, inheriting: old)
    }

    /// Round 11 (finding 9): names are the same only when their UTF-16 code units are (byte-literal, like the bridge's
    /// `CFStringCompare(a, b, 0)`): canonical equivalence (Swift `==`) would join two spellings that the bridge tells apart.
    static func sameName(_ a: String, _ b: String) -> Bool {
        mutation == .namesCompareCanonically ? a == b : a.utf16.elementsEqual(b.utf16)
    }

    /// For the adapters and checks that already hold a backend.
    public convenience init(id: DeviceID, backend: OutputBackend, capabilities: DeviceCapabilities, clock: KitClock = .mach) {
        self.init(id: id, backend: backend, capabilities: capabilities, clock: clock, generation: nil, inheriting: nil)
    }

    init(id: DeviceID, backend: OutputBackend, capabilities: DeviceCapabilities, clock: KitClock, generation: UInt64?,
         inheriting old: OutputSession?) {
        self.id = id
        self.backend = backend
        self.clock = clock
        self.generation = generation ?? OutputSession.reserveGeneration()
        infoBox = UnfairBox(DeviceInfo(capabilities: capabilities))
        let inheritsLate = OutputSession.mutation == .inheritsHandlersAfterRegister
        let inheritsInside = OutputSession.mutation == .inheritsHandlersBetweenRegisterAndProbe
        if let old, !inheritsLate, !inheritsInside { inherit(from: old) }
        installEvents(lateInherit: inheritsInside ? old : nil)
        if let old, inheritsLate { inherit(from: old) }
    }

    /// Copies the completion and device handlers (a re-open). Runs before `registerEvents()` so that no event finds an empty handler.
    private func inherit(from old: OutputSession) {
        onCompletion = old.onCompletion
        let handlers = old.readRare { $0 }
        storeRare { $0 = handlers }
    }

    deinit { close() }

    private func installEvents(lateInherit: OutputSession? = nil) {
        let gate = self.gate
        let events = backend.events
        // The closures capture the gate (owned by them) and `self` without a reference count: while the gate is open and entered,
        // `close()` (also from `deinit`) waits, so the session cannot be gone.
        events.completion = { [gate, unowned(unsafe) self] poolIndex, tag, raw in
            guard gate.enter() else { return }
            defer { gate.leave() }
            self.handleCompletion(poolIndex: poolIndex, tag: tag, raw: raw)
        }
        // The device's events: `close()` shuts their gate and waits for them, so the session is alive while one is inside. The closures
        // capture the gate itself: a closed gate is found without touching the session, which may be gone (an SDK that still delivers
        // after `close()`, such as the fake, reaches a deallocated session).
        let eventGate = self.eventGate
        func sentinel(_ only: OutputSessionMutation) -> SessionSentinel {
            let made = SessionSentinel()
            if OutputSession.mutation == .deviceEventsReadGateThroughSelf || OutputSession.mutation == only {
                made.session = self
                made.readsThroughSession = true
            }
            return made
        }
        let removedSentinel = sentinel(.removedEventReadsGateThroughSelf)
        let changingSentinel = sentinel(.profileChangingEventReadsGateThroughSelf)
        let activatedSentinel = sentinel(.profileActivatedEventReadsGateThroughSelf)
        let generation = self.generation
        events.deviceRemoved = { [eventGate, removedSentinel, unowned(unsafe) self] in
            guard let gate = OutputSession.gateForEvent(eventGate, removedSentinel), gate.enter() else { return }
            defer { gate.leave() }
            self.onDeviceRemoved?()
            self.onDeviceRemovedTagged?(generation)
        }
        events.profileChanging = { [eventGate, changingSentinel, unowned(unsafe) self] forced in
            guard let gate = OutputSession.gateForEvent(eventGate, changingSentinel), gate.enter() else { return }
            defer { gate.leave() }
            self.onProfileChanging?(forced)
            self.onProfileChangingTagged?(forced, generation)
        }
        events.profileActivated = { [eventGate, activatedSentinel, unowned(unsafe) self] data in
            guard let gate = OutputSession.gateForEvent(eventGate, activatedSentinel), gate.enter() else { return }
            defer { gate.leave() }
            guard let activated = DeckLinkSnapshotParsing.capabilities(fromJSON: data).first else {
                FileHandle.standardError.write(Data("OutputSession: the snapshot after a profile change could not be read\n".utf8))
                return
            }
            self.infoBox.withLock { $0 = DeviceInfo(capabilities: activated) }
            self.onProfileActivated?(activated)
            self.onProfileActivatedTagged?(activated, generation)
        }
        backend.registerEvents()
        if let lateInherit { inherit(from: lateInherit) }  // mutation only
        OutputSession.registerEventsProbe?()
    }

    /// The gate a device event enters. Production: the captured one. Mutation: the old read through the session, made observable (a dead
    /// session is counted, not touched).
    private static func gateForEvent(_ captured: CallbackGate, _ sentinel: SessionSentinel) -> CallbackGate? {
        guard sentinel.readsThroughSession else { return captured }
        guard let live = sentinel.session else {
            deadSessionTouches.withLock { $0 += 1 }
            return nil
        }
        return live.eventGate
    }

    public var isOpen: Bool { !closed }
    public var capabilities: DeviceCapabilities { infoBox.withLock { $0.capabilities } }

    // MARK: The threading contract

    /// The callbacks and the observer are read by the SDK's threads without a lock: they may change only when none can run.
    private func requireCallbacksQuiet(_ name: String) {
        if OutputSession.mutation == .allowsLiveCallbackSet { return }
        if gate.isOpen && videoEnabled {
            OutputSession.misuseHandler("\(name) was set while the output is enabled and the callback gate is open; set it before enableVideo, or after releaseOutput")
        }
    }

    /// True (after telling `misuseHandler`) when the calling thread is inside one of this session's callbacks: the waiting calls must not
    /// run there.
    private func insideCallback(_ call: String) -> Bool {
        guard OutputSession.mutation != .allowsCallInsideCallback, gate.insideOnThisThread || deviceEventGate.insideOnThisThread else { return false }
        OutputSession.misuseHandler("\(call) was called inside a callback of the session; hop to the owner thread to close, stop or release")
        return true
    }

    /// True while completions are let through (false inside `releaseOutput`, `disableVideo`, `close` and `detachObserver`). For checks and
    /// diagnostics; an app has no use for it.
    public var callbackGateIsOpen: Bool { gate.isOpen }

    /// Removes the observer from a live session: closes the gate, waits for the callbacks that run (one of them may be inside the
    /// observer), clears it, and opens the gate again if it was open. The guard calls it before it goes away. Completions that arrive while
    /// the gate is closed are dropped, so an app whose clock is the completion has to schedule again afterwards (it calls this at teardown).
    public func detachObserver() {
        if insideCallback("detachObserver") { return }
        let wasOpen = gate.isOpen
        if OutputSession.mutation != .detachSkipsDrain {
            OutputSession.detachDrainProbe?()
            gate.closeAndDrain()
        }
        observerRef = nil
        if wasOpen, !closed { gate.reopen() }
    }

    // MARK: Held configuration (released with the session; every set is read back)

    /// The held `IDeckLinkConfiguration`. nil when the device is gone. There is one configuration object per device: every wrapper
    /// shares it, and releasing one releases it for all (as the bridge always did).
    public func heldConfiguration() -> SessionHeldConfiguration? {
        guard !closed, backend.configOpen() == 0 else { return nil }
        return SessionHeldConfiguration(session: self, releasesOnDeinit: true)
    }

    /// The session's own wrapper (settings, read-back). It never releases the shared object when it goes away: the configuration stays
    /// held until `close()`.
    private func ownConfiguration() -> SessionHeldConfiguration? { try? requireOwnConfiguration() }
    /// As `ownConfiguration()`, and a failure says why (round 15): the bridge's own answer (NO_DEVICE only for a device that is gone),
    /// `MKDL_E_BAD_STATE` for a closed session.
    private func requireOwnConfiguration() throws(DeckLinkError) -> SessionHeldConfiguration {
        guard !closed else { throw configurationOpenError(Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)) }
        let hr = backend.configOpen()
        guard hr == 0 else { throw configurationOpenError(hr) }
        if let own = ownConfig, !own.isReleased { return own }
        let created = SessionHeldConfiguration(session: self, releasesOnDeinit: false)
        ownConfig = created
        return created
    }
    private func configurationOpenError(_ hr: Int32) -> DeckLinkError {
        let code = OutputSession.mutation == .configFailureIsNoDevice ? Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE) : hr
        return DeckLinkError(hresult: code, call: "open configuration")
    }
    private var ownConfig: SessionHeldConfiguration?

    @discardableResult
    public func setConnector(_ connector: VideoConnector) throws(DeckLinkError) -> ReadBack<VideoConnector> {
        let config = try requireOwnConfiguration()
        let hr = config.setRaw(.videoOutputConnection, .connector(connector))
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "SetInt(videoOutputConnection)") }
        heldConnector = connector
        var actual: VideoConnector?
        if case .connector(let read)? = config.get(.videoOutputConnection) { actual = read }
        if OutputSession.mutation == .readBackEchoesRequest { actual = connector }
        return ReadBack(requested: connector, actual: actual)
    }

    /// SDI Level A/B on the held configuration. THE KIT'S ORDER: it is written AFTER `enableVideo` (and after a held keyer), so a level
    /// given before `enableVideo` is kept and written right after the video output is enabled, and again after a re-open. The
    /// configuration is held until `close()`: that, not the order, is MK Studio's lesson 0.9.145 (a configuration released before the
    /// enable never reached the card). MK Studio itself writes the level BEFORE EnableVideoOutput on its held configuration. Both orders
    /// read back the requested level; neither is proven on the cable (docs/SDI-GUIDE.md, "SDI Level").
    @discardableResult
    public func setSDILevel(_ level: SDILevel) throws(DeckLinkError) -> ReadBack<SDILevel> {
        heldLevel = level
        guard videoEnabled || OutputSession.mutation == .levelWrittenEarly else { return ReadBack(requested: level, actual: nil) }
        return try writeLevel(level)
    }

    private func writeLevel(_ level: SDILevel) throws(DeckLinkError) -> ReadBack<SDILevel> {
        let config = try requireOwnConfiguration()
        let hr = config.setRaw(.smpteLevelAOutput, .flag(level == .a))
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "SetFlag(smpteLevelAOutput)") }
        var actual: SDILevel?
        if case .flag(let isA)? = config.get(.smpteLevelAOutput) { actual = isA ? .a : .b }
        if OutputSession.mutation == .readBackEchoesRequest { actual = level }
        return ReadBack(requested: level, actual: actual)
    }

    /// The hardware keyer. Like the SDI Level it is written AFTER `enableVideo`: a setting given before is kept and written right after
    /// the video output is enabled (before the SDI Level), and again after a re-open. Owner thread only, never inside a callback.
    ///  - The frames must be 8-bit BGRA (the alpha is the key), in a mode the device reports as keyable for BGRA
    ///    (`ModeCapability.keyingPixelFormats`, on the held connector, or on any connector when none is held). Otherwise `.unsupported`,
    ///    and nothing is written to the card. `.unsupported` also when the device has no keyer of that kind.
    ///  - A refused setting is not held (LiveSub Fable audit 2026-11-14).
    ///  - On a live output (v0.2.0): when the card refuses a CHANGE, the setting held before is written again and stays held, so the card
    ///    and `heldKeyer` agree and a re-open keys as before. If even that fails, the keyer goes off and the output is released, as in
    ///    `enableVideo`: BGRA fill never goes out without its key.
    public func setKeyer(_ keyer: KeyerSetting) throws(DeckLinkError) {
        let previous = heldKeyer
        heldKeyer = keyer
        guard videoEnabled else { return }
        if let pixelFormat, let displayMode {
            do { try checkKeyable(keyer, mode: displayMode, pixelFormat: pixelFormat) } catch {
                heldKeyer = previous   // nothing was written: the card keys as before
                throw error
            }
        }
        do { try writeKeyer(keyer) } catch {
            restoreAfterRefusedKeyer(previous)
            throw error
        }
    }

    /// A live keyer change that the card refused. The bridge leaves the card keying with the old setting (Enable refused) or with no
    /// keyer (SetLevel refused, then Disable), so the old setting is written again.
    private func restoreAfterRefusedKeyer(_ previous: KeyerSetting?) {
        heldKeyer = nil
        guard let previous, OutputSession.mutation != .refusedKeyerChangeDropsHeld else { return }
        do {
            try writeKeyer(previous)
            heldKeyer = previous
        } catch {
            _ = backend.keyerDisable()
            releaseOutput()
        }
    }

    /// Keyer off; nothing is held any more. Owner thread only, never inside a callback. Returns the card's answer (v0.2.0; it was
    /// dropped before): a failure means the card may still be keying. The bridge then switches it off again before it disables the
    /// video output, on `disableVideo`, `releaseOutput` and `close`.
    @discardableResult
    public func disableKeyer() -> DeckLinkResult {
        heldKeyer = nil
        guard !closed else { return .ok }
        let hr = backend.keyerDisable()
        if OutputSession.mutation == .disableKeyerHidesResult { return .ok }
        return DeckLinkHRMapping.result(hr: hr)
    }

    private func writeKeyer(_ keyer: KeyerSetting) throws(DeckLinkError) {
        let hr = backend.keyerEnable(external: keyer.external, level: keyer.level)
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: keyer.external ? "IDeckLinkKeyer.Enable(external)" : "IDeckLinkKeyer.Enable(internal)") }
    }

    /// The keyer keys from the alpha of 8-bit BGRA frames, and only in a mode and format the device reports with
    /// bmdSupportedVideoModeKeying (the capability snapshot). Checked before anything is written to the card (v0.2.0).
    private func checkKeyable(_ keyer: KeyerSetting, mode: DisplayMode, pixelFormat: PixelFormat) throws(DeckLinkError) {
        if OutputSession.mutation == .keyerSkipsFormatCheck { return }
        let call = keyer.external ? "IDeckLinkKeyer.Enable(external)" : "IDeckLinkKeyer.Enable(internal)"
        let unsupported = Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED)
        let device = capabilities
        guard keyer.external ? device.supportsExternalKeying : device.supportsInternalKeying else {
            throw DeckLinkError(hresult: unsupported, call: call, note: "the device has no \(keyer.external ? "external" : "internal") keyer")
        }
        guard pixelFormat == .bgra else {
            throw DeckLinkError(hresult: unsupported, call: call,
                                note: "keying needs 8-bit BGRA frames (the alpha is the key), not \(pixelFormat.rawValue)")
        }
        let modeCapability = device.outputMode(mode.fourCC)
        let keyable: Set<String>
        if let connector = heldConnector {
            keyable = modeCapability?.keyingPixelFormats[connector] ?? []
        } else {
            keyable = modeCapability?.keyingPixelFormats.values.reduce(into: Set<String>()) { $0.formUnion($1) } ?? []
        }
        guard keyable.contains(pixelFormat.rawValue) else {
            throw DeckLinkError(hresult: unsupported, call: call,
                                note: "the device does not report \(mode.fourCC) in \(pixelFormat.rawValue) as keyable\(heldConnector.map { " on \($0)" } ?? "")")
        }
    }

    // MARK: Enable

    public func enableVideo(mode: DisplayMode, pixelFormat: PixelFormat, flags: VideoOutputFlags = []) throws(DeckLinkError) {
        guard let code = mode.raw else {
            throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED), call: "EnableVideoOutput",
                                note: "the mode \(mode.fourCC) is not a four-character code")
        }
        // An output that is already enabled is refused here, before anything is touched: the card keeps what it has (a keyer included),
        // and so does what the session holds, which a stall's re-open copies. Release the output first to change its mode or format.
        if videoEnabled, OutputSession.mutation != .enableRefusalForgetsHeldKeyer {
            throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), call: "EnableVideoOutput",
                                note: "the video output is already enabled; release it before enabling another mode or format")
        }
        if let keyer = heldKeyer, !videoEnabled || OutputSession.mutation == .enableRefusalForgetsHeldKeyer {
            // Before the card is touched: a keyer that cannot key this mode and format is refused, and not held (v0.2.0).
            do { try checkKeyable(keyer, mode: mode, pixelFormat: pixelFormat) } catch {
                heldKeyer = nil
                throw error
            }
        }
        if OutputSession.mutation != .enableDoesNotReopenGate { gate.reopen() }  // before the call: the completion callback is installed inside it
        let hr = backend.enableVideo(mode: code, pixelFormat: pixelFormat.raw, flags: flags.rawValue)
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "EnableVideoOutput") }
        guard let modeInfo = backend.modeInfo() else {
            _ = backend.release()
            throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), call: "EnableVideoOutput", note: "the enabled mode could not be read back")
        }
        self.modeInfo = modeInfo
        self.pixelFormat = pixelFormat
        displayMode = mode
        videoEnabled = true
        // The keyer before the SDI Level (v0.2.0): a refused level write must not leave BGRA fill on air without its key. This is also
        // the order LiveSub verified on the card (the keyer inside enableVideo, the level right after it).
        if OutputSession.mutation == .levelBeforeKeyer, let level = heldLevel { _ = try writeLevel(level) }
        if let keyer = heldKeyer, OutputSession.mutation != .enableForgetsHeldKeyer {
            do { try writeKeyer(keyer) } catch {
                // The output must not stay enabled without the keyer the app asked for: BGRA fill would go out unkeyed.
                heldKeyer = nil
                releaseOutput()
                throw error
            }
        }
        if OutputSession.mutation != .levelBeforeKeyer, let level = heldLevel { _ = try writeLevel(level) }
    }

    public func enableAudio(sampleRate: AudioSampleRate = .hz48000, channels: Int, sampleType: AudioSampleType = .int32,
                            streaming: AudioStreaming = .timestamped) throws(DeckLinkError) {
        let hr = backend.enableAudio(channels: Int32(channels), sampleBits: sampleType.bits, streaming: streaming.raw)
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "EnableAudioOutput") }
        audioEnabled = true
        if let info = backend.modeInfo() { modeInfo = info }
    }

    public func disableAudio() {
        _ = backend.disableAudio()
        audioEnabled = false
    }

    /// BeginAudioPreroll / EndAudioPreroll: the order stays the app's (MK Studio commits the preroll only after
    /// `startPlayback` succeeded; MK Wall ends it right before). Any thread.
    public func beginAudioPreroll() throws(DeckLinkError) {
        let hr = backend.audioPrerollBegin()
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "BeginAudioPreroll") }
    }

    public func endAudioPreroll() throws(DeckLinkError) {
        let hr = backend.audioPrerollEnd()
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "EndAudioPreroll") }
    }

    // MARK: Frames

    /// A pool of SDK frames made once: IOSurface-backed pixel buffers in the enabled pixel format, each wrapped once. The app writes the
    /// final bytes (2vuy, v210 or BGRA) before it schedules a frame.
    public func makeFramePool(count: Int) throws(DeckLinkError) -> FramePool {
        let hr = backend.createPool(count: Int32(count))
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "create frame pool of \(count)") }
        var frames: [FramePool.Frame] = []
        for index in 0..<count {
            guard let buffer = backend.poolBuffer(Int32(index)) else {
                _ = backend.release()
                throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), call: "create frame pool", note: "pool buffer \(index) is missing")
            }
            frames.append(FramePool.Frame(index: Int32(index), pixelBuffer: buffer))
        }
        let created = FramePool(backend: backend, frames: frames)
        // The completion path reads `pool` without a lock. Nothing is scheduled yet, so no completion needs it: publish it behind the gate.
        let wasOpen = gate.isOpen
        if wasOpen, OutputSession.mutation != .poolStoredWhileGateOpen { gate.closeAndDrain() }
        OutputSession.poolStoreProbe?(gate.isOpen)
        pool = created
        if wasOpen, OutputSession.mutation != .poolStoredWhileGateOpen, !closed { gate.reopen() }
        return created
    }

    // MARK: Schedule (any thread, no lock)

    /// ScheduleVideoFrame. The frame's `tag` comes back in its `Completion`.
    public func schedule(_ frame: FramePool.Frame, at streamTime: Int64, duration: Int64, timeScale: Int64) throws(DeckLinkError) {
        let hr = backend.scheduleVideo(poolIndex: frame.index, displayTime: streamTime, duration: duration, timeScale: timeScale,
                                       tag: Int64(bitPattern: frame.tag))
        if hr != 0 { throw refusedSchedule(hr, "ScheduleVideoFrame") }
    }

    /// ScheduleVideoFrame plus the audio of the same span on the 48 kHz clock, as MK Wall's daemon does: the block when it is exactly
    /// the frame's span, silence otherwise (counted by `audioWrongSpanBlocks`). An audio refusal does not fail the frame: it is counted
    /// (`audioScheduleFailures`).
    public func scheduleWithAudioSpan(_ frame: FramePool.Frame, at streamTime: Int64, duration: Int64, timeScale: Int64,
                                      audio: AudioBlock? = nil) throws(DeckLinkError) {
        let hr = backend.scheduleVideoWithAudioSpan(poolIndex: frame.index, displayTime: streamTime, duration: duration, timeScale: timeScale,
                                                    tag: Int64(bitPattern: frame.tag), audio: audio?.samples,
                                                    audioFrom: audio?.from ?? 0, audioFrames: audio?.frames ?? 0)
        if hr != 0 { throw refusedSchedule(hr, "ScheduleVideoFrame") }
    }

    /// ScheduleAudioSamples at a stream time the app computes (timestamped streaming). Returns the sample frames written.
    @discardableResult
    public func scheduleAudio(_ samples: UnsafeRawBufferPointer, frames: Int, at streamTime: Int64, timeScale: Int64)
        throws(DeckLinkError) -> Int {
        guard let base = samples.baseAddress else { return 0 }
        let result = backend.scheduleAudio(samples: base, frames: UInt32(frames), streamTime: streamTime, timeScale: timeScale)
        if result.hr != 0 { throw DeckLinkError(hresult: result.hr, call: "ScheduleAudioSamples") }
        return Int(result.written)
    }

    private func refusedSchedule(_ hr: Int32, _ call: String) -> DeckLinkError {
        let error = DeckLinkError(hresult: hr, call: call)
        if OutputSession.mutation != .refusedNotCounted {
            refused.add(1, ordering: .relaxed)
            observerRef?.sessionScheduleRefused(error)
        }
        return error
    }

    // MARK: Playback

    public func startPlayback(at streamTime: Int64, timeScale: Int64, speed: Double = 1) throws(DeckLinkError) {
        if OutputSession.mutation == .endPrerollBeforeStart { _ = backend.audioPrerollEnd() }
        let hr = backend.startPlayback(at: streamTime, timeScale: timeScale, speed: speed)
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "StartScheduledPlayback") }
        observerRef?.sessionDidStart(hostTime: clock.now())
    }

    /// StopScheduledPlayback; returns the actual stop time.
    @discardableResult
    public func stopPlayback(at streamTime: Int64? = nil) throws(DeckLinkError) -> Int64 {
        if insideCallback("stopPlayback") { throw DeckLinkError(hresult: Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), call: "StopScheduledPlayback", note: "called inside a callback") }
        if OutputSession.mutation == .stopNotifiesBeforeResult { observerRef?.sessionDidStop() }
        let result = backend.stopPlayback(at: streamTime ?? 0, timeScale: modeInfo?.timeScale ?? 1000)
        guard result.hr == 0 else { throw DeckLinkError(hresult: result.hr, call: "StopScheduledPlayback") }
        // Only a stop the SDK accepted ends the watch: a device that is still playing must stay watched.
        if OutputSession.mutation != .stopNotifiesBeforeResult { observerRef?.sessionDidStop() }
        return result.actual
    }

    /// GetScheduledStreamTime; zeros when it cannot be read.
    public func scheduledStreamTime(timeScale: Int64) -> (streamTime: Int64, speed: Double) {
        let result = backend.streamTime(timeScale: timeScale)
        return result.hr == 0 ? (result.time, result.speed) : (0, 0)
    }

    public func hardwareReferenceClock(timeScale: Int64) -> (hardware: Int64, timeInFrame: Int64, ticksPerFrame: Int64) {
        let result = backend.hardwareClock(timeScale: timeScale)
        return result.hr == 0 ? (result.hardware, result.timeInFrame, result.ticksPerFrame) : (0, 0, 0)
    }

    // MARK: Release and close

    /// Stops, closes the callback gate, ends any audio preroll and disables audio and video. KEEPS the device and the held
    /// configuration (a clock swap re-enables within a few ms). `enableVideo` opens the gate again. The device's events (cable pull,
    /// profile change) keep arriving until `close()`.
    public func releaseOutput() {
        guard !closed, !insideCallback("releaseOutput") else { return }
        observerRef?.sessionDidStop()
        if OutputSession.mutation != .closeSkipsGate { gate.closeAndDrain() }
        _ = backend.release()
        videoEnabled = false
        audioEnabled = false
        pool = nil
    }

    /// MK Wall's `disableOutput`: clears the callback (after the gate drained), disables audio and video and drops the pool, without a
    /// stop call (stopping is the app's own step). Keeps the device and the held configuration.
    public func disableVideo() {
        guard !closed, !insideCallback("disableVideo") else { return }
        observerRef?.sessionDidStop()
        if OutputSession.mutation != .closeSkipsGate { gate.closeAndDrain() }
        _ = backend.disable()
        videoEnabled = false
        audioEnabled = false
        pool = nil
    }

    /// Releases everything. Returns only after no callback runs or will run. Safe to call twice. NOT from inside a callback (see the
    /// contract at the top of this file): that, and a `deinit` on the SDK's thread, are reported to `misuseHandler`.
    public func close() {
        guard !closed, !insideCallback("close") else { return }
        closed = true
        observerRef?.sessionDidStop()
        if OutputSession.mutation != .closeSkipsGate {
            gate.closeAndDrain(skipWaiting: OutputSession.mutation == .closeSkipsDrain)
            deviceEventGate.closeAndDrain(skipWaiting: OutputSession.mutation == .closeSkipsDrain)
        }
        pool = nil
        backend.close()
    }

    // MARK: Read-back and counters

    /// The mode the card says it outputs now (IDeckLinkStatus), as a FourCC; nil when the output is off or the card cannot say. Cheap and
    /// side-effect free; never call it per frame.
    public func latchedMode() -> String? {
        let code = backend.currentModeCode()
        guard code > 0, code <= Int64(UInt32.max) else { return nil }
        let value = UInt32(code)
        let bytes = [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        return String(bytes: bytes, encoding: .ascii)
    }

    public func readBack() -> SessionReadBack {
        var result = SessionReadBack()
        result.modeLatched = latchedMode()
        result.pixelFormat = pixelFormat
        if !closed, let config = ownConfiguration() {
            if case .connector(let connector)? = config.get(.videoOutputConnection) { result.connector = connector }
            if case .flag(let isA)? = config.get(.smpteLevelAOutput) { result.level = isA ? .a : .b }
            if case .idle(let idle)? = config.get(.idleOperation) { result.idleOnExit = idle == .lastFrame ? .freeze : .black }
        }
        return result
    }

    /// Frames the card flushed and schedules it refused since the session opened (the judge's `deviceGoing` input).
    public var flushedFrames: Int { flushed.load(ordering: .relaxed) }
    public var refusedSchedules: Int { refused.load(ordering: .relaxed) }
    public var completions: Int { completionsDelivered.load(ordering: .relaxed) }

    /// Audio schedules the card refused while the video frame was accepted, and blocks that were not the frame's span.
    public var audioScheduleFailures: Int { Int(backend.audioFailures()) }
    public var audioWrongSpanBlocks: Int { Int(backend.audioWrongSpanBlocks()) }
    public var busyBits: Int64 { backend.busyBits() }

    // MARK: The completion path (SDK thread)

    private func handleCompletion(poolIndex: Int32, tag: Int64, raw: Int32) {
        let result = FrameResult(DeckLinkCompletionMapping.result(raw: raw))
        if result == .flushed { flushed.add(1, ordering: .relaxed) }
        completionsDelivered.add(1, ordering: .relaxed)
        let frame: FramePool.Frame? = {
            guard let pool, poolIndex >= 0, Int(poolIndex) < pool.frames.count else { return nil }
            return pool.frames[Int(poolIndex)]
        }()
        let completion = Completion(tag: OutputSession.mutation == .completionLosesTag ? 0 : UInt64(bitPattern: tag), result: result, hostTime: clock.now(), frame: frame)
        if !(result == .flushed && OutputSession.mutation == .flushedNotCounted) { observerRef?.sessionDidComplete(completion) }
        onCompletion?(completion)
    }
}

// MARK: - Frames

public final class FramePool: @unchecked Sendable {
    /// One SDK frame. Created once; scheduling it again as it is (reuse of equal bytes) is allowed.
    public final class Frame: @unchecked Sendable {
        public let index: Int32
        public let pixelBuffer: CVPixelBuffer
        /// The app's tag: set it before `schedule`; it comes back in the `Completion`.
        public var tag: UInt64 = 0

        init(index: Int32, pixelBuffer: CVPixelBuffer) {
            self.index = index
            self.pixelBuffer = pixelBuffer
        }

        public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
        public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
        public var rowBytes: Int { CVPixelBufferGetBytesPerRow(pixelBuffer) }

        /// The bytes of the frame for the CPU, locked for the call.
        public func withBytes<Result>(_ body: (UnsafeMutableRawPointer, _ rowBytes: Int) -> Result) -> Result? {
            guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
                  let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            return body(base, rowBytes)
        }
    }

    public let frames: [Frame]
    private let backend: OutputBackend

    init(backend: OutputBackend, frames: [Frame]) {
        self.backend = backend
        self.frames = frames
    }

    public var count: Int { frames.count }

    /// A free frame, now reserved for the caller; nil when every frame is still scheduled (never a reused one).
    public func acquire() -> Frame? {
        let index = backend.poolAcquire()
        guard index >= 0, Int(index) < frames.count else { return nil }
        return frames[Int(index)]
    }

    /// Takes this particular frame again when it is free (after its completion), so that the app can schedule it as it is: MK Studio
    /// re-uses a frame whose bytes are equal, and re-queues a flushed frame. False when the frame is still scheduled or acquired.
    public func reserve(_ frame: Frame) -> Bool { backend.poolReserve(frame.index) }

    /// Gives an acquired frame back without scheduling it (a no-op for a frame in any other state). A scheduled frame is free again
    /// when its completion is delivered.
    public func recycle(_ frame: Frame) { backend.poolAbandon(frame.index) }
}

// MARK: - The held configuration of a session

/// The session's `IDeckLinkConfiguration`: a change lives in the driver only while the object is held, unless it is written.
/// Owner thread only.
public final class SessionHeldConfiguration: HeldConfiguration {
    private weak var session: OutputSession?
    private let backend: OutputBackend
    private var released = false
    private let releasesOnDeinit: Bool

    init(session: OutputSession, releasesOnDeinit: Bool) {
        self.session = session
        backend = session.backend
        self.releasesOnDeinit = releasesOnDeinit
    }

    deinit { if releasesOnDeinit { release() } }

    var isReleased: Bool { released }

    private var live: Bool { !released && (session?.isOpen ?? false) }

    @discardableResult
    public func set(_ key: DeckLinkConfigKey, _ value: DeckLinkConfigValue) -> DeckLinkResult {
        guard live else { return .deviceGone }
        guard DeckLinkConfigMapping.entry(for: key) != nil else { return .unsupported }
        return DeckLinkHRMapping.result(hr: setRaw(key, value))
    }

    /// The HRESULT of the set (BAD_STATE for a value of the wrong kind: never guessed, never sent).
    func setRaw(_ key: DeckLinkConfigKey, _ value: DeckLinkConfigValue) -> Int32 {
        guard live else { return Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE) }
        guard let entry = DeckLinkConfigMapping.entry(for: key) else { return Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED) }
        let encoded = DeckLinkConfigCodec.encode(value)
        guard encoded.kind == entry.kind else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        switch entry.kind {
        case .flag: return backend.configSetFlag(entry.id, Int32(encoded.raw))
        case .int: return backend.configSetInt(entry.id, encoded.raw)
        }
    }

    public func get(_ key: DeckLinkConfigKey) -> DeckLinkConfigValue? {
        guard live, let entry = DeckLinkConfigMapping.entry(for: key) else { return nil }
        switch entry.kind {
        case .flag:
            let read = backend.configGetFlag(entry.id)
            guard read.hr == 0 else { return nil }
            return DeckLinkConfigCodec.decode(key, raw: Int64(read.value))
        case .int:
            let read = backend.configGetInt(entry.id)
            guard read.hr == 0 else { return nil }
            return DeckLinkConfigCodec.decode(key, raw: read.value)
        }
    }

    @discardableResult
    public func writeToPreferences() -> DeckLinkResult {
        guard live else { return .deviceGone }
        return DeckLinkHRMapping.result(hr: backend.configWrite())
    }

    public func release() {
        guard !released else { return }
        released = true
        if session?.isOpen ?? false { backend.configRelease() }
    }
}

// MARK: - The callback gate

/// Checks only: tells a live session from a dead one without touching the dead one.
private final class SessionSentinel: @unchecked Sendable {
    weak var session: OutputSession?
    var readsThroughSession = false
}

/// Lock-free gate between the SDK's callback threads and `close()`. A callback enters (one atomic add), runs, and leaves (one atomic
/// subtract). `closeAndDrain` closes the gate first, then waits until no callback is inside. A callback that tries to enter afterwards
/// is turned away. The wait is skipped for the calling thread's own callback, so `close()` inside `onCompletion` cannot wait for itself.
final class CallbackGate: @unchecked Sendable {
    private let open = Atomic<Bool>(true)
    private let inside = Atomic<Int>(0)

    func enter() -> Bool {
        inside.add(1, ordering: .sequentiallyConsistent)
        guard open.load(ordering: .sequentiallyConsistent) else {
            inside.subtract(1, ordering: .sequentiallyConsistent)
            return false
        }
        pthread_setspecific(gateThreadKey, Unmanaged.passUnretained(self).toOpaque())
        return true
    }

    func leave() {
        pthread_setspecific(gateThreadKey, nil)
        inside.subtract(1, ordering: .sequentiallyConsistent)
    }

    func reopen() { open.store(true, ordering: .sequentiallyConsistent) }

    var isOpen: Bool { open.load(ordering: .sequentiallyConsistent) }

    /// True when the calling thread is inside a callback that entered this gate.
    var insideOnThisThread: Bool { pthread_getspecific(gateThreadKey) == Unmanaged.passUnretained(self).toOpaque() }

    func closeAndDrain(skipWaiting: Bool = false) {
        open.store(false, ordering: .sequentiallyConsistent)
        if skipWaiting { return }
        let own = pthread_getspecific(gateThreadKey) == Unmanaged.passUnretained(self).toOpaque() ? 1 : 0
        while inside.load(ordering: .sequentiallyConsistent) > own { usleep(50) }
    }
}

private let gateThreadKey: pthread_key_t = {
    var key = pthread_key_t()
    pthread_key_create(&key, nil)
    return key
}()
