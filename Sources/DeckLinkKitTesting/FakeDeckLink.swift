import DeckLinkKit
import Foundation

// FakeDeckLink (T08b): a simulation of the DeckLink devices that behaves like the Monitor 3G / Recorder 3G measured in M0
// (docs/measurements/M0-verdict.md). No hardware, no threads, no timers: a manual clock is advanced tick by tick by the
// caller, and everything (completions, input frames, callbacks) happens inside `advance(ticks:)`.
//
// Model of time. One tick is one frame period of the mode that was enabled first (`tickMicroseconds`, 20 ms for 1080p50);
// all devices of one host run at that rate. The card shows exactly one frame per tick, at its scheduled stream time:
//   - slot s is the tick at stream time s x frameDuration. `slotNow` is the slot the next tick shows.
//   - a frame scheduled for a slot that has not passed and is free is shown there and completes `completed`;
//   - a frame scheduled for a slot that has already passed is shown at the next free slot and completes `late`;
//   - a frame scheduled for a slot that is still ahead but already has a frame completes `dropped` and is never shown;
//   - a slot with nothing queued repeats the previous picture, and no completion happens for it.
// Completions are delivered to the owner at the end of the tick, after `slotNow` moved on, so an owner that schedules in its
// completion callback is scheduling for the slot after the next one at the earliest when it keeps the preroll lead.
// `stall(owner:ticks:)` models the owner's thread being blocked: its completion callbacks of the next `ticks` ticks are held back and
// all arrive together at the end of the tick after. M0 §12 (once late, always late) follows from this model, it is not coded.

/// The manual clock. Microseconds since the host was made.
public final class FakeClock {
    public private(set) var microseconds: Int64 = 0
    fileprivate func advance(by delta: Int64) { microseconds += delta }
}

/// What a monitor on the cable would see in one tick.
public enum FakeOnAir: Equatable, Sendable {
    case noSignal
    case black
    case frame(owner: String, sequence: Int)
}

/// How the owning process ends (M0 §1).
public enum FakeProcessEnd: Sendable {
    /// Quit in order: the configurations are released, the output disabled.
    case orderly
    /// `_exit` while scheduled: nothing is released.
    case exit
    /// SIGKILL: nothing is released.
    case kill
}

public struct FakePreferenceWrite: Equatable, Sendable {
    public let owner: String
    /// Every key's driver value at the time of the write.
    public let values: [DeckLinkConfigKey: DeckLinkConfigValue]
}

public struct FakeCompletion: Equatable, Sendable {
    public let tick: Int
    public let sequence: Int
    public let result: DeckLinkFrameResult
}

public final class FakeDeckLinkHost {
    public let clock = FakeClock()
    public private(set) var tickCount = 0
    /// Length of one tick; set from the first mode that is enabled (20 000 us for 50 frames/s).
    public private(set) var tickMicroseconds: Int64 = 20_000
    /// Called when a device is plugged in again (`IDeckLinkDiscovery::DeckLinkDeviceArrived`).
    public var arrivalObservers: [(DeviceCapabilities) -> Void] = []
    /// Time an input needs to lock after it was enabled with a signal present (M0 §8: 0.37 to 0.70 s).
    public var inputLockMicroseconds: Int64 = 500_000

    private var cards: [Int64: FakeCard] = [:]
    private var views: [ViewKey: FakeDeckLinkDevice] = [:]
    private var stalls: [String: Int] = [:]
    private var rateFixed = false
    private var callLog: [(owner: String, name: String)] = []

    struct ViewKey: Hashable {
        let persistentID: Int64
        let owner: String
    }

    public init(devices: [DeviceCapabilities]) {
        for capabilities in devices {
            cards[capabilities.ref.persistentID] = FakeCard(capabilities: capabilities)
        }
    }

    /// The device as the process `owner` sees it. The same object comes back for the same owner and device until the owner ends.
    /// A view is a handle by PersistentID: it keeps working after the device was unplugged and plugged in again.
    public func device(persistentID: Int64, owner: String) -> FakeDeckLinkDevice? {
        guard cards[persistentID] != nil else { return nil }
        let key = ViewKey(persistentID: persistentID, owner: owner)
        if let existing = views[key] { return existing }
        let view = FakeDeckLinkDevice(host: self, persistentID: persistentID, owner: owner)
        views[key] = view
        return view
    }

