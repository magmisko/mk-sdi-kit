import Foundation

// The Swift protocol the daemon (output, M2) and the capture inputs (M4) use to drive one DeckLink device (T08b,
// docs/briefs/T08b-fake-decklink-state-machine.md). It is shaped after the SDK but in Swift terms. The real implementation
// sits over the Obj-C++ bridge later; `FakeDeckLink` implements it now, with the behaviour measured in M0.
//
// Time: `displayTime` and stream times are in units of the mode's time scale (1080p50: 1000 per frame at scale 50000),
// exactly as `IDeckLinkOutput::ScheduleVideoFrame` takes them.

/// One setting of `IDeckLinkConfiguration` that MK Wall depends on.
public enum DeckLinkConfigKey: String, CaseIterable, Hashable, Sendable {
    case videoOutputConnection
    case videoInputConnection
    /// true = SDI Level A, false = Level B (`bmdDeckLinkConfigSMPTELevelAOutput`).
    case smpteLevelAOutput
    case idleOperation
    case output1080pAsPsF
    case sdiOutputLinkConfiguration
    /// true = square division, false = 2-sample interleave.
    case quadLinkSquareDivisionSplit
    case videoOutputConversionMode
}

/// `bmdDeckLinkConfigVideoOutputIdleOperation`: what the card does after the owner of the output has gone.
public enum DeckLinkIdleOperation: String, Sendable {
    case lastFrame, black
}

public extension IdleOnExit {
    /// FREEZE ON EXIT is the card's "last frame", BLACK ON EXIT its "black".
    var idleOperation: DeckLinkIdleOperation { self == .freeze ? .lastFrame : .black }
}

/// `bmdDeckLinkConfigVideoOutputConversionMode`. MK Wall always sends `none`: the picture is already at the raster.
public enum DeckLinkOutputConversion: String, Sendable {
    case none, letterbox, anamorphic
}

public enum DeckLinkConfigValue: Hashable, Sendable, CustomStringConvertible {
    case connector(VideoConnector)
    /// What a card REPORTS for a connection key when several bits are set (the Monitor 3G reads 0x3 = SDI + HDMI, M2-smoke
    /// finding 3). Never written: a write names exactly one connector.
    case connectors(Set<VideoConnector>)
    case flag(Bool)
    case idle(DeckLinkIdleOperation)
    case link(SDILinkConfiguration)
    case conversion(DeckLinkOutputConversion)

    public var description: String {
        switch self {
        case .connector(let c): return c.snapshotName
        case .connectors(let set): return set.sorted().map(\.snapshotName).joined(separator: "+")
        case .flag(let f): return f ? "true" : "false"
        case .idle(let i): return i.rawValue
        case .link(let l): return l.rawValue
        case .conversion(let c): return c.rawValue
        }
    }
}

/// The result of one device call. `E_ACCESSDENIED` (0x80000009) is what a second owner of an output gets (M0 §3).
public enum DeckLinkResult: Equatable, Sendable {
    case ok
    case busy(hr: UInt32)
    case unsupported
    case deviceGone
    case failed(hr: UInt32)

    public static let accessDenied: UInt32 = 0x8000_0009
    public var isOK: Bool { self == .ok }
}

/// `bmdDeckLinkStatusBusy`: bit 0 = capture, bit 1 = playback (M0 §3: playback reads 2, both 3).
public enum DeckLinkBusy: Int, Sendable {
    case none = 0, capture = 1, playback = 2, both = 3

    public var playbackBusy: Bool { rawValue & 2 != 0 }
    public var captureBusy: Bool { rawValue & 1 != 0 }
}

/// How a scheduled frame ended (`BMDOutputFrameCompletionResult`).
public enum DeckLinkFrameResult: Equatable, Sendable {
    case completed, late, dropped, flushed
}

/// One input frame, as far as MK Wall needs it: the signal flag (`bmdFrameHasNoInputSource` inverted) and the mode it is in.
public struct DeckLinkInputFrame: Equatable, Sendable {
    public var hasSignal: Bool
    public var mode: String?
    public init(hasSignal: Bool, mode: String? = nil) {
        self.hasSignal = hasSignal
        self.mode = mode
    }
}

/// An `IDeckLinkConfiguration` object. A change made through it lives in the driver only while the object is held, unless it is
/// written (M0 §2, SPEC §3.1).
public protocol HeldConfiguration: AnyObject {
    @discardableResult func set(_ key: DeckLinkConfigKey, _ value: DeckLinkConfigValue) -> DeckLinkResult
    /// The value the driver has right now (not the stored one).
    func get(_ key: DeckLinkConfigKey) -> DeckLinkConfigValue?
    /// `WriteConfigurationToPreferences`: the driver's current values become the Desktop Video preferences.
    @discardableResult func writeToPreferences() -> DeckLinkResult
    /// Release in order: changes that were not written go back to the stored values.
    func release()
}

/// Callbacks of one device to one owner. All have empty defaults.
public protocol DeckLinkDeviceDelegate: AnyObject {
    func frameCompleted(sequence: Int, result: DeckLinkFrameResult)
    func inputFrame(_ frame: DeckLinkInputFrame)
    /// `VideoInputFormatChanged` with format detection on: the new mode.
    func inputFormatChanged(mode: String)
    func profileChanging(streamsWillBeForcedToStop: Bool)
    func profileActivated(capabilities: DeviceCapabilities)
    func deviceRemoved()
}

public extension DeckLinkDeviceDelegate {
    func frameCompleted(sequence: Int, result: DeckLinkFrameResult) {}
    func inputFrame(_ frame: DeckLinkInputFrame) {}
    func inputFormatChanged(mode: String) {}
    func profileChanging(streamsWillBeForcedToStop: Bool) {}
    func profileActivated(capabilities: DeviceCapabilities) {}
    func deviceRemoved() {}
}

/// One DeckLink sub-device as seen by one owner (one process).
public protocol DeckLinkDevice: AnyObject {
    var capabilities: DeviceCapabilities { get }
    var delegate: DeckLinkDeviceDelegate? { get set }

    func busy() -> DeckLinkBusy
    /// nil when the device is gone.
    func openConfiguration() -> HeldConfiguration?

    // Output
    func enableOutput(mode: String, pixelFormat: String) -> DeckLinkResult
    func scheduleFrame(sequence: Int, displayTime: Int64) -> DeckLinkResult
    func startPlayback(at time: Int64) -> DeckLinkResult
    /// `GetScheduledStreamTime`: the card's current stream time.
    func scheduledStreamTime() -> Int64
    func stopPlayback() -> DeckLinkResult
    func disableOutput() -> DeckLinkResult
    /// T50: the display mode the card says it outputs now (`bmdDeckLinkStatusCurrentVideoOutputMode`), as a FourCC string; nil when
    /// the output is off or the device cannot report it. Owner thread only; never called per frame.
    func currentOutputMode() -> String?

    // Input (SDK: EnableVideoInput, StartStreams, PauseStreams, FlushStreams, DisableVideoInput)
    func enableInput(mode: String, pixelFormat: String, formatDetection: Bool) -> DeckLinkResult
    func startInput() -> DeckLinkResult
    func pauseInput() -> DeckLinkResult
    func flushInput() -> DeckLinkResult
    func disableInput() -> DeckLinkResult
}

public extension DeckLinkDevice {
    /// A device that cannot read the mode back reports nothing (never the mode it was asked for).
    func currentOutputMode() -> String? { nil }
}
