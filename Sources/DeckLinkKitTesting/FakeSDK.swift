import CoreVideo
import DeckLinkKit
import DeckLinkKitCore
import Foundation
import Synchronization

// The fake SDK: stands in for layer 0 (`OutputBackend`) with the same callbacks and the same thread model. A fake SDK thread delivers the
// completions, the removal and the profile callbacks, so the kit's checks run the REAL OutputSession, gate, watchdog and guard against
// the behaviours measured on the cards (docs/SDI-GUIDE.md): healthy, no completions at all, completions that stop, flushed frames and a
// removal, a busy output, a profile change, an ID that reads 0 on removal, and a call that fails.
//
// The tick-driven `FakeDeckLinkHost` (FakeDeckLink.swift) is the older fake, one level up, that MK Wall's checks use. This one has real
// threads and real time on purpose: the gate and the deadline thread are what it proves.

/// A manual host clock for the judge and the guard's tick mode.
public final class ManualHostClock: @unchecked Sendable {
    private let value = Atomic<UInt64>(1_000)
    public let ticksPerSecond: Double = 1_000_000_000
    public init() {}
    public var now: UInt64 { value.load(ordering: .relaxed) }
    public func advance(by duration: Duration) {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        value.add(UInt64(seconds * ticksPerSecond), ordering: .relaxed)
    }
    public var hostClock: KitClock { KitClock(now: { [self] in now }, ticksPerSecond: ticksPerSecond) }
}

/// One invented card. `capabilities` come from the synthetic snapshot with this identity.
public struct FakeDevice: @unchecked Sendable {
    public var capabilities: DeviceCapabilities
    public var snapshot: Data

    public var persistentID: Int64 { capabilities.ref.persistentID }

    /// Round 21: a fake device from a decoded one-device snapshot (e.g. the bridge's busy fixtures).
    public init(capabilities: DeviceCapabilities, snapshot: Data) {
        self.capabilities = capabilities
        self.snapshot = snapshot
    }

    /// A one-device snapshot with this identity (PersistentID 0 is allowed: some models answer 0).
    public static func synthetic(persistentID: Int64, modelName: String = "UltraStudio Monitor 3G",
                                 displayName: String = "UltraStudio Monitor 3G", externalKeying: Bool = false,
                                 keyablePixelFormats: [String] = ["BGRA"]) -> FakeDevice {
        guard let raw = DeckLinkSnapshotParsing.take(DLKEngineDeviceSnapshotSyntheticJSON()),
              var root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              var devices = root["devices"] as? [[String: Any]], var device = devices.first,
              var identity = device["identity"] as? [String: Any],
              var attributes = device["attributes"] as? [String: Any] else {
            fatalError("the synthetic snapshot of the engine cannot be read")
        }
        identity["persistentID"] = ["ok": true, "value": persistentID]
        identity["modelName"] = ["ok": true, "value": modelName]
        identity["displayName"] = ["ok": true, "value": displayName]
        device["identity"] = identity
        attributes["BMDDeckLinkVideoOutputConnections"] = ["ok": true, "value": 3]
        attributes["BMDDeckLinkMaximumAudioChannels"] = ["ok": true, "value": 16]
        if externalKeying {
            // v0.1.5: a keying card (UltraStudio HD Mini): the keyer attributes, and Hp50 keys in BGRA on SDI.
            attributes["BMDDeckLinkSupportsExternalKeying"] = ["ok": true, "value": true]
            attributes["BMDDeckLinkSupportsInternalKeying"] = ["ok": true, "value": true]
            attributes["BMDDeckLinkSupportsSMPTELevelAOutput"] = ["ok": true, "value": true]   // 3G-SDI: Level A or B
            // device.output = {ok, value: {displayModes: {ok, value: [mode]}}}
            if var output = device["output"] as? [String: Any], var side = output["value"] as? [String: Any],
               var modes = side["displayModes"] as? [String: Any], var list = modes["value"] as? [[String: Any]] {
                for index in list.indices {
                    var support = list[index]["support"] as? [[String: Any]] ?? []
                    support.append(["connection": "SDI", "connectionBit": 1, "pixelFormat": "BGRA", "flagsRequested": 0,
                                    "hr": "0x00000000", "supported": true, "actualMode": list[index]["fourCC"] ?? "Hp50"])
                    for format in ["BGRA", "2vuy"] {   // the keying probe: yes only for `keyablePixelFormats`
                        support.append(["connection": "SDI", "connectionBit": 1, "pixelFormat": format, "flagsRequested": 1,
                                        "hr": "0x00000000", "supported": keyablePixelFormats.contains(format),
                                        "actualMode": list[index]["fourCC"] ?? "Hp50"])
                    }
                    list[index]["support"] = support
                }
                modes["value"] = list
                side["displayModes"] = modes
                output["value"] = side
                device["output"] = output
            }
        }
        device["attributes"] = attributes
        devices[0] = device
        root["devices"] = devices
        let data = try! JSONSerialization.data(withJSONObject: root)
        let capabilities = DeckLinkSnapshotParsing.capabilities(fromJSON: data)
        guard let first = capabilities.first else { fatalError("the edited synthetic snapshot has no usable device") }
        return FakeDevice(capabilities: first, snapshot: data)
    }
}