    // MARK: Clock

    /// Advances the world by `ticks` frame periods, one at a time. Callbacks to owners happen inside.
    public func advance(ticks: Int = 1) {
        for _ in 0..<ticks {
            tickCount += 1
            let ordered = cards.keys.sorted().compactMap { cards[$0] }
            var inputEvents: [(FakeCard, [FakeCard.InputEvent])] = []
            for card in ordered {
                card.tickOutput(tick: tickCount)
                inputEvents.append((card, card.tickInput()))
            }
            clock.advance(by: tickMicroseconds)

            let blocked = Set(stalls.filter { $0.value > 0 }.keys)
            for key in Array(stalls.keys) where (stalls[key] ?? 0) > 0 { stalls[key]! -= 1 }

            for card in ordered { deliverCompletions(card, blocked: blocked) }
            for (card, events) in inputEvents { deliverInput(card, events) }
        }
    }

    private func deliverCompletions(_ card: FakeCard, blocked: Set<String>) {
        let pending = card.mailbox
        card.mailbox = []
        var kept: [FakeCard.Pending] = []
        for entry in pending {
            if blocked.contains(entry.owner) {
                kept.append(entry)
                continue
            }
            guard let view = views[ViewKey(persistentID: card.persistentID, owner: entry.owner)], view.alive else { continue }
            card.completionLog[entry.owner, default: []].append(
                FakeCompletion(tick: tickCount, sequence: entry.sequence, result: entry.result))
            view.delegate?.frameCompleted(sequence: entry.sequence, result: entry.result)
        }
        card.mailbox = kept + card.mailbox
    }

    private func deliverInput(_ card: FakeCard, _ events: [FakeCard.InputEvent]) {
        guard let owner = card.inputOwner,
              let view = views[ViewKey(persistentID: card.persistentID, owner: owner)], view.alive else { return }
        for event in events {
            switch event {
            case .formatChanged(let mode): view.delegate?.inputFormatChanged(mode: mode)
            case .frame(let frame): view.delegate?.inputFrame(frame)
            }
        }
    }

    fileprivate func fixRate(frameDuration: Int64, timeScale: Int64) {
        guard !rateFixed, timeScale > 0, frameDuration > 0 else { return }
        rateFixed = true
        tickMicroseconds = 1_000_000 * frameDuration / timeScale
    }

    fileprivate func log(owner: String, _ name: String) { callLog.append((owner, name)) }

    fileprivate func card(_ persistentID: Int64) -> FakeCard? { cards[persistentID] }

    // MARK: Faults

    /// The owner process ends. After this its devices answer nothing and its callbacks are gone.
    ///
    /// Measured in M2-smoke §1, finding 4: on an orderly end (stop playback, disable output, release the held configuration) a
    /// held, unwritten idle setting has no effect. The released value reverts to the stored one and what stays on air follows the
    /// STORED setting; if the two differed, the driver dropped the signal for about 0.45 s on the way (recorded as the event
    /// "signal gap on reconfigure"). M0 measured held black with SIGKILL only (black after 2 frames); that stays as modelled.
    /// UNVERIFIED (cause: the idle revert or the connector revert; T16 on the card decides). CAUSE NOT PROVEN: the same ~0.45 s gap was also seen at START (M2-smoke §3, finding 5), where only the held connector
    /// changes (stored 0x3 -> SDI). The connector revert, not the idle revert, may be what drops the signal. The fake ties the gap
    /// to the idle revert only; T16 on the card decides, and this model follows.
    public func endOwner(_ owner: String, how: FakeProcessEnd) {
        for card in cards.values {
            for held in card.held where held.owner == owner {
                if how == .orderly { held.release() } else { held.markDead() }
            }
            card.held.removeAll { $0.owner == owner }
            if card.outputOwner == owner { card.releaseOutput() }
            if card.inputOwner == owner { card.stopInput() }
            card.mailbox.removeAll { $0.owner == owner }
        }
        for (key, view) in views where key.owner == owner {
            view.alive = false
            view.delegate = nil
            views[key] = nil
        }
        stalls[owner] = nil
    }

