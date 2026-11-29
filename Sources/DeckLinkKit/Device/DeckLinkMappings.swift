import Foundation
import os
import DeckLinkKitCore

// The tables that turn Swift values into the SDK's numbers and back (T12). They are DATA, so that an app's checks can
// compare every entry with the text of the SDK header (vendor/decklink-sdk) and prove that a swapped entry is caught.

// MARK: Configuration keys

public enum DeckLinkConfigValueKind: String, Equatable, Sendable {
    /// `SetFlag` / `GetFlag` (header section "... Flags").
    case flag
    /// `SetInt` / `GetInt` (header section "... Integers").
    case int
}

public struct DeckLinkConfigEntry: Equatable, Sendable {
    public let key: DeckLinkConfigKey
    /// The enumerator in `DeckLinkAPIConfiguration.h`.
    public let sdkName: String
    public let id: UInt32
    public let kind: DeckLinkConfigValueKind

    public init(_ key: DeckLinkConfigKey, _ sdkName: String, _ id: UInt32, _ kind: DeckLinkConfigValueKind) {
        self.key = key
        self.sdkName = sdkName
        self.id = id
        self.kind = kind
    }
}

public enum DeckLinkConfigMapping {
    /// Every `DeckLinkConfigKey`, once.
    public static let table: [DeckLinkConfigEntry] = [
        DeckLinkConfigEntry(.videoOutputConnection, "bmdDeckLinkConfigVideoOutputConnection", 0x766F_636E, .int),
        DeckLinkConfigEntry(.videoInputConnection, "bmdDeckLinkConfigVideoInputConnection", 0x7669_636E, .int),
        DeckLinkConfigEntry(.smpteLevelAOutput, "bmdDeckLinkConfigSMPTELevelAOutput", 0x736D_7461, .flag),
        DeckLinkConfigEntry(.idleOperation, "bmdDeckLinkConfigVideoOutputIdleOperation", 0x766F_696F, .int),
        DeckLinkConfigEntry(.output1080pAsPsF, "bmdDeckLinkConfigOutput1080pAsPsF", 0x7066_7072, .flag),
        DeckLinkConfigEntry(.sdiOutputLinkConfiguration, "bmdDeckLinkConfigSDIOutputLinkConfiguration", 0x736F_6C63, .int),
        DeckLinkConfigEntry(.quadLinkSquareDivisionSplit, "bmdDeckLinkConfigQuadLinkSDIVideoOutputSquareDivisionSplit", 0x5344_5153, .flag),
        DeckLinkConfigEntry(.videoOutputConversionMode, "bmdDeckLinkConfigVideoOutputConversionMode", 0x766F_636D, .int),
    ]

    public static func entry(for key: DeckLinkConfigKey, in table: [DeckLinkConfigEntry] = DeckLinkConfigMapping.table) -> DeckLinkConfigEntry? {
        table.first { $0.key == key }
    }
}

// MARK: Configuration values

/// One value of an integer setting: the SDK enumerator and its number.
public struct DeckLinkValueCode: Equatable, Sendable {
    public let sdkName: String
    public let raw: Int64
    public init(_ sdkName: String, _ raw: Int64) {
        self.sdkName = sdkName
        self.raw = raw
    }
}

public enum DeckLinkValueCodes {
    public static let idle: [(value: DeckLinkIdleOperation, code: DeckLinkValueCode)] = [
        (.black, DeckLinkValueCode("bmdIdleVideoOutputBlack", 0x626C_6163)),
        (.lastFrame, DeckLinkValueCode("bmdIdleVideoOutputLastFrame", 0x6C61_6661)),
    ]
    public static let link: [(value: SDILinkConfiguration, code: DeckLinkValueCode)] = [
        (.single, DeckLinkValueCode("bmdLinkConfigurationSingleLink", 0x6C63_736C)),
        (.dual, DeckLinkValueCode("bmdLinkConfigurationDualLink", 0x6C63_646C)),
        (.quad, DeckLinkValueCode("bmdLinkConfigurationQuadLink", 0x6C63_716C)),
    ]
    public static let conversion: [(value: DeckLinkOutputConversion, code: DeckLinkValueCode)] = [
        (.none, DeckLinkValueCode("bmdNoVideoOutputConversion", 0x6E6F_6E65)),
        (.letterbox, DeckLinkValueCode("bmdVideoOutputLetterboxDownconversion", 0x6C74_6278)),
        (.anamorphic, DeckLinkValueCode("bmdVideoOutputAnamorphicDownconversion", 0x616D_7068)),
    ]
    /// The SDK enumerator of a connector: `bmdVideoConnection` + the snapshot name; its number is `VideoConnector.bit`.
    public static func connectorSDKName(_ connector: VideoConnector) -> String { "bmdVideoConnection" + connector.snapshotName }
}

/// Swift value <-> the number the driver stores. A value never maps to the wrong kind of setting.
public enum DeckLinkConfigCodec {
    /// The flag or integer a value stands for, with its kind; nil never happens for a value of this enum.
    public static func encode(_ value: DeckLinkConfigValue) -> (kind: DeckLinkConfigValueKind, raw: Int64) {
        switch value {
        case .connector(let connector): return (.int, connector.bit)
        case .connectors(let set): return (.int, set.reduce(0) { $0 | $1.bit })
        case .flag(let flag): return (.flag, flag ? 1 : 0)
        case .idle(let idle): return (.int, DeckLinkValueCodes.idle.first { $0.value == idle }!.code.raw)
        case .link(let link): return (.int, DeckLinkValueCodes.link.first { $0.value == link }!.code.raw)
        case .conversion(let mode): return (.int, DeckLinkValueCodes.conversion.first { $0.value == mode }!.code.raw)
        }
    }

