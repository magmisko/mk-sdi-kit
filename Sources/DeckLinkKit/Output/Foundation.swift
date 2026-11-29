import Foundation

// The small types of the kit's low-level output API: the host clock, the typed error and the SDK's display mode, pixel format and flags.

/// The raw timing clock of the kit: `mach_absolute_time` ticks. The session stamps every completion with it (requirement 7 of MK
/// Studio: raw timing per completion). A check replaces it with a manual clock.
/// `now` must return at once without waiting for another thread (as `mach` does): `OutputGuard` calls it on its deadline thread, which
/// `shutdown()` waits for, so a clock that waits on the owner's thread or queue can deadlock with the owner's `shutdown()` (round 21).
public struct KitClock: @unchecked Sendable {
    public var now: @Sendable () -> UInt64
    public var ticksPerSecond: Double

    public init(now: @escaping @Sendable () -> UInt64, ticksPerSecond: Double) {
        self.now = now
        self.ticksPerSecond = ticksPerSecond
    }

    public static var mach: KitClock {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        // ticks * numer / denom = nanoseconds
        let perSecond = 1e9 * Double(info.denom) / Double(info.numer)
        return KitClock(now: { mach_absolute_time() }, ticksPerSecond: perSecond)
    }

    public func ticks(seconds: Double) -> UInt64 { UInt64(max(0, seconds) * ticksPerSecond) }
    public func seconds(ticks: UInt64) -> Double { Double(ticks) / ticksPerSecond }
}

/// A DeckLink call that did not succeed: the HRESULT and the name of the call. Never a silent S_OK assumption.
public struct DeckLinkError: Error, Equatable, CustomStringConvertible, Sendable {
    public var hresult: Int32
    public var call: String
    /// Extra words, e.g. what to do or which step of the kit brings the feature.
    public var note: String?

    public init(hresult: Int32, call: String, note: String? = nil) {
        self.hresult = hresult
        self.call = call
        self.note = note
    }

    public var code: UInt32 { UInt32(bitPattern: hresult) }
    public var description: String {
        let hex = String(format: "0x%08X", code)
        return "\(call) failed (HRESULT \(hex))" + (note.map { ": \($0)" } ?? "")
    }

    /// `E_ACCESSDENIED`: another owner has the output.
    public var isBusy: Bool { code == DeckLinkResult.accessDenied }
    public var isUnsupported: Bool { code == 0x80FF_0003 }
    public var isDeviceGone: Bool { code == 0x80FF_0001 || code == 0x80FF_0002 }
    /// Exactly `MKDL_E_NO_DEVICE` (0x80FF0001): a complete device list without the card. Use this, not `isDeviceGone` (which also takes
    /// `MKDL_E_NO_RUNTIME`, a failure to list at all), before reporting a card gone with `DeviceWatcher.deviceGone`.
    public var isNoDevice: Bool { code == 0x80FF_0001 }
    /// The device list could not be read to the end (`MKDL_E_ENUMERATION_FAILED`). Not "gone": the device may be attached; try again
    /// later and do not report it gone (`DeviceWatcher.deviceGone`) on this answer.
    public var isEnumerationFailed: Bool { code == 0x80FF_0007 }
    /// The result in the older vocabulary (`DeckLinkResult`).
    public var result: DeckLinkResult {
        call == "EnableVideoOutput" ? DeckLinkHRMapping.enableResult(hr: hresult) : DeckLinkHRMapping.result(hr: hresult)
    }

    /// An API piece the kit does not build yet. It always says which step brings it: nothing is ever a silent no-op.
    public static func unsupported(_ call: String, todo: String) -> DeckLinkError {
        DeckLinkError(hresult: Int32(bitPattern: 0x80FF_0003), call: call, note: "not built yet (TODO \(todo))")
    }
}

/// A display mode, by its FourCC ("Hp50"). The number is the SDK's BMDDisplayMode.
public struct DisplayMode: Hashable, Sendable, CustomStringConvertible {
    public var fourCC: String
    public init(_ fourCC: String) { self.fourCC = fourCC }
    public var raw: UInt32? { fourCCValue(fourCC) }
    public var description: String { fourCC }
}

/// The pixel formats the kit's frames can have (BMDPixelFormat).
public enum PixelFormat: String, Hashable, Sendable, CaseIterable {
    case bgra = "BGRA"
    case yuv2vuy = "2vuy"
    case v210 = "v210"

    public var raw: UInt32 { fourCCValue(rawValue)! }
}

/// BMDVideoOutputFlags.
public struct VideoOutputFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let vanc = VideoOutputFlags(rawValue: 1 << 0)
    public static let vitc = VideoOutputFlags(rawValue: 1 << 1)
    public static let rp188 = VideoOutputFlags(rawValue: 1 << 2)
    public static let dualStream3D = VideoOutputFlags(rawValue: 1 << 4)
    public static let synchronizeToPlaybackGroup = VideoOutputFlags(rawValue: 1 << 6)
}

public enum AudioSampleRate: Sendable { case hz48000 }

public enum AudioSampleType: Sendable {
    case int16, int32
    var bits: Int32 { self == .int16 ? 16 : 32 }
}

public enum AudioStreaming: Sendable {
    /// bmdAudioOutputStreamTimestamped: the app computes every stream time.
    case timestamped
    /// bmdAudioOutputStreamContinuous.
    case continuous
    var raw: Int32 { self == .continuous ? 1 : 0 }
}

/// A value that was set and the value the driver reports afterwards. Every set is read back.
public struct ReadBack<Value: Equatable & Sendable>: Sendable {
    public var requested: Value
    /// nil when the driver could not be read.
    public var actual: Value?
    public init(requested: Value, actual: Value?) {
        self.requested = requested
        self.actual = actual
    }
    public var matches: Bool { actual == requested }
}

/// What the card really does now.
public struct SessionReadBack: Sendable, Equatable {
    /// The FourCC of the mode the card reports (IDeckLinkStatus), not the one that was asked for.
    public var modeLatched: String?
    /// The pixel format the session enabled.
    public var pixelFormat: PixelFormat?
    /// The connector on the held configuration (nil when it reports several bits).
    public var connector: VideoConnector?
    public var level: SDILevel?
    /// The idle behaviour on the held configuration (the stored one is `StoredSettings.idleOnExit`).
    public var idleOnExit: IdleOnExit?
}

/// An audio block for one frame's exact span, as MK Wall's daemon prepares it: `frames` interleaved 32-bit frames starting at 48 kHz
/// sample position `from`. The kit uses it only when span and position are exactly the frame's; anything else schedules silence.
public struct AudioBlock: @unchecked Sendable {
    public var samples: UnsafePointer<Int32>?
    public var from: Int64
    public var frames: Int32
    public init(samples: UnsafePointer<Int32>?, from: Int64, frames: Int32) {
        self.samples = samples
        self.from = from
        self.frames = frames
    }
}