    /// The owner's thread is blocked: its completion callbacks of the next `ticks` ticks arrive together one tick after the last.
    public func stall(owner: String, ticks: Int) { stalls[owner] = ticks }

    /// Thunderbolt cable out. Owners get `deviceRemoved`; every handle and held configuration is dead.
    public func unplug(persistentID: Int64) {
        guard let card = cards[persistentID], card.present else { return }
        card.present = false
        let affected = views.filter { $0.key.persistentID == persistentID }.map(\.value)
        for held in card.held { held.markDead() }
        card.held = []
        card.resetRuntime()
        for view in affected { view.delegate?.deviceRemoved() }
    }

    /// Cable in again: a new device instance, which starts from the stored (preferences) values.
    public func replug(persistentID: Int64) {
        guard let card = cards[persistentID], !card.present else { return }
        card.present = true
        card.driver = card.stored
        card.resetRuntime()
        card.current = .noSignal
        for observer in arrivalObservers { observer(card.capabilities) }
    }

    /// Desktop Video is changing the device profile. With `forced` the streams are stopped by the driver after the callbacks.
    public func profileChange(persistentID: Int64, forced: Bool) {
        guard let card = cards[persistentID], card.present else { return }
        let affected = views.filter { $0.key.persistentID == persistentID }.map(\.value)
        for view in affected { view.delegate?.profileChanging(streamsWillBeForcedToStop: forced) }
        if forced {
            for held in card.held { held.markDead() }
            card.held = []
            if card.outputOwner != nil { card.releaseOutput() }
            if card.inputOwner != nil { card.stopInput() }
        }
    }

    /// The new profile is active: new capabilities, driver values back to the stored ones.
    public func profileActivate(persistentID: Int64, capabilities: DeviceCapabilities) {
        guard let card = cards[persistentID], card.present else { return }
        card.capabilities = capabilities
        card.driver = card.stored
        let affected = views.filter { $0.key.persistentID == persistentID }.map(\.value)
        for view in affected { view.delegate?.profileActivated(capabilities: capabilities) }
    }

    /// M0 §8: from now on the input reports `noInputSource` for every frame until it is disabled (and enabled again).
    public func inputNeverLocksUntilReenabled(persistentID: Int64) { cards[persistentID]?.stuck = true }

    /// The signal on the input cable changes to `mode`. With format detection the owner gets `inputFormatChanged`.
    public func inputFormatChange(persistentID: Int64, to mode: String) {
        guard let card = cards[persistentID] else { return }
        card.inputSignal?.mode = mode
        card.formatNotified = false
        card.lockProgress = 0
    }

    /// What arrives on the input cable (default SDI, Hp50).
    public func setInputSignal(persistentID: Int64, connector: VideoConnector, mode: String) {
        cards[persistentID]?.inputSignal = (connector, mode)
    }

    // MARK: Observation

    /// What was on air in every tick since the host was made.
    public func onAirHistory(persistentID: Int64) -> [FakeOnAir] { cards[persistentID]?.history ?? [] }
    public func onAirNow(persistentID: Int64) -> FakeOnAir? { cards[persistentID]?.history.last }

    /// The value in the driver (what is on the cable) and the stored one (what Desktop Video preferences say).
    public func driverValue(persistentID: Int64, _ key: DeckLinkConfigKey) -> DeckLinkConfigValue? { cards[persistentID]?.driver[key] }
    public func storedValue(persistentID: Int64, _ key: DeckLinkConfigKey) -> DeckLinkConfigValue? { cards[persistentID]?.stored[key] }

    /// What the fake recorded for a card, in order (for example `FakeCard.signalGapEvent`).
    public func events(persistentID: Int64) -> [String] { cards[persistentID]?.events ?? [] }

    /// Make the card report a bit set for `key` from now on, as the Monitor 3G does for the connection (0x3 = SDI + HDMI).
    /// What Desktop Video stores for `key` (the preferences), as another application may have set it. The driver follows.
    public func setStoredValue(persistentID: Int64, _ key: DeckLinkConfigKey, _ value: DeckLinkConfigValue) {
        cards[persistentID]?.stored[key] = value
        cards[persistentID]?.driver[key] = value
    }

    public func reportOutputMode(persistentID: Int64, _ mode: String?) { cards[persistentID]?.reportedOutputMode = mode }