    /// The value the driver reported for `key`, or nil when the number is not one this key knows.
    public static func decode(_ key: DeckLinkConfigKey, raw: Int64) -> DeckLinkConfigValue? {
        switch key {
        case .videoOutputConnection, .videoInputConnection:
            // One bit is a connector; several bits are a set (the Monitor 3G reports 0x3, M2-smoke finding 3).
            if let single = VideoConnector(bit: raw) { return .connector(single) }
            let set = VideoConnector.set(fromBits: raw)
            return set.isEmpty ? nil : .connectors(set)
        case .smpteLevelAOutput, .output1080pAsPsF, .quadLinkSquareDivisionSplit:
            return .flag(raw != 0)
        case .idleOperation:
            return DeckLinkValueCodes.idle.first { $0.code.raw == raw }.map { .idle($0.value) }
        case .sdiOutputLinkConfiguration:
            return DeckLinkValueCodes.link.first { $0.code.raw == raw }.map { .link($0.value) }
        case .videoOutputConversionMode:
            return DeckLinkValueCodes.conversion.first { $0.code.raw == raw }.map { .conversion($0.value) }
        }
    }
}

// MARK: Frame completion

public struct DeckLinkCompletionEntry: Equatable, Sendable {
    public let sdkName: String
    /// Position in `BMDOutputFrameCompletionResult` (the enumerators have no explicit values).
    public let raw: Int32
    public let result: DeckLinkFrameResult
    public init(_ sdkName: String, _ raw: Int32, _ result: DeckLinkFrameResult) {
        self.sdkName = sdkName
        self.raw = raw
        self.result = result
    }
}

/// Remembers which unknown completion raw values were reported already (T24, n6): each is logged the first time it is seen.
public final class UnknownCompletionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seenValues: [Int32] = []

    public init() {}

    /// True the first time `raw` is passed in.
    public func firstSighting(_ raw: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if seenValues.contains(raw) { return false }
        seenValues.append(raw)
        return true
    }

    /// The raw values seen so far, in the order they first appeared.
    public var seen: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return seenValues
    }
}

public enum DeckLinkCompletionMapping {
    public static let unknownLog = UnknownCompletionLog()
    private static let logger = Logger(subsystem: "com.mk.wall.daemon", category: "decklink")

    public static let table: [DeckLinkCompletionEntry] = [
        DeckLinkCompletionEntry("bmdOutputFrameCompleted", 0, .completed),
        DeckLinkCompletionEntry("bmdOutputFrameDisplayedLate", 1, .late),
        DeckLinkCompletionEntry("bmdOutputFrameDropped", 2, .dropped),
        DeckLinkCompletionEntry("bmdOutputFrameFlushed", 3, .flushed),
    ]

    /// The mapping. A number the SDK does not define is treated as `dropped`: the safe reading, it makes the controller re-base.
    /// The first time a number is seen it is logged (a future SDK enumerator would otherwise re-base once per frame without a word).
    public static func result(raw: Int32, in table: [DeckLinkCompletionEntry] = DeckLinkCompletionMapping.table,
                              log: UnknownCompletionLog? = DeckLinkCompletionMapping.unknownLog) -> DeckLinkFrameResult {
        if let known = table.first(where: { $0.raw == raw }) { return known.result }
        if let log, log.firstSighting(raw) {
            logger.warning("unknown frame completion result \(raw, privacy: .public) read as dropped (the schedule re-bases)")
        }
        return .dropped
    }
}

// MARK: Device results

public enum DeckLinkHRMapping {
    public static func hr(_ code: Int) -> Int32 { Int32(truncatingIfNeeded: code) }

    /// HRESULT -> result for every call except enabling the output.
    public static func result(hr value: Int32) -> DeckLinkResult {
        if value == 0 { return .ok }
        if value == hr(MKDL_E_NO_DEVICE) || value == hr(MKDL_E_NO_RUNTIME) { return .deviceGone }
        if value == hr(MKDL_E_UNSUPPORTED) { return .unsupported }
        return .failed(hr: UInt32(bitPattern: value))
    }

    /// `EnableVideoOutput` answering `E_ACCESSDENIED` means another owner has the output (M0 section 3).
    public static func enableResult(hr value: Int32) -> DeckLinkResult {
        if value == hr(MKDL_E_ACCESS_DENIED) { return .busy(hr: UInt32(bitPattern: value)) }
        return result(hr: value)
    }
}

// MARK: Snapshots

public enum DeckLinkSnapshotParsing {
    /// The capabilities of every device in a snapshot document that has the fields the model needs.
    public static func capabilities(fromJSON data: Data) -> [DeviceCapabilities] {
        guard let snapshot = try? DeviceSnapshot.decode(data) else { return [] }
        return snapshot.devices.compactMap { try? DeviceCapabilities($0) }
    }

    /// Reads a malloc'd C string from the bridge and frees it.
    public static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> Data? {
        guard let pointer else { return nil }
        defer { free(pointer) }
        return Data(bytes: pointer, count: strlen(pointer))
    }
}

/// "Hp50" -> 0x48703530.
public func fourCCValue(_ text: String) -> UInt32? {
    let bytes = Array(text.utf8)
    guard bytes.count == 4 else { return nil }
    return bytes.reduce(0) { ($0 << 8) | UInt32($1) }
}
