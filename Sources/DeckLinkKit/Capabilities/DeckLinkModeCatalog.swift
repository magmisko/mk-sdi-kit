// Hand table of common DeckLink display modes, for planning and for FakeDeckLink (docs/briefs/T04-decklink-tables.md).
//
// `name` is an SDK constant: DeckLinkTables must have it, and MKWallCheck ("DeckLink tables") checks that.
// Width, height and frame rate (frames per second, not fields) come from the DeckLink SDK 16.0 manual, section 3.3
// "Display Modes", except bmdMode4kDCI60: that table has no row for it, so its 60/1 comes from its name.
// The header and the manual give no field order per mode. Progressive modes are progressive (one field per frame in the
// manual's table). The field order of the interlaced rows (NTSC lower field first, PAL and 1080i upper field first) is the
// broadcast convention, not an SDK fact. The device reports the real order at runtime (IDeckLinkDisplayMode::GetFieldDominance).
// PsF is not a mode of its own in SDK 16.0: bmdDeckLinkConfigOutput1080pAsPsF makes progressive 1080 and 2K modes go out
// as PsF, so no entry uses `.psf`.

/// How a display mode scans (BMDFieldDominance).
public enum DeckLinkScan: Hashable, Sendable {
    case progressive
    case interlacedUpperFirst
    case interlacedLowerFirst
    case psf
}

/// One common display mode. The frame rate is frames per second: 30000/1001 is 29.97, and 1080i50 is 25 frames (50 fields).
public struct DeckLinkModeInfo: Hashable, Sendable {
    public let name: String
    public let width: Int
    public let height: Int
    public let frameRateNumerator: Int
    public let frameRateDenominator: Int
    public let scan: DeckLinkScan

    public init(name: String, width: Int, height: Int, frameRateNumerator: Int, frameRateDenominator: Int,
                scan: DeckLinkScan) {
        self.name = name
        self.width = width
        self.height = height
        self.frameRateNumerator = frameRateNumerator
        self.frameRateDenominator = frameRateDenominator
        self.scan = scan
    }
}

public enum DeckLinkModeCatalog {
    public static let modes: [DeckLinkModeInfo] = [
        // SD
        DeckLinkModeInfo(name: "bmdModeNTSC", width: 720, height: 486, frameRateNumerator: 30000, frameRateDenominator: 1001, scan: .interlacedLowerFirst),
        DeckLinkModeInfo(name: "bmdModePAL", width: 720, height: 576, frameRateNumerator: 25, frameRateDenominator: 1, scan: .interlacedUpperFirst),
        // HD 720
        DeckLinkModeInfo(name: "bmdModeHD720p50", width: 1280, height: 720, frameRateNumerator: 50, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD720p5994", width: 1280, height: 720, frameRateNumerator: 60000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD720p60", width: 1280, height: 720, frameRateNumerator: 60, frameRateDenominator: 1, scan: .progressive),
        // HD 1080 progressive
        DeckLinkModeInfo(name: "bmdModeHD1080p2398", width: 1920, height: 1080, frameRateNumerator: 24000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p24", width: 1920, height: 1080, frameRateNumerator: 24, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p25", width: 1920, height: 1080, frameRateNumerator: 25, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p2997", width: 1920, height: 1080, frameRateNumerator: 30000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p30", width: 1920, height: 1080, frameRateNumerator: 30, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p4795", width: 1920, height: 1080, frameRateNumerator: 48000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p48", width: 1920, height: 1080, frameRateNumerator: 48, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p50", width: 1920, height: 1080, frameRateNumerator: 50, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p5994", width: 1920, height: 1080, frameRateNumerator: 60000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdModeHD1080p6000", width: 1920, height: 1080, frameRateNumerator: 60, frameRateDenominator: 1, scan: .progressive),
        // HD 1080 interlaced (frames per second; 1080i50 is 50 fields)
        DeckLinkModeInfo(name: "bmdModeHD1080i50", width: 1920, height: 1080, frameRateNumerator: 25, frameRateDenominator: 1, scan: .interlacedUpperFirst),
        DeckLinkModeInfo(name: "bmdModeHD1080i5994", width: 1920, height: 1080, frameRateNumerator: 30000, frameRateDenominator: 1001, scan: .interlacedUpperFirst),
        DeckLinkModeInfo(name: "bmdModeHD1080i6000", width: 1920, height: 1080, frameRateNumerator: 30, frameRateDenominator: 1, scan: .interlacedUpperFirst),
        // 2K DCI
        DeckLinkModeInfo(name: "bmdMode2kDCI24", width: 2048, height: 1080, frameRateNumerator: 24, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode2kDCI25", width: 2048, height: 1080, frameRateNumerator: 25, frameRateDenominator: 1, scan: .progressive),
        // 4K UHD
        DeckLinkModeInfo(name: "bmdMode4K2160p2398", width: 3840, height: 2160, frameRateNumerator: 24000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p24", width: 3840, height: 2160, frameRateNumerator: 24, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p25", width: 3840, height: 2160, frameRateNumerator: 25, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p2997", width: 3840, height: 2160, frameRateNumerator: 30000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p30", width: 3840, height: 2160, frameRateNumerator: 30, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p4795", width: 3840, height: 2160, frameRateNumerator: 48000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p48", width: 3840, height: 2160, frameRateNumerator: 48, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p50", width: 3840, height: 2160, frameRateNumerator: 50, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p5994", width: 3840, height: 2160, frameRateNumerator: 60000, frameRateDenominator: 1001, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4K2160p60", width: 3840, height: 2160, frameRateNumerator: 60, frameRateDenominator: 1, scan: .progressive),
        // 4K DCI
        DeckLinkModeInfo(name: "bmdMode4kDCI24", width: 4096, height: 2160, frameRateNumerator: 24, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4kDCI25", width: 4096, height: 2160, frameRateNumerator: 25, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4kDCI50", width: 4096, height: 2160, frameRateNumerator: 50, frameRateDenominator: 1, scan: .progressive),
        DeckLinkModeInfo(name: "bmdMode4kDCI60", width: 4096, height: 2160, frameRateNumerator: 60, frameRateDenominator: 1, scan: .progressive),
    ]

    /// The catalog names that DeckLinkTables does not have. Empty when every name is an SDK 16.0 display mode.
    public static func namesMissingFromGeneratedTable(in modes: [DeckLinkModeInfo] = DeckLinkModeCatalog.modes) -> [String] {
        modes.map(\.name).filter { DeckLinkTables.displayMode(name: $0) == nil }
    }
}