    /// Make the card report `value` for `key` from now on (for example the other SDI level), whatever the driver holds.
    public func report(persistentID: Int64, _ key: DeckLinkConfigKey, _ value: DeckLinkConfigValue?) {
        cards[persistentID]?.reported[key] = value
    }

    public func reportConnectors(persistentID: Int64, _ key: DeckLinkConfigKey, _ set: Set<VideoConnector>) {
        cards[persistentID]?.reported[key] = .connectors(set)
    }

    public func preferenceWrites(persistentID: Int64) -> [FakePreferenceWrite] { cards[persistentID]?.prefWrites ?? [] }

    /// Completions as the owner saw them (held back ones appear when they arrive).
    public func completions(persistentID: Int64, owner: String) -> [FakeCompletion] { cards[persistentID]?.completionLog[owner] ?? [] }

    /// Whether, for each tick that an input was running, a frame with a signal was delivered.
    public func inputSignalHistory(persistentID: Int64) -> [Bool] { cards[persistentID]?.inputHistory ?? [] }

    /// How often `owner` called the device method `name` ("enableOutput", "scheduleFrame", ...).
    public func callCount(owner: String, _ name: String) -> Int { callLog.filter { $0.owner == owner && $0.name == name }.count }

    /// Number of held configurations that are still alive on the device.
    public func heldConfigurationCount(persistentID: Int64) -> Int { cards[persistentID]?.held.count ?? 0 }
}

// MARK: - The simulated card

final class FakeCard {
    enum OutputPhase {
        case off, enabled, playing
        /// The owner is gone; `ticks` ticks have passed since, `held` is the picture the card keeps.
        case released(ticks: Int, held: FakeOnAir)
    }

    struct Queued {
        let owner: String
        let sequence: Int
        let late: Bool
    }

    struct Pending {
        let owner: String
        let sequence: Int
        let result: DeckLinkFrameResult
    }

    enum InputEvent {
        case formatChanged(String)
        case frame(DeckLinkInputFrame)
    }

    let persistentID: Int64
    var capabilities: DeviceCapabilities
    var present = true
    var stored: [DeckLinkConfigKey: DeckLinkConfigValue]
    var driver: [DeckLinkConfigKey: DeckLinkConfigValue]
    var held: [FakeHeldConfiguration] = []
    var prefWrites: [FakePreferenceWrite] = []
    /// Values the card reports instead of the driver value (a bit set for a connection key).
    var reported: [DeckLinkConfigKey: DeckLinkConfigValue] = [:]
    /// T50: the output mode the card reports instead of the enabled one.
    var reportedOutputMode: String?
    /// Things worth asserting on later (M2-smoke finding 4).
    var events: [String] = []
    static let signalGapEvent = "signal gap on reconfigure"
    /// M2-smoke finding 4: about 0.45 s, 22 ticks of 20 ms.
    static let signalGapTicks = 22
    var gapRemaining = 0

    // Output
    var outputOwner: String?
    var phase: OutputPhase = .off
    var mode: String?
    var frameDuration: Int64 = 1
    var slotNow = 0
    var queue: [Int: Queued] = [:]
    var mailbox: [Pending] = []
    var current: FakeOnAir = .noSignal
    var history: [FakeOnAir] = []
    var completionLog: [String: [FakeCompletion]] = [:]

    // Input
    var inputOwner: String?
    var inputEnabledMode: String?
    var inputDetection = false
    var inputRunning = false
    var lockProgress = 0
    var lockTicksNeeded = 25
    var stuck = false
    var formatNotified = false
    var inputSignal: (connector: VideoConnector, mode: String)?
    var inputHistory: [Bool] = []

