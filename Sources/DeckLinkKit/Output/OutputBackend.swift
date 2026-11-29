import CoreVideo
import DeckLinkKitCore
import Foundation
import os

// Layer 0 as the Swift layer sees it. `RealOutputBackend` is the Objective-C++ bridge (decklink_output.h); `FakeDeckLink` in
// DeckLinkKitTesting is the other implementation, with a fake SDK thread. `OutputSession` is the same code over both.
// Every method answers an HRESULT (0 = S_OK) or one of the MKDL_E_* codes; nothing is assumed.

/// The events the SDK delivers, on its own threads. Set once, before the first enable; the closures must not block (the SDK waits).
public final class OutputBackendEvents: @unchecked Sendable {
    /// A scheduled frame ended: its pool index (free again when this is called), the tag it was scheduled with, the raw BMD result.
    public var completion: ((_ poolIndex: Int32, _ tag: Int64, _ rawResult: Int32) -> Void)?
    public var deviceRemoved: (() -> Void)?
    public var profileChanging: ((_ streamsWillBeForcedToStop: Bool) -> Void)?
    /// The snapshot JSON of the device after the new profile is active.
    public var profileActivated: ((_ snapshot: Data) -> Void)?
    public init() {}
}

public struct BackendModeInfo: Sendable {
    public var width: Int32
    public var height: Int32
    public var frameDuration: Int64
    public var timeScale: Int64
    public var audioChannels: Int32
    public init(width: Int32, height: Int32, frameDuration: Int64, timeScale: Int64, audioChannels: Int32) {
        self.width = width
        self.height = height
        self.frameDuration = frameDuration
        self.timeScale = timeScale
        self.audioChannels = audioChannels
    }
}

public protocol OutputBackend: AnyObject {
    var events: OutputBackendEvents { get }

    func snapshotJSON() -> Data?
    /// bmdDeckLinkStatusBusy bits, -1 when unreadable.
    func busyBits() -> Int64
    /// bmdDeckLinkStatusCurrentVideoOutputMode as the FourCC value, -1 when unreadable.
    func currentModeCode() -> Int64
    /// Registers the removal and profile notifications. Call once, after `events` is filled.
    func registerEvents()

    func configOpen() -> Int32
    func configSetFlag(_ id: UInt32, _ value: Int32) -> Int32
    func configGetFlag(_ id: UInt32) -> (hr: Int32, value: Int32)
    func configSetInt(_ id: UInt32, _ value: Int64) -> Int32
    func configGetInt(_ id: UInt32) -> (hr: Int32, value: Int64)
    func configWrite() -> Int32
    func configRelease()

    func enableVideo(mode: UInt32, pixelFormat: UInt32, flags: UInt32) -> Int32
    func enableAudio(channels: Int32, sampleBits: Int32, streaming: Int32) -> Int32
    func disableAudio() -> Int32
    func audioPrerollBegin() -> Int32
    func audioPrerollEnd() -> Int32
    func modeInfo() -> BackendModeInfo?

    func createPool(count: Int32) -> Int32
    func poolBuffer(_ index: Int32) -> CVPixelBuffer?
    func poolAcquire() -> Int32
    func poolAbandon(_ index: Int32)
    /// Takes this particular free frame again (true), false when it is not free.
    func poolReserve(_ index: Int32) -> Bool

    func scheduleVideo(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64) -> Int32
    /// Video plus the audio of the same span (the block when it is exactly the span, silence otherwise).
    func scheduleVideoWithAudioSpan(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64,
                                    audio: UnsafePointer<Int32>?, audioFrom: Int64, audioFrames: Int32) -> Int32
    func scheduleAudio(samples: UnsafeRawPointer, frames: UInt32, streamTime: Int64, timeScale: Int64) -> (hr: Int32, written: UInt32)

    func startPlayback(at: Int64, timeScale: Int64, speed: Double) -> Int32
    func stopPlayback(at: Int64, timeScale: Int64) -> (hr: Int32, actual: Int64)
    func streamTime(timeScale: Int64) -> (hr: Int32, time: Int64, speed: Double)
    func hardwareClock(timeScale: Int64) -> (hr: Int32, hardware: Int64, timeInFrame: Int64, ticksPerFrame: Int64)
    func audioFailures() -> Int32
    func audioWrongSpanBlocks() -> Int32