public final class FakeDeckLink: OutputBackendFactory, @unchecked Sendable {
    public enum Scenario: Sendable, Equatable {
        /// A completion per frame period, as the card does.
        case healthy
        /// Every call says S_OK and not one completion ever comes (the stuck driver).
        case neverCompletes
        /// `n` completions, then silence.
        case stopsAfter(Int)
        /// `n` completions, then every pending frame comes back flushed, schedules fail with 0x80000008 and the device is removed.
        case flushesThenRemoved(after: Int)
        /// EnableVideoOutput answers E_ACCESSDENIED: another owner has the output.
        case busy
        /// After `n` completions the profile changes (changing, then activated).
        case profileChange(after: Int)
        /// The discovery reports a removal with PersistentID 0 (see `FakeDiscovery`).
        case idZeroOnRemoval
        /// The named SDK call (for example "ScheduleVideoFrame", "EnableVideoOutput", "StartScheduledPlayback") answers this HRESULT.
        case failsCall(String, Int32)
    }

    private let lock = NSLock()
    private var devices: [Int64: FakeDevice]
    private var scenarios: [Int64: Scenario] = [:]
    public var defaultScenario: Scenario = .healthy
    /// True (default): releasing the output waits for a callback in flight, as the Objective-C++ bridge does. False models a raw SDK whose
    /// clear-callback and release calls return while a callback is still running: then only the session's gate protects the app.
    public var sdkWaitsForCallbacks = true
    /// True (default): a completed slot is free again before the completion callback is called, as the Objective-C++ bridge does
    /// (`pool->complete(index)` under the pool mutex, then the callback). False models a bridge that frees it only when the app acknowledges
    /// (`FakeOutputBackend.freeSlot`): a completion that the Swift gate drops then leaks its slot.
    public var freesSlotBeforeCallback = true
    /// True (default): an unplugged device announces `deviceRemoved` to its open output. False models Desktop Video 16.5 over Thunderbolt
    /// (measured on the UltraStudio Monitor 3G, 2026-11-22): the pending frames come back flushed and nothing else is said.
    public var announcesRemoval = true
    public let framePeriod: Duration
    private var openedBackends: [FakeOutputBackend] = []
    private var storedConfig: [Int64: [UInt32: Int64]] = [:]
    public private(set) var openCount = 0

    public init(devices: [FakeDevice], framePeriod: Duration = .milliseconds(10)) {
        self.devices = Dictionary(uniqueKeysWithValues: devices.map { ($0.persistentID, $0) })
        self.framePeriod = framePeriod
    }

    public func setScenario(_ scenario: Scenario, for persistentID: Int64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let persistentID { scenarios[persistentID] = scenario } else { defaultScenario = scenario }
    }

    func scenario(for persistentID: Int64) -> Scenario {
        lock.lock()
        defer { lock.unlock() }
        return scenarios[persistentID] ?? defaultScenario
    }

    public func plug(_ device: FakeDevice) {
        lock.lock()
        devices[device.persistentID] = device
        lock.unlock()
    }

    public func unplug(persistentID: Int64) {
        lock.lock()
        devices[persistentID] = nil
        let affected = openedBackends.filter { $0.persistentID == persistentID }
        lock.unlock()
        for backend in affected { backend.deviceWentAway() }
    }

    public var backends: [FakeOutputBackend] {
        lock.lock()
        defer { lock.unlock() }
        return openedBackends
    }