    init(capabilities: DeviceCapabilities) {
        persistentID = capabilities.ref.persistentID
        self.capabilities = capabilities
        // Deliberately different from what an app asks for, so that a value that was not set shows.
        let defaults: [DeckLinkConfigKey: DeckLinkConfigValue] = [
            .videoOutputConnection: .connector(capabilities.outputConnectors.sorted().last ?? .hdmi),
            .videoInputConnection: .connector(capabilities.inputConnectors.sorted().last ?? .hdmi),
            .smpteLevelAOutput: .flag(capabilities.supportsLevelA),
            .idleOperation: .idle(.lastFrame),
            .output1080pAsPsF: .flag(true),
            .sdiOutputLinkConfiguration: .link(.single),
            .quadLinkSquareDivisionSplit: .flag(false),
            .videoOutputConversionMode: .conversion(.letterbox),
        ]
        stored = defaults
        driver = defaults
        if capabilities.canInput {
            inputSignal = (capabilities.inputConnectors.contains(.sdi) ? .sdi : (capabilities.inputConnectors.sorted().first ?? .sdi), "Hp50")
        }
    }

    /// Everything a new device instance forgets: owners, queues, handles. Stored values and history stay.
    func resetRuntime() {
        outputOwner = nil
        phase = .off
        queue = [:]
        mailbox = []
        inputOwner = nil
        inputRunning = false
        inputEnabledMode = nil
        stuck = false
        lockProgress = 0
    }

    var isOutputOff: Bool { if case .off = phase { return true } else { return false } }

    var isBusy: DeckLinkBusy {
        guard present else { return .none }
        switch (outputOwner != nil, inputOwner != nil) {
        case (true, true): return .both
        case (true, false): return .playback
        case (false, true): return .capture
        case (false, false): return .none
        }
    }

    // MARK: Output

    func tickOutput(tick: Int) {
        switch phase {
        case .playing:
            if let q = queue.removeValue(forKey: slotNow) {
                current = .frame(owner: q.owner, sequence: q.sequence)
                mailbox.append(Pending(owner: q.owner, sequence: q.sequence, result: q.late ? .late : .completed))
            }
            slotNow += 1
        case .released(let ticks, let held):
            let n = ticks + 1
            // M0 §1: held idle black gives black after 2 frames; last frame keeps the prerolled picture.
            if driver[.idleOperation] == .idle(.black), n >= 3 {
                current = .black
            } else {
                current = held
            }
            phase = .released(ticks: n, held: held)
        case .enabled, .off:
            break
        }
        let gap = gapRemaining > 0
        if gap { gapRemaining -= 1 }
        history.append(present && !gap ? current : .noSignal)
    }

    /// The driver reconfigured under a running or just released output: the signal drops, then the setting in force returns.
    func signalGap() {
        events.append(FakeCard.signalGapEvent)
        gapRemaining = FakeCard.signalGapTicks
    }

    /// The owner of the output is gone (disabled, ended or forced off): the queue is flushed, the picture the card keeps is the last
    /// frame that was scheduled (prerolled), not the last one shown (M0 §1).
    func releaseOutput() {
        let lastScheduled = queue.keys.max().flatMap { queue[$0] }
        let held: FakeOnAir = lastScheduled.map { .frame(owner: $0.owner, sequence: $0.sequence) } ?? current
        queue = [:]
        outputOwner = nil
        phase = .released(ticks: 0, held: held)
    }

    /// Where the frame wanted at `slot` goes. See the model of time at the top of this file.
    func place(owner: String, sequence: Int, slot: Int) {
        if slot >= slotNow {
            if queue[slot] == nil {
                queue[slot] = Queued(owner: owner, sequence: sequence, late: false)
            } else {
                mailbox.append(Pending(owner: owner, sequence: sequence, result: .dropped))
            }
        } else {
            var free = slotNow
            while queue[free] != nil { free += 1 }
            queue[free] = Queued(owner: owner, sequence: sequence, late: true)
        }
    }

    // MARK: Input

    func tickInput() -> [InputEvent] {
        guard inputOwner != nil, inputRunning else { return [] }
        var events: [InputEvent] = []
        var locked = false
        if let signal = inputSignal, present, driver[.videoInputConnection] == .connector(signal.connector), !stuck {
            if lockProgress < lockTicksNeeded {
                lockProgress += 1
            } else if inputEnabledMode == signal.mode {
                locked = true
            } else if inputDetection, !formatNotified {
                formatNotified = true
                events.append(.formatChanged(signal.mode))
            }
        }
        inputHistory.append(locked)
        events.append(.frame(DeckLinkInputFrame(hasSignal: locked, mode: locked ? inputSignal?.mode : nil)))
        return events
    }

