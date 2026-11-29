import Foundation

// The small value types every app shares about a card: connectors, SDI level and link, idle behaviour, and which card.
// Modes and pixel formats are FourCC strings everywhere ("Hp50", "BGRA"), never numbers.

/// A video connector, one bit of BMDVideoConnection (DeckLinkAPITypes.h, SDK 16.0).
public enum VideoConnector: String, Codable, CaseIterable, Hashable, Sendable, Comparable {
    case sdi, hdmi, opticalSDI, component, composite, sVideo, ethernet, opticalEthernet, `internal`

    /// The bit in BMDVideoConnection: bmdVideoConnectionSDI = 1 << 0 ... bmdVideoConnectionInternal = 1 << 8.
    public var bit: Int64 {
        switch self {
        case .sdi: return 1 << 0
        case .hdmi: return 1 << 1
        case .opticalSDI: return 1 << 2
        case .component: return 1 << 3
        case .composite: return 1 << 4
        case .sVideo: return 1 << 5
        case .ethernet: return 1 << 6
        case .opticalEthernet: return 1 << 7
        case .internal: return 1 << 8
        }
    }

    /// The connector for exactly one bit, nil for 0, several bits or an unknown bit.
    public init?(bit: Int64) {
        guard let found = VideoConnector.allCases.first(where: { $0.bit == bit }) else { return nil }
        self = found
    }

    /// The name `mkwall-devices --dump` writes in `support[].connection` ("SDI", "HDMI"); the other bits use the SDK's name
    /// without the `bmdVideoConnection` prefix.
    public var snapshotName: String {
        switch self {
        case .sdi: return "SDI"
        case .hdmi: return "HDMI"
        case .opticalSDI: return "OpticalSDI"
        case .component: return "Component"
        case .composite: return "Composite"
        case .sVideo: return "SVideo"
        case .ethernet: return "Ethernet"
        case .opticalEthernet: return "OpticalEthernet"
        case .internal: return "Internal"
        }
    }

    public init?(snapshotName: String) {
        guard let found = VideoConnector.allCases.first(where: { $0.snapshotName == snapshotName }) else { return nil }
        self = found
    }

    /// Every connector whose bit is set in a BMDVideoConnection bit field (unknown bits are ignored).
    public static func set(fromBits bits: Int64) -> Set<VideoConnector> {
        Set(allCases.filter { bits & $0.bit != 0 })
    }

    public static func < (a: VideoConnector, b: VideoConnector) -> Bool { a.bit < b.bit }
}

/// SMPTE ST 425 mapping of a 3G signal (SPEC §3.1).
public enum SDILevel: String, Codable, Sendable { case a, b }

/// bmdDeckLinkConfigSDIOutputLinkConfiguration (bmdLinkConfigurationSingleLink / DualLink / QuadLink).
public enum SDILinkConfiguration: String, Codable, Sendable { case single, dual, quad }

/// bmdDeckLinkConfigQuadLinkSDIVideoOutputSquareDivisionSplit: off = 2-sample interleave, on = square division.
public enum QuadLinkSplit: String, Codable, Sendable { case twoSampleInterleave, squareDivision }

/// What the card does with its last picture when the process ends (SPEC §3.1).
public enum IdleOnExit: String, Codable, Sendable { case freeze, black }

/// Which card, as stored with a route. Matching never uses `displayName` (editable, identical for two units).
public struct DeviceRef: Codable, Hashable, Sendable {
    public var persistentID: Int64
    public var modelName: String
    public var displayName: String
    public var topologicalID: Int64?
    public var subDeviceIndex: Int?
    public var deviceGroupID: Int64?

    public init(persistentID: Int64, modelName: String, displayName: String, topologicalID: Int64? = nil,
                subDeviceIndex: Int? = nil, deviceGroupID: Int64? = nil) {
        self.persistentID = persistentID
        self.modelName = modelName
        self.displayName = displayName
        self.topologicalID = topologicalID
        self.subDeviceIndex = subDeviceIndex
        self.deviceGroupID = deviceGroupID
    }
}