    /// The stored (Desktop Video) value of a setting of a device, by SDK id. What `configWrite` stored.
    public func stored(_ persistentID: Int64, id: UInt32) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return storedConfig[persistentID]?[id]
    }

    func storedSnapshot(_ persistentID: Int64) -> [UInt32: Int64] {
        lock.lock()
        defer { lock.unlock() }
        return storedConfig[persistentID] ?? FakeDeckLink.defaults
    }

    func store(_ persistentID: Int64, _ values: [UInt32: Int64]) {
        lock.lock()
        storedConfig[persistentID] = values
        lock.unlock()
    }

    public func setStored(_ persistentID: Int64, id: UInt32, value: Int64) {
        lock.lock()
        var values = storedConfig[persistentID] ?? FakeDeckLink.defaults
        values[id] = value
        storedConfig[persistentID] = values
        lock.unlock()
    }

    /// Deliberately not what an app asks for, so a value that was not set shows (the older fake does the same).
    static let defaults: [UInt32: Int64] = [
        0x766F_636E: 1 << 1,        // videoOutputConnection: HDMI
        0x736D_7461: 0,             // SMPTE Level A output: off (Level B)
        0x766F_696F: 0x6C61_6661,   // idle operation: last frame
    ]

    // MARK: OutputBackendFactory

    public func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) {
        lock.lock()
        guard devices[persistentID] != nil else {
            lock.unlock()
            return (nil, Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE))
        }
        let backend = FakeOutputBackend(owner: self, persistentID: persistentID, device: devices[persistentID]!)
        openedBackends.append(backend)
        openCount += 1
        lock.unlock()
        return (backend, 0)
    }

    public func attachedDevices() -> [DeviceCapabilities] {
        lock.lock()
        defer { lock.unlock() }
        return devices.values.map(\.capabilities)
    }

    /// Round 11: the ID-0 open (an ID-0 card opens only through identity open). The fake holds at most one device per ID, so the ID-0
    /// device opens when its model and display name equal the request code unit by code unit; anything else is MKDL_E_NO_DEVICE.
    /// Round 12: an ID-0 device whose display name was not read is unresolved, as in the C selector: MKDL_E_ENUMERATION_FAILED.
    public func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? {
        lock.lock()
        if let device = devices[0], !device.capabilities.displayNameRead {
            lock.unlock()
            return (nil, Int32(truncatingIfNeeded: MKDL_E_ENUMERATION_FAILED))
        }
        guard let device = devices[0], device.capabilities.ref.modelName.utf16.elementsEqual(modelName.utf16),
              device.capabilities.ref.displayName.utf16.elementsEqual(displayName.utf16) else {
            lock.unlock()
            return (nil, Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE))
        }
        let backend = FakeOutputBackend(owner: self, persistentID: 0, device: device)
        openedBackends.append(backend)
        openCount += 1
        lock.unlock()
        return (backend, 0)
    }
}

public final class FakeOutputBackend: OutputBackend, @unchecked Sendable {
    public let events = OutputBackendEvents()
    public let persistentID: Int64
    unowned let owner: FakeDeckLink
    private let device: FakeDevice

    private let lock = NSLock()
    private var held: [UInt32: Int64]?
    private var configOpened = false
    private var videoEnabled = false
    private var audioEnabled = false
    private var playing = false
    private var gone = false
    private var closed = false
    private var mode: BackendModeInfo?
    private var poolStates: [Int] = []          // 0 free, 1 acquired, 2 scheduled
    private var buffers: [CVPixelBuffer] = []
    private var pending: [(index: Int32, tag: Int64)] = []
    private var completionsSent = 0
    private var scenarioFired = false
    private var thread: Thread?
    private var stopThread = false
    private var threadDone = DispatchSemaphore(value: 0)

    /// A driver that latches something else than it was asked (read-back mismatch): the value `get` reports, by SDK id.
    public var readBackOverride: [UInt32: Int64] = [:]

    /// What the checks read.
    public private(set) var calls: [String] = []
    public private(set) var scheduleVideoCount = 0
    public private(set) var audioScheduled = 0
    public let callbacksInFlight = Atomic<Int>(0)

    init(owner: FakeDeckLink, persistentID: Int64, device: FakeDevice) {
        self.owner = owner
        self.persistentID = persistentID
        self.device = device
    }