    func stopInput() {
        inputOwner = nil
        inputRunning = false
        inputEnabledMode = nil
        lockProgress = 0
        stuck = false
    }
}

// MARK: - Held configuration

final class FakeHeldConfiguration: HeldConfiguration {
    fileprivate let card: FakeCard
    let owner: String
    private var touched: Set<DeckLinkConfigKey> = []
    private var finished = false

    fileprivate init(card: FakeCard, owner: String) {
        self.card = card
        self.owner = owner
    }

    func set(_ key: DeckLinkConfigKey, _ value: DeckLinkConfigValue) -> DeckLinkResult {
        guard !finished, card.present else { return .deviceGone }
        let caps = card.capabilities
        switch (key, value) {
        case (.smpteLevelAOutput, .flag(true)) where !caps.supportsLevelA: return .unsupported
        case (.videoOutputConnection, .connector(let c)) where !caps.outputConnectors.contains(c): return .unsupported
        case (.videoInputConnection, .connector(let c)) where !caps.inputConnectors.contains(c): return .unsupported
        case (.sdiOutputLinkConfiguration, .link(.dual)) where !caps.supportsDualLink: return .unsupported
        case (.sdiOutputLinkConfiguration, .link(.quad)) where !caps.supportsQuadLink: return .unsupported
        case (.idleOperation, _) where !caps.supportsIdleOutput: return .unsupported
        default: break
        }
        card.driver[key] = value
        touched.insert(key)
        return .ok
    }

    func get(_ key: DeckLinkConfigKey) -> DeckLinkConfigValue? {
        guard !finished, card.present else { return nil }
        return card.reported[key] ?? card.driver[key]
    }

    func writeToPreferences() -> DeckLinkResult {
        guard !finished, card.present else { return .deviceGone }
        // A write stores the values the written configuration holds, i.e. the driver's current values. T24, M6: a held configuration
        // that set our connector and level stores them; a FRESH configuration opened after the held one was released holds the stored
        // values (the release reverted the driver to them) plus whatever it set, so it stores the idle operation alone.
        card.stored = card.driver
        card.prefWrites.append(FakePreferenceWrite(owner: owner, values: card.driver))
        return .ok
    }

    func release() {
        guard !finished else { return }
        finished = true
        if card.present {
            // A held idle setting that differs from the stored one is dropped here: the stored one wins, and the driver
            // drops the signal while it switches (M2-smoke §1, finding 4).
            let reverts = touched.contains(.idleOperation) && card.driver[.idleOperation] != card.stored[.idleOperation]
            for key in touched { card.driver[key] = card.stored[key] }
            if reverts, !card.isOutputOff { card.signalGap() }
        }
        card.held.removeAll { $0 === self }
    }

    /// The process died while holding: the driver keeps what was set (M0 §2).
    func markDead() { finished = true }
}

// MARK: - One owner's view of one device

public final class FakeDeckLinkDevice: DeckLinkDevice {
    private unowned let host: FakeDeckLinkHost
    public let persistentID: Int64
    public let owner: String
    fileprivate var alive = true
    public weak var delegate: DeckLinkDeviceDelegate?

    fileprivate init(host: FakeDeckLinkHost, persistentID: Int64, owner: String) {
        self.host = host
        self.persistentID = persistentID
        self.owner = owner
    }

    private var card: FakeCard { host.card(persistentID)! }

    /// nil result when this call cannot happen at all.
    private func enter(_ name: String) -> DeckLinkResult? {
        host.log(owner: owner, name)
        if !alive { return .failed(hr: 0x8000_4005) }
        if !card.present { return .deviceGone }
        return nil
    }

    public var capabilities: DeviceCapabilities { card.capabilities }

    public func busy() -> DeckLinkBusy {
        host.log(owner: owner, "busy")
        return card.isBusy
    }

    public func openConfiguration() -> HeldConfiguration? {
        guard enter("openConfiguration") == nil else { return nil }
        let held = FakeHeldConfiguration(card: card, owner: owner)
        card.held.append(held)
        return held
    }