    /// Stops, ends the audio preroll, clears the completion callback (returns after one that runs) and disables audio and video.
    /// Keeps the device and the held configuration.
    func release() -> Int32
    /// Clears the callback, disables audio and video and drops the pool, without a stop call.
    func disable() -> Int32
    /// Releases everything. Returns only after no callback runs or will run.
    func close()

    /// The hardware keyer (v0.1.5): only while video is enabled. disable/release/close turn an enabled keyer off before the output.
    func keyerEnable(external: Bool, level: UInt8) -> Int32
    func keyerDisable() -> Int32
}

extension OutputBackend {
    /// Backends written before v0.1.5 (an app's own adapter) have no keyer.
    public func keyerEnable(external: Bool, level: UInt8) -> Int32 { Int32(truncatingIfNeeded: MKDL_E_UNSUPPORTED) }
    public func keyerDisable() -> Int32 { 0 }
}

public protocol OutputBackendFactory: AnyObject {
    /// Opens the output side of the device with this PersistentID. `hr` is MKDL_E_NO_DEVICE / MKDL_E_NO_RUNTIME / MKDL_E_UNSUPPORTED.
    func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32)
    /// The attached devices, for the ID-0 fallback (model + display name). Empty without the runtime.
    func attachedDevices() -> [DeviceCapabilities]
    /// As `attachedDevices()`, but a failed walk is an error and an entry that cannot be decoded is reported (round 8): the ID-0 open
    /// needs it, since "no match" and "could not look" are different answers. A factory that does not implement it answers from
    /// `attachedDevices()`, which cannot fail.
    func attachedDevicesResult() -> Result<RealDeckLinkHost.Listing, DeckLinkError>
    /// Round 9: the ID-0 open. Several outputs may read PersistentID 0, and `openOutput(persistentID: 0)` takes the first of them, so
    /// an ID-0 open asks for the card by its model and display name. Round 11: this is the ONLY way an ID-0 card is opened. `nil`
    /// (the default) means this factory cannot, and the session refuses an ID-0 request with `MKDL_E_ENUMERATION_FAILED` before it
    /// opens anything: ID-0 cards need a factory with identity open (`RealOutputBackendFactory` has it). A factory that answers opens
    /// exactly the unique match (names equal code unit by code unit) and holds the selected object through the open, or fails
    /// (`MKDL_E_ENUMERATION_FAILED` when it cannot tell which card is meant, `MKDL_E_NO_DEVICE` after a complete list without it).
    func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)?
}

extension OutputBackendFactory {
    public func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? { nil }
    public func attachedDevicesResult() -> Result<RealDeckLinkHost.Listing, DeckLinkError> {
        .success(RealDeckLinkHost.Listing(devices: attachedDevices(), busy: [], undecodable: []))
    }
}

// MARK: - The real backend

public final class RealOutputBackendFactory: OutputBackendFactory, @unchecked Sendable {
    public static let shared = RealOutputBackendFactory()
    public init() {}

    public func openOutput(persistentID: Int64) -> (backend: OutputBackend?, hr: Int32) {
        var raw: OpaquePointer?
        let status = mkdl_output_open(persistentID, &raw)
        guard status == 0, let raw else { return (nil, status) }
        return (RealOutputBackend(handle: raw), 0)
    }

    public func openOutputByIdentity(modelName: String, displayName: String) -> (backend: OutputBackend?, hr: Int32)? {
        var raw: OpaquePointer?
        let status = mkdl_output_open_identity(0, modelName, displayName, &raw)
        guard status == 0, let raw else { return (nil, status) }
        return (RealOutputBackend(handle: raw), 0)
    }

    public func attachedDevices() -> [DeviceCapabilities] { RealDeckLinkHost().devices() }
    public func attachedDevicesResult() -> Result<RealDeckLinkHost.Listing, DeckLinkError> { RealDeckLinkHost().devicesResult() }
}

/// `mkdl_output*` behind the protocol. The callback table points at this object (unretained: the bridge guarantees no callback after
/// `close()` returns). The trampolines are top-level `nonisolated` functions: a MainActor closure traps on a driver thread (T06c).
public final class RealOutputBackend: OutputBackend, @unchecked Sendable {
    public let events = OutputBackendEvents()
    private var handle: OpaquePointer?

    init(handle: OpaquePointer?) { self.handle = handle }

    /// A backend with no device behind it (the callback self-test fires the real trampolines through it).
    public static func detached() -> RealOutputBackend { RealOutputBackend(handle: nil) }
    deinit { close() }