    deinit { close() }

    private var scenario: FakeDeckLink.Scenario { owner.scenario(for: persistentID) }

    private func record(_ call: String) -> Int32? {
        lock.lock()
        calls.append(call)
        lock.unlock()
        if case .failsCall(let name, let hr) = scenario, name == call { return hr }
        return nil
    }

    public func callCount(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0 == name }.count
    }

    public var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return playing
    }

    public var heldValue: [UInt32: Int64]? {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    // MARK: Info

    public func registerEvents() { _ = record("registerEvents") }
    public func snapshotJSON() -> Data? { device.snapshot }
    public func busyBits() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return videoEnabled ? 2 : 0
    }
    public func currentModeCode() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return videoEnabled ? Int64(fourCCValue(modeFourCC) ?? 0) : -1
    }
    private var modeFourCC = "Hp50"

    // MARK: Held configuration

    public func configOpen() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if gone { return Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE) }
        if held == nil { held = owner.storedSnapshot(persistentID) }
        configOpened = true
        return 0
    }
    public func configSetFlag(_ id: UInt32, _ value: Int32) -> Int32 {
        if let hr = record("SetFlag") { return hr }
        lock.lock()
        defer { lock.unlock() }
        guard held != nil else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        held![id] = value != 0 ? 1 : 0
        return 0
    }
    public func configGetFlag(_ id: UInt32) -> (hr: Int32, value: Int32) {
        lock.lock()
        defer { lock.unlock() }
        guard let value = readBackOverride[id] ?? held?[id] else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0) }
        return (0, value != 0 ? 1 : 0)
    }
    public func configSetInt(_ id: UInt32, _ value: Int64) -> Int32 {
        if let hr = record("SetInt") { return hr }
        lock.lock()
        defer { lock.unlock() }
        guard held != nil else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        held![id] = value
        return 0
    }
    public func configGetInt(_ id: UInt32) -> (hr: Int32, value: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard let value = readBackOverride[id] ?? held?[id] else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0) }
        return (0, value)
    }
    public func configWrite() -> Int32 {
        if let hr = record("WriteConfigurationToPreferences") { return hr }
        lock.lock()
        let values = held
        lock.unlock()
        guard let values else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        owner.store(persistentID, values)
        return 0
    }
    public func configRelease() {
        lock.lock()
        held = nil
        configOpened = false
        lock.unlock()
    }

    // MARK: Output

    public func enableVideo(mode fourCC: UInt32, pixelFormat: UInt32, flags: UInt32) -> Int32 {
        if let hr = record("EnableVideoOutput") { return hr }
        if scenario == .busy { return Int32(bitPattern: DeckLinkResult.accessDenied) }
        lock.lock()
        defer { lock.unlock() }
        if gone { return Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE) }
        guard !videoEnabled else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        let bytes = [UInt8((fourCC >> 24) & 0xFF), UInt8((fourCC >> 16) & 0xFF), UInt8((fourCC >> 8) & 0xFF), UInt8(fourCC & 0xFF)]
        modeFourCC = String(bytes: bytes, encoding: .ascii) ?? "Hp50"
        var width: Int32 = 1920, height: Int32 = 1080
        var duration: Int64 = 1000, scale: Int64 = 50000
        if let name = DeckLinkTables.displayMode(fourCC: modeFourCC)?.name,
           let info = DeckLinkModeCatalog.modes.first(where: { $0.name == name }) {
            width = Int32(info.width)
            height = Int32(info.height)
            duration = Int64(info.frameRateDenominator) * 1000
            scale = Int64(info.frameRateNumerator) * 1000
        }
        mode = BackendModeInfo(width: width, height: height, frameDuration: duration, timeScale: scale, audioChannels: 2)
        videoEnabled = true
        completionsSent = 0
        scenarioFired = false
        startThreadLocked()
        return 0
    }

    public func enableAudio(channels: Int32, sampleBits: Int32, streaming: Int32) -> Int32 {
        if let hr = record("EnableAudioOutput") { return hr }
        lock.lock()
        defer { lock.unlock() }
        guard videoEnabled, !audioEnabled else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        audioEnabled = true
        mode?.audioChannels = channels >= 16 ? 16 : channels >= 8 ? 8 : 2
        return 0
    }
    public func disableAudio() -> Int32 {
        _ = record("DisableAudioOutput")
        lock.lock()
        audioEnabled = false
        lock.unlock()
        return 0
    }
    public func audioPrerollBegin() -> Int32 { record("BeginAudioPreroll") ?? 0 }
    public func audioPrerollEnd() -> Int32 { record("EndAudioPreroll") ?? 0 }
    public func modeInfo() -> BackendModeInfo? {
        lock.lock()
        defer { lock.unlock() }
        return mode
    }

    public func createPool(count: Int32) -> Int32 {
        if let hr = record("CreateVideoFrame") { return hr }
        lock.lock()
        defer { lock.unlock() }
        guard videoEnabled, count >= 1 else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        var made: [CVPixelBuffer] = []
        for _ in 0..<count {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 16, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess, let buffer else {
                return Int32(truncatingIfNeeded: MKDL_E_NO_MEMORY)
            }
            made.append(buffer)
        }
        buffers = made
        poolStates = Array(repeating: 0, count: Int(count))
        return 0
    }
    public func poolBuffer(_ index: Int32) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return index >= 0 && Int(index) < buffers.count ? buffers[Int(index)] : nil
    }
    public func poolAcquire() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        guard let free = poolStates.firstIndex(of: 0) else { return -1 }
        poolStates[free] = 1
        return Int32(free)
    }
    public func poolAbandon(_ index: Int32) {
        lock.lock()
        if index >= 0, Int(index) < poolStates.count, poolStates[Int(index)] == 1 { poolStates[Int(index)] = 0 }
        lock.unlock()
    }

    /// For `freesSlotBeforeCallback = false`: the app's acknowledgement that frees a completed slot.
    public func freeSlot(_ index: Int32) {
        lock.lock()
        if index >= 0, Int(index) < poolStates.count, poolStates[Int(index)] == 2 { poolStates[Int(index)] = 0 }
        lock.unlock()
    }

    public func poolReserve(_ index: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard index >= 0, Int(index) < poolStates.count, poolStates[Int(index)] == 0 else { return false }
        poolStates[Int(index)] = 1
        return true
    }

    public func scheduleVideo(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64) -> Int32 {
        if let hr = record("ScheduleVideoFrame") { return hr }
        lock.lock()
        defer { lock.unlock() }
        if gone { return Int32(bitPattern: 0x8000_0008) }
        guard videoEnabled, poolIndex >= 0, Int(poolIndex) < poolStates.count, poolStates[Int(poolIndex)] == 1 else {
            return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
        }
        poolStates[Int(poolIndex)] = 2
        pending.append((poolIndex, tag))
        scheduleVideoCount += 1
        return 0
    }
    public func scheduleVideoWithAudioSpan(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64,
                                           audio: UnsafePointer<Int32>?, audioFrom: Int64, audioFrames: Int32) -> Int32 {
        scheduleVideo(poolIndex: poolIndex, displayTime: displayTime, duration: duration, timeScale: timeScale, tag: tag)
    }
    public func scheduleAudio(samples: UnsafeRawPointer, frames: UInt32, streamTime: Int64, timeScale: Int64) -> (hr: Int32, written: UInt32) {
        if let hr = record("ScheduleAudioSamples") { return (hr, 0) }
        lock.lock()
        audioScheduled += Int(frames)
        lock.unlock()
        return (0, frames)
    }

    public func startPlayback(at: Int64, timeScale: Int64, speed: Double) -> Int32 {
        if let hr = record("StartScheduledPlayback") { return hr }
        lock.lock()
        defer { lock.unlock() }
        if gone { return Int32(truncatingIfNeeded: MKDL_E_NO_DEVICE) }
        guard videoEnabled else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        playing = true
        return 0
    }
    public func stopPlayback(at: Int64, timeScale: Int64) -> (hr: Int32, actual: Int64) {
        if let hr = record("StopScheduledPlayback") { return (hr, 0) }
        lock.lock()
        defer { lock.unlock() }
        guard videoEnabled else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0) }
        playing = false
        return (0, at)
    }
    public func streamTime(timeScale: Int64) -> (hr: Int32, time: Int64, speed: Double) { (0, Int64(completionsSent) * 1000, playing ? 1 : 0) }
    public func hardwareClock(timeScale: Int64) -> (hr: Int32, hardware: Int64, timeInFrame: Int64, ticksPerFrame: Int64) { (0, 0, 0, 1000) }
    public func audioFailures() -> Int32 { 0 }
    public func audioWrongSpanBlocks() -> Int32 { 0 }

    /// v0.1.5: what the keyer does now (for the checks).
    public var keyer: KeyerSetting? {
        lock.lock()
        defer { lock.unlock() }
        return keyerState
    }
    private var keyerState: KeyerSetting?

    /// v0.2.0: one keyer step answers `hr` once, as the bridge reports it (the scenario `.failsCall` fails every call instead):
    ///  - "KeyerEnable": IDeckLinkKeyer::Enable refuses; the card keeps keying as it did.
    ///  - "KeyerSetLevel": Enable succeeded, SetLevel refuses; the bridge then disables the keyer, so the card keys nothing.
    ///  - "KeyerRollbackDisable": together with "KeyerSetLevel": the rollback Disable refuses as well; the card keeps keying and a later
    ///    `keyerDisable` really runs.
    ///  - "KeyerDisable": Disable refuses; the card goes on keying (the bridge tries again before it disables the video output).
    public func failNextKeyerStep(_ step: String, hr: Int32) {
        lock.lock()
        keyerFaults[step] = hr
        lock.unlock()
    }
    private var keyerFaults: [String: Int32] = [:]

    /// The pending one-shot fault of a keyer step, consumed. Called with the lock held.
    private func takeKeyerFaultLocked(_ step: String) -> Int32? {
        keyerFaults.removeValue(forKey: step)
    }

    /// True while the video output is enabled (for the checks).
    public var isVideoEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return videoEnabled
    }

    /// v0.2.0 audit: the bridge's own "the card may be keying" flag. `disable`, `release` and `close` read it (a Disable that is
    /// not needed is not sent). `FakeOutputBackend.bridgeForgetsFailedRollback` brings back the old bridge, which dropped it even when
    /// the rollback Disable failed (NEGATIVE CONTROL; the real bridge is proven by `mkdl_debug_keyer_rollback`).
    nonisolated(unsafe) public static var bridgeForgetsFailedRollback = false
    private var bridgeKeyerFlag = false

    public func keyerEnable(external: Bool, level: UInt8) -> Int32 {
        if let hr = record("KeyerEnable") { return hr }
        let canKey = external ? device.capabilities.supportsExternalKeying : device.capabilities.supportsInternalKeying
        lock.lock()
        defer { lock.unlock() }
        guard videoEnabled else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        guard canKey else { return Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED) }
        if let hr = takeKeyerFaultLocked("KeyerEnable") { return hr }
        // Enable went through: the card keys, and the bridge marks it on.
        bridgeKeyerFlag = true
        if let hr = takeKeyerFaultLocked("KeyerSetLevel") {
            // The bridge's answer to a refused SetLevel: Disable. When that Disable is refused too, the card goes on keying and the bridge
            // must still know it (v0.2.0 audit); the card keys with the new source at the level it had (0 if none).
            if takeKeyerFaultLocked("KeyerRollbackDisable") != nil {
                keyerState = KeyerSetting(external: external, level: keyerState?.level ?? 0)
                if FakeOutputBackend.bridgeForgetsFailedRollback { bridgeKeyerFlag = false }
            } else {
                keyerState = nil
                bridgeKeyerFlag = false
            }
            return hr
        }
        keyerState = KeyerSetting(external: external, level: level)
        return 0
    }

    public func keyerDisable() -> Int32 {
        lock.lock()
        guard bridgeKeyerFlag else {   // the bridge believes the keyer is off: it answers S_OK without calling the card
            lock.unlock()
            return 0
        }
        let on = keyerState != nil
        let fault = on ? takeKeyerFaultLocked("KeyerDisable") : nil
        if fault == nil { keyerState = nil; bridgeKeyerFlag = false }
        lock.unlock()
        if on { _ = record("KeyerDisable") }
        return fault ?? 0
    }

    public func release() -> Int32 {
        _ = record("ReleaseOutput")
        _ = keyerDisable()  // the bridge's order: the keyer goes off before the output
        lock.lock()
        keyerState = nil    // and the output it keys is gone with it
        bridgeKeyerFlag = false
        lock.unlock()
        stopSDKThread()
        lock.lock()
        playing = false
        videoEnabled = false
        audioEnabled = false
        pending = []
        buffers = []
        poolStates = []
        lock.unlock()
        return 0
    }

    public func disable() -> Int32 {
        _ = record("DisableOutput")
        return release()
    }

    /// Round 18: whether `close()` ran (checks: a presence open must not run beside a session still open on the card).
    public var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    public func close() {
        lock.lock()
        let was = closed
        closed = true
        lock.unlock()
        if was { return }
        _ = release()
        configRelease()
    }

    // MARK: The fake SDK thread

    /// The card went away: pending frames come back flushed, schedules fail, then the removal is announced.
    func deviceWentAway() {
        lock.lock()
        gone = true
        let flush = pending
        pending = []
        for item in flush { poolStates[Int(item.index)] = 0 }
        lock.unlock()
        for item in flush { deliver(item.index, item.tag, 3) }
        if owner.announcesRemoval { deliverRemoved() }
    }

    private func startThreadLocked() {
        guard thread == nil else { return }
        stopThread = false
        let period = owner.framePeriod
        let seconds = Double(period.components.seconds) + Double(period.components.attoseconds) / 1e18
        let thread = Thread { [unowned(unsafe) self] in self.sdkThreadMain(period: seconds) }
        thread.name = "FakeDeckLink.sdk"
        self.thread = thread
        threadDone = DispatchSemaphore(value: 0)
        thread.start()
    }

    private func stopSDKThread() {
        lock.lock()
        guard thread != nil else {
            lock.unlock()
            return
        }
        stopThread = true
        lock.unlock()
        if !owner.sdkWaitsForCallbacks {
            lock.lock()
            thread = nil
            lock.unlock()
            return
        }
        // Never wait for ourselves: release() may be called from inside a completion callback on this very thread.
        if Thread.current.name == "FakeDeckLink.sdk" { return }
        threadDone.wait()
        lock.lock()
        thread = nil
        lock.unlock()
    }

    /// The fake SDK thread paces by the clock, not by the number of sleeps: a process that the system throttles (a background task, a busy
    /// Mac) wakes late and then delivers the completions it owes in a burst, as a card behind a late driver thread would.
    private func sdkThreadMain(period: Double) {
        var last = ProcessInfo.processInfo.systemUptime
        while true {
            usleep(UInt32(period * 1_000_000))
            let now = ProcessInfo.processInfo.systemUptime
            let owed = min(60, max(1, Int((now - last) / period)))
            last += Double(owed) * period
            for _ in 0..<owed {
                if !tick() { return }
            }
        }
    }

    /// One frame period of the fake card. False when the thread is to end.
    private func tick() -> Bool {
        lock.lock()
        if stopThread {
            lock.unlock()
            threadDone.signal()
            return false
        }
        var action: (kind: Int, index: Int32, tag: Int64)?   // 1 completion, 2 removal+flush, 3 profile
        var flushed: [(index: Int32, tag: Int64)] = []
        if playing, !gone {
            let scenario = self.scenario
            switch scenario {
            case .neverCompletes, .busy:
                break
            case .healthy, .stopsAfter, .flushesThenRemoved, .profileChange, .idZeroOnRemoval, .failsCall:
                var limit = Int.max
                if case .stopsAfter(let n) = scenario { limit = n }
                if case .flushesThenRemoved(let n) = scenario, completionsSent >= n {
                    gone = true
                    flushed = pending
                    pending = []
                    for item in flushed { poolStates[Int(item.index)] = 0 }
                    action = (2, 0, 0)
                } else if case .profileChange(let n) = scenario, completionsSent >= n, !scenarioFired {
                    scenarioFired = true
                    action = (3, 0, 0)
                } else if completionsSent < limit, let first = pending.first {
                    pending.removeFirst()
                    if owner.freesSlotBeforeCallback { poolStates[Int(first.index)] = 0 }   // free again BEFORE the owner hears about it (as the bridge does)
                    completionsSent += 1
                    action = (1, first.index, first.tag)
                }
            }
        }
        lock.unlock()
        guard let action else { return true }
        switch action.kind {
        case 1: deliver(action.index, action.tag, 0)
        case 2:
            for item in flushed { deliver(item.index, item.tag, 3) }
            deliverRemoved()
        default:
            events.profileChanging?(true)
            events.profileActivated?(device.snapshot)
        }
        return true
    }

    /// Delivers the oldest scheduled frame as a completion NOW, on the calling thread (a second SDK thread, for the checks that need a
    /// completion at an exact moment, e.g. while the callback gate is closed). False when nothing is scheduled.
    @discardableResult
    public func deliverOneCompletionNow() -> Bool {
        lock.lock()
        guard videoEnabled, let first = pending.first else {
            lock.unlock()
            return false
        }
        pending.removeFirst()
        if owner.freesSlotBeforeCallback { poolStates[Int(first.index)] = 0 }
        completionsSent += 1
        lock.unlock()
        deliver(first.index, first.tag, 0)
        return true
    }

    private func deliver(_ index: Int32, _ tag: Int64, _ raw: Int32) {
        callbacksInFlight.add(1, ordering: .sequentiallyConsistent)
        events.completion?(index, tag, raw)
        callbacksInFlight.subtract(1, ordering: .sequentiallyConsistent)
    }

    private func deliverRemoved() {
        callbacksInFlight.add(1, ordering: .sequentiallyConsistent)
        events.deviceRemoved?()
        callbacksInFlight.subtract(1, ordering: .sequentiallyConsistent)
    }
}

