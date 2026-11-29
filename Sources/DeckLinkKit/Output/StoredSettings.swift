import Foundation

// Desktop Video's STORED preferences: explicit, logged, and only the ones an app is allowed to touch. A change made on a held
// configuration lives only while it is held; these calls write through (`WriteConfigurationToPreferences`).

public enum StoredSettings {
    public enum Mutation: Sendable { case none, skipsWrite }
    /// NEGATIVE CONTROL for the checks only.
    nonisolated(unsafe) public static var mutation: Mutation = .none
    nonisolated(unsafe) public static var factory: OutputBackendFactory = RealOutputBackendFactory.shared
    /// Every write is logged here first. The default writes one line to standard error.
    nonisolated(unsafe) public static var log: (String) -> Void = { FileHandle.standardError.write(Data(("DeckLinkKit: " + $0 + "\n").utf8)) }

    /// The stored FREEZE ON EXIT / BLACK ON EXIT of an output device, read on a fresh held configuration.
    public static func idleOnExit(_ id: DeviceID) -> IdleOnExit? {
        guard let session = try? OutputSession.open(id, factory: factory) else { return nil }
        defer { session.close() }
        guard case .idle(let idle)? = session.heldConfiguration()?.get(.idleOperation) else { return nil }
        return idle == .lastFrame ? .freeze : .black
    }

    /// Writes the idle behaviour to the stored preferences, reads it back, and logs the write with its reason.
    public static func setIdleOnExit(_ id: DeviceID, _ value: IdleOnExit, reason: String) throws(DeckLinkError) {
        let session = try OutputSession.open(id, factory: factory)
        defer { session.close() }
        guard let config = session.heldConfiguration() else {
            throw DeckLinkError(hresult: Int32(truncatingIfNeeded: 0x80FF_0001), call: "open configuration")
        }
        log("writing the stored idle-on-exit of device \(id.persistentID) as \(value.rawValue): \(reason)")
        let hr = config.setRaw(.idleOperation, .idle(value.idleOperation))
        guard hr == 0 else { throw DeckLinkError(hresult: hr, call: "SetInt(idleOperation)") }
        let written = mutation == .skipsWrite ? DeckLinkResult.ok : config.writeToPreferences()
        guard written.isOK else {
            if case .failed(let code) = written { throw DeckLinkError(hresult: Int32(bitPattern: code), call: "WriteConfigurationToPreferences") }
            throw DeckLinkError(hresult: Int32(truncatingIfNeeded: 0x80FF_0005), call: "WriteConfigurationToPreferences")
        }
        guard case .idle(let read)? = config.get(.idleOperation), read == value.idleOperation else {
            throw DeckLinkError(hresult: Int32(truncatingIfNeeded: 0x80FF_0005), call: "read back idle-on-exit",
                                note: "the driver does not report \(value.rawValue) after the write")
        }
    }

    /// The stored input connector of a Recorder (the Recorder lesson: it is taken from the stored Video Input setting, not from a held
    /// configuration). Capture is not in step 1.
    public static func inputConnector(_ id: DeviceID) throws(DeckLinkError) -> VideoConnector? {
        throw DeckLinkError.unsupported("StoredSettings.inputConnector", todo: "step 3, with the capture session")
    }

    public static func setInputConnector(_ id: DeviceID, _ connector: VideoConnector, reason: String) throws(DeckLinkError) {
        throw DeckLinkError.unsupported("StoredSettings.setInputConnector", todo: "step 3, with the capture session")
    }
}

// MARK: - Warm-up

public struct WarmUpResult: Sendable {
    public var firstFrameMs: Double
    public var completions: Int
    public var late: Int
}

public extension OutputSession {
    /// Enable a mode, schedule N frames, wait for K completions and report `firstFrameMs` (MK Studio requirement 6). Not built in step
    /// 1: MK Wall does not need it. It answers `.unsupported`, never a silent no-op.
    func warmUp(mode: DisplayMode, pixelFormat: PixelFormat, frames: Int, waitForCompletions: Int, timeout: Duration,
                fill: ((FramePool.Frame) -> Void)? = nil) async throws(DeckLinkError) -> WarmUpResult {
        throw DeckLinkError.unsupported("OutputSession.warmUp", todo: "step 3, with MK Studio's mode change")
    }
}