    /// For the held configuration and the self-tests.
    var rawHandle: OpaquePointer? { handle }

    public func registerEvents() {
        guard let handle else { return }
        var table = callbackTable()
        mkdl_output_set_callbacks(handle, &table)
    }

    /// The callback table of this backend: top-level `nonisolated` functions only, the backend as context.
    public func callbackTable() -> mkdl_callbacks {
        mkdl_callbacks(context: Unmanaged.passUnretained(self).toOpaque(),
                       completion: dlkOutputCompletion,
                       deviceRemoved: dlkOutputDeviceRemoved,
                       profileChanging: dlkOutputProfileChanging,
                       profileActivated: dlkOutputProfileActivated)
    }

    public func snapshotJSON() -> Data? {
        guard let handle else { return nil }
        return DeckLinkSnapshotParsing.take(mkdl_output_snapshot_json(handle))
    }

    public func busyBits() -> Int64 { handle.map { mkdl_output_busy($0) } ?? -1 }
    public func currentModeCode() -> Int64 { handle.map { mkdl_output_current_mode($0) } ?? -1 }

    public func configOpen() -> Int32 { handle.map { mkdl_config_open($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
    public func configSetFlag(_ id: UInt32, _ value: Int32) -> Int32 {
        handle.map { mkdl_config_set_flag($0, id, value) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func configGetFlag(_ id: UInt32) -> (hr: Int32, value: Int32) {
        guard let handle else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0) }
        var value: Int32 = 0
        let hr = mkdl_config_get_flag(handle, id, &value)
        return (hr, value)
    }
    public func configSetInt(_ id: UInt32, _ value: Int64) -> Int32 {
        handle.map { mkdl_config_set_int($0, id, value) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func configGetInt(_ id: UInt32) -> (hr: Int32, value: Int64) {
        guard let handle else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0) }
        var value: Int64 = 0
        let hr = mkdl_config_get_int(handle, id, &value)
        return (hr, value)
    }
    public func configWrite() -> Int32 { handle.map { mkdl_config_write($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
    public func configRelease() { if let handle { mkdl_config_release(handle) } }

    public func enableVideo(mode: UInt32, pixelFormat: UInt32, flags: UInt32) -> Int32 {
        handle.map { mkdl_output_enable_video($0, mode, pixelFormat, flags) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func enableAudio(channels: Int32, sampleBits: Int32, streaming: Int32) -> Int32 {
        handle.map { mkdl_output_enable_audio($0, channels, sampleBits, streaming) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func disableAudio() -> Int32 { handle.map { mkdl_output_disable_audio($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
    public func audioPrerollBegin() -> Int32 {
        handle.map { mkdl_output_audio_preroll_begin($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func audioPrerollEnd() -> Int32 {
        handle.map { mkdl_output_audio_preroll_end($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func modeInfo() -> BackendModeInfo? {
        guard let handle else { return nil }
        var width: Int32 = 0, height: Int32 = 0, channels: Int32 = 0
        var duration: Int64 = 0, scale: Int64 = 0
        guard mkdl_output_mode_info(handle, &width, &height, &duration, &scale, &channels) == 0 else { return nil }
        return BackendModeInfo(width: width, height: height, frameDuration: duration, timeScale: scale, audioChannels: channels)
    }

    public func createPool(count: Int32) -> Int32 {
        handle.map { mkdl_output_create_pool($0, count) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func poolBuffer(_ index: Int32) -> CVPixelBuffer? {
        guard let handle, let raw = mkdl_output_pool_buffer(handle, index) else { return nil }
        return Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeUnretainedValue()
    }
    public func poolAcquire() -> Int32 { handle.map { mkdl_output_pool_acquire($0) } ?? -1 }
    public func poolAbandon(_ index: Int32) { if let handle { mkdl_output_pool_abandon(handle, index) } }
    public func poolReserve(_ index: Int32) -> Bool { handle.map { mkdl_output_pool_reserve($0, index) == 1 } ?? false }

    public func scheduleVideo(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64) -> Int32 {
        guard let handle else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        return mkdl_output_schedule_video(handle, poolIndex, displayTime, duration, timeScale, tag)
    }
    public func scheduleVideoWithAudioSpan(poolIndex: Int32, displayTime: Int64, duration: Int64, timeScale: Int64, tag: Int64,
                                           audio: UnsafePointer<Int32>?, audioFrom: Int64, audioFrames: Int32) -> Int32 {
        guard let handle else { return Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
        return mkdl_output_schedule(handle, poolIndex, displayTime, duration, timeScale, tag, audio, audioFrom, audioFrames)
    }
    public func scheduleAudio(samples: UnsafeRawPointer, frames: UInt32, streamTime: Int64, timeScale: Int64) -> (hr: Int32, written: UInt32) {
        guard let handle else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0) }
        var written: UInt32 = 0
        let hr = mkdl_output_schedule_audio(handle, samples, frames, streamTime, timeScale, &written)
        return (hr, written)
    }

    public func startPlayback(at: Int64, timeScale: Int64, speed: Double) -> Int32 {
        handle.map { mkdl_output_start_playback($0, at, timeScale, speed) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func stopPlayback(at: Int64, timeScale: Int64) -> (hr: Int32, actual: Int64) {
        guard let handle else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0) }
        var actual: Int64 = 0
        let hr = mkdl_output_stop_at(handle, at, timeScale, &actual)
        return (hr, actual)
    }
    public func streamTime(timeScale: Int64) -> (hr: Int32, time: Int64, speed: Double) {
        guard let handle else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0, 0) }
        var time: Int64 = 0
        var speed: Double = 0
        let hr = mkdl_output_stream_time_speed(handle, timeScale, &time, &speed)
        return (hr, time, speed)
    }
    public func hardwareClock(timeScale: Int64) -> (hr: Int32, hardware: Int64, timeInFrame: Int64, ticksPerFrame: Int64) {
        guard let handle else { return (Int32(truncatingIfNeeded: MKDL_E_BAD_STATE), 0, 0, 0) }
        var hardware: Int64 = 0, inFrame: Int64 = 0, perFrame: Int64 = 0
        let hr = mkdl_output_hardware_clock(handle, timeScale, &hardware, &inFrame, &perFrame)
        return (hr, hardware, inFrame, perFrame)
    }
    public func audioFailures() -> Int32 { handle.map { mkdl_output_audio_failures($0, nil) } ?? 0 }
    public func audioWrongSpanBlocks() -> Int32 { handle.map { mkdl_output_audio_wrong_span_blocks($0) } ?? 0 }

    public func release() -> Int32 { handle.map { mkdl_output_release($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
    public func disable() -> Int32 { handle.map { mkdl_output_disable($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }
    public func keyerEnable(external: Bool, level: UInt8) -> Int32 {
        handle.map { mkdl_output_keyer_enable($0, external ? 1 : 0, level) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE)
    }
    public func keyerDisable() -> Int32 { handle.map { mkdl_output_keyer_disable($0) } ?? Int32(truncatingIfNeeded: MKDL_E_BAD_STATE) }

    public func close() {
        guard let handle else { return }
        self.handle = nil
        mkdl_output_close(handle)
    }
}

// MARK: Trampolines (DeckLink driver threads)

// These are the functions the C function pointers point at. They MUST be top-level `nonisolated` functions: a closure written in
// MainActor code is MainActor-isolated and traps on a foreign thread (T06c, found on the hardware 2026-11-01). They read nothing
// but their arguments and the backend behind `context`.

private func backend(from context: UnsafeMutableRawPointer?) -> RealOutputBackend? {
    guard let context else { return nil }
    return Unmanaged<RealOutputBackend>.fromOpaque(context).takeUnretainedValue()
}

nonisolated func dlkOutputCompletion(_ context: UnsafeMutableRawPointer?, _ poolIndex: Int32, _ tag: Int64, _ result: Int32) {
    backend(from: context)?.events.completion?(poolIndex, tag, result)
}

nonisolated func dlkOutputDeviceRemoved(_ context: UnsafeMutableRawPointer?) {
    backend(from: context)?.events.deviceRemoved?()
}

nonisolated func dlkOutputProfileChanging(_ context: UnsafeMutableRawPointer?, _ forced: Int32) {
    backend(from: context)?.events.profileChanging?(forced != 0)
}

nonisolated func dlkOutputProfileActivated(_ context: UnsafeMutableRawPointer?, _ json: UnsafePointer<CChar>?) {
    guard let json else { return }
    backend(from: context)?.events.profileActivated?(Data(bytes: json, count: strlen(json)))
}

/// A value behind an `os_unfair_lock`. Only for short reads and writes; never call out while holding it.
public final class UnfairBox<Value>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var value: Value

    public init(_ value: Value) { self.value = value }

    public func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