// MARK: - Discovery

public final class FakeDiscovery: DiscoveryBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var attached: [FakeDevice]
    private var arrived: (@Sendable (Int64, DeviceCapabilities?, Bool) -> Void)?
    private var arrivedDetailed: (@Sendable (Int64, DeviceCapabilities?, Bool, ArrivalIdentitySource?) -> Void)?
    private var removed: (@Sendable (Int64) -> Void)?
    /// Scenario `.idZeroOnRemoval`: removals are reported with PersistentID 0.
    public var reportsZeroOnRemoval = false
    /// True (default): an unplug is reported. False models Desktop Video 16.5 over Thunderbolt (measured on the UltraStudio Monitor 3G,
    /// 2026-11-22): a cable pull sends no DeckLinkDeviceRemoved, not even to the raw SDK; the replug sends DeckLinkDeviceArrived.
    public var reportsRemovals = true
    public private(set) var stopCount = 0

    public init(devices: [FakeDevice] = []) { attached = devices }

    public func start(onArrived: @escaping @Sendable (Int64, DeviceCapabilities?, Bool) -> Void,
                      onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult {
        lock.lock()
        arrived = onArrived
        removed = onRemoved
        let current = attached
        lock.unlock()
        for device in current { onArrived(device.persistentID, device.capabilities, false) }
        return .ok
    }

    public func start(onArrivedDetailed: @escaping @Sendable (Int64, DeviceCapabilities?, Bool, ArrivalIdentitySource?) -> Void,
                      onRemoved: @escaping @Sendable (Int64) -> Void) -> DeckLinkResult {
        lock.lock()
        arrivedDetailed = onArrivedDetailed
        removed = onRemoved
        let current = attached
        lock.unlock()
        for device in current { onArrivedDetailed(device.persistentID, device.capabilities, false, nil) }
        return .ok
    }

    public func stop() {
        lock.lock()
        arrived = nil
        arrivedDetailed = nil
        removed = nil
        stopCount += 1
        lock.unlock()
    }

    /// `identitySource` is what the bridge reports for the arrival's PersistentID (nil: not reported). `.noIdentity` models an arrival no
    /// read gave an ID for (the snapshot then carries 0).
    public func plug(_ device: FakeDevice, busy: Bool = false) { plug(device, busy: busy, identitySource: nil) }

    /// As `plug(_:busy:)`, and the arrival says where its ID was read (`identitySource` is required here so the two-argument form stays unambiguous).
    public func plug(_ device: FakeDevice, busy: Bool = false, identitySource: ArrivalIdentitySource?) {
        lock.lock()
        attached.append(device)
        let handler = arrived
        let detailed = arrivedDetailed
        lock.unlock()
        if let detailed { detailed(device.persistentID, device.capabilities, busy, identitySource) }
        else { handler?(device.persistentID, device.capabilities, busy) }
    }

    public func unplug(persistentID: Int64) {
        lock.lock()
        attached.removeAll { $0.persistentID == persistentID }
        let handler = reportsRemovals ? removed : nil
        let zero = reportsZeroOnRemoval
        lock.unlock()
        handler?(zero ? 0 : persistentID)
    }
}