    public func enableOutput(mode: String, pixelFormat: String) -> DeckLinkResult {
        if let early = enter("enableOutput") { return early }
        let card = card
        if let current = card.outputOwner, current != owner { return .busy(hr: DeckLinkResult.accessDenied) }
        guard let capability = card.capabilities.outputMode(mode), case .connector(let connector)? = card.driver[.videoOutputConnection],
              card.capabilities.supportsOutput(mode: mode, on: connector) else { return .unsupported }
        host.fixRate(frameDuration: capability.frameDuration, timeScale: capability.timeScale)
        card.outputOwner = owner
        card.phase = .enabled
        card.mode = mode
        card.frameDuration = capability.frameDuration
        card.slotNow = 0
        card.queue = [:]
        if case .noSignal = card.current { card.current = .black }
        return .ok
    }

    public func currentOutputMode() -> String? {
        host.log(owner: owner, "currentOutputMode")
        let card = card
        guard alive, card.present, card.outputOwner == owner else { return nil }
        if case .off = card.phase { return nil }
        return card.reportedOutputMode ?? card.mode
    }

    public func scheduleFrame(sequence: Int, displayTime: Int64) -> DeckLinkResult {
        if let early = enter("scheduleFrame") { return early }
        let card = card
        guard card.outputOwner == owner else { return .failed(hr: DeckLinkResult.accessDenied) }
        switch card.phase {
        case .enabled, .playing: break
        default: return .failed(hr: 0x8000_4005)
        }
        card.place(owner: owner, sequence: sequence, slot: Int(displayTime / card.frameDuration))
        return .ok
    }

    public func startPlayback(at time: Int64) -> DeckLinkResult {
        if let early = enter("startPlayback") { return early }
        let card = card
        guard card.outputOwner == owner, case .enabled = card.phase else { return .failed(hr: 0x8000_4005) }
        card.slotNow = Int(time / card.frameDuration)
        card.phase = .playing
        return .ok
    }

    public func scheduledStreamTime() -> Int64 {
        host.log(owner: owner, "scheduledStreamTime")
        let card = card
        return Int64(card.slotNow) * card.frameDuration
    }

    public func stopPlayback() -> DeckLinkResult {
        if let early = enter("stopPlayback") { return early }
        let card = card
        guard card.outputOwner == owner else { return .failed(hr: DeckLinkResult.accessDenied) }
        if case .playing = card.phase {
            card.queue = [:]
            card.mailbox.removeAll { $0.owner == owner }
            card.phase = .enabled
        }
        return .ok
    }

    public func disableOutput() -> DeckLinkResult {
        if let early = enter("disableOutput") { return early }
        let card = card
        guard card.outputOwner == owner else { return .ok }
        card.releaseOutput()
        return .ok
    }

    public func enableInput(mode: String, pixelFormat: String, formatDetection: Bool) -> DeckLinkResult {
        if let early = enter("enableInput") { return early }
        let card = card
        guard card.capabilities.canInput else { return .unsupported }
        if let current = card.inputOwner, current != owner { return .busy(hr: DeckLinkResult.accessDenied) }
        guard let capability = card.capabilities.inputMode(mode) else { return .unsupported }
        host.fixRate(frameDuration: capability.frameDuration, timeScale: capability.timeScale)
        card.inputOwner = owner
        card.inputEnabledMode = mode
        card.inputDetection = formatDetection
        card.inputRunning = false
        card.lockProgress = 0
        card.formatNotified = false
        card.lockTicksNeeded = Int((host.inputLockMicroseconds + host.tickMicroseconds - 1) / host.tickMicroseconds)
        return .ok
    }

    public func startInput() -> DeckLinkResult {
        if let early = enter("startInput") { return early }
        guard card.inputOwner == owner else { return .failed(hr: 0x8000_4005) }
        card.inputRunning = true
        return .ok
    }

    public func pauseInput() -> DeckLinkResult {
        if let early = enter("pauseInput") { return early }
        guard card.inputOwner == owner else { return .failed(hr: 0x8000_4005) }
        card.inputRunning = false
        return .ok
    }

    public func flushInput() -> DeckLinkResult {
        if let early = enter("flushInput") { return early }
        return card.inputOwner == owner ? .ok : .failed(hr: 0x8000_4005)
    }

    public func disableInput() -> DeckLinkResult {
        if let early = enter("disableInput") { return early }
        if card.inputOwner == owner { card.stopInput() }
        return .ok
    }
}
