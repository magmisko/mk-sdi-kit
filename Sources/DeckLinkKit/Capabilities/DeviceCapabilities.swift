import Foundation

// What one device can do, read from a DeviceSnapshot (T08a). Pure values: the device is asked once (mkwall-devices --dump),
// never guessed from its name. A failed query is "not supported" / "unknown", never a made-up number.

public enum DeviceCapabilitiesError: Error, Equatable, CustomStringConvertible, Sendable {
    case noPersistentID
    case noModelName

    public var description: String {
        switch self {
        case .noPersistentID: return "the device has no readable PersistentID, so it cannot be told apart from another unit"
        case .noModelName: return "the device has no readable model name"
        }
    }
}

public enum DeviceDuplex: String, Codable, Sendable { case full, half, simplex, inactive, unknown }

/// How a display mode scans, as the device reports it (BMDFieldDominance: prog, lowr, uppr, "psf ").
public enum ModeField: String, Codable, Sendable { case progressive, upperFirst, lowerFirst, psf, unknown }

public struct ModeCapability: Equatable, Sendable {
    public let fourCC: String
    public let name: String
    public let width: Int
    public let height: Int
    /// Frame rate as the device reports it: `timeScale / frameDuration` frames per second (1000 / 50000 is 50 fps).
    public let frameDuration: Int64
    public let timeScale: Int64
    public let field: ModeField
    /// Pixel formats the device says it supports natively (a probe with no flags requested), per connector.
    public let pixelFormats: [VideoConnector: Set<String>]
    /// The PsF probe (flag bmdSupportedVideoModePsF) per connector: true when any pixel format answered yes. A connector
    /// with no successful PsF probe has no entry, and counts as "PsF not supported".
    public let psf: [VideoConnector: Bool]
    /// v0.1.5: pixel formats the device can KEY in this mode (flag bmdSupportedVideoModeKeying), per connector. Asked only of devices
    /// with a keyer; empty otherwise.
    public let keyingPixelFormats: [VideoConnector: Set<String>]

    public var framesPerSecond: Double { frameDuration > 0 ? Double(timeScale) / Double(frameDuration) : 0 }
    public var isProgressive: Bool { field == .progressive || field == .psf }

    /// True when `a` and `b` have exactly the same frame rate (cross-multiplied, so 30000/1001 is not 30).
    public func hasSameFrameRate(as other: ModeCapability) -> Bool { hasSameFrameRate(duration: other.frameDuration, timeScale: other.timeScale) }

    func hasSameFrameRate(duration: Int64, timeScale otherScale: Int64) -> Bool {
        frameDuration > 0 && duration > 0 && timeScale * duration == otherScale * frameDuration
    }
}

public struct DeviceCapabilities: Equatable, Sendable {
    public let ref: DeviceRef
    public let canOutput: Bool
    public let canInput: Bool
    public let duplex: DeviceDuplex
    public let outputConnectors: Set<VideoConnector>
    public let inputConnectors: Set<VideoConnector>
    public let supportsLevelA: Bool
    public let supportsDualLink: Bool
    public let supportsQuadLink: Bool
    public let supportsIdleOutput: Bool
    /// BMDDeckLinkSupportsExternalKeying / InternalKeying in the active profile (v0.1.5).
    public let supportsExternalKeying: Bool
    public let supportsInternalKeying: Bool
    /// Round 10: false when the display name could NOT be read: `ref.displayName` then holds the model name as a stand-in (the old
    /// substitution), which says nothing about which output this is. An identity check (ID 0 + names) must not accept it.
    public let displayNameRead: Bool
    /// False when the query failed.
    public let supportsInputFormatDetection: Bool
    public let minimumPrerollFrames: Int
    /// At least 3 frames even when the device says 1 (SPEC §2.1, M0-verdict §9).
    public let recommendedPrerollFrames: Int
    public let maximumAudioChannels: Int
    public let maximumHDMIAudioChannels: Int?
    /// v0.2.0 (K14, K15): the busy state of a snapshot read with `skipBusy`: `.capture` leaves the output side (outputModes,
    /// outputConnectors) read, `.playback` the input side, `.unknown` means the busy probe failed (identity only, NOT free).
    /// nil: the document has no busy probe (not read with `skipBusy`, or an older document).
    public var busy: DeviceBusyState?
    /// Round 20: the raw busy word the probe read (bit 0 capture, bit 1 playback, bit 2 serial port); nil when there is no probe or it failed.
    public var busyWord: Int64?
    public let outputModes: [ModeCapability]
    public let inputModes: [ModeCapability]
    /// Mode FourCCs the device reported that `DeckLinkTables` does not know. They stay in the mode lists.
    public let unknownModeFourCCs: [String]
    /// Round 8: true when the device HAS that side but the query for its display modes failed (an iterator step failed): the empty
    /// `outputModes` / `inputModes` then mean "not read", not "no modes". False for a side the device does not have.
    public let outputModesQueryFailed: Bool
    public let inputModesQueryFailed: Bool
    /// NEGATIVE CONTROL for the checks only: true reproduces the old reading, a failed mode query as an empty list without a flag.
    nonisolated(unsafe) public static var wrongFailedModeQueryIsEmptyList = false

    public static let minimumRecommendedPreroll = 3

    public init(_ device: DeviceSnapshot.Device) throws {
        guard let persistentID = device.persistentID else { throw DeviceCapabilitiesError.noPersistentID }
        guard let modelName = device.modelName else { throw DeviceCapabilitiesError.noModelName }
        let identity = device.identity
        ref = DeviceRef(persistentID: persistentID, modelName: modelName, displayName: device.displayName ?? modelName,
                        topologicalID: identity.topologicalID.value,
                        subDeviceIndex: identity.subDeviceIndex.value.map { Int($0) },
                        deviceGroupID: identity.deviceGroupID.value)
        displayNameRead = device.displayName != nil
        busy = device.busyState
        busyWord = device.busyWord
        canOutput = device.hasOutput
        canInput = device.hasInput
        switch device.duplexName {
        case "full": duplex = .full
        case "half": duplex = .half
        case "simplex": duplex = .simplex
        case "inactive": duplex = .inactive
        default: duplex = .unknown
        }

        func flag(_ name: String) -> Bool { device.attributes[name]?.value?.boolValue ?? false }
        func int(_ name: String) -> Int64? { device.attributes[name]?.value?.intValue }
        outputConnectors = VideoConnector.set(fromBits: int("BMDDeckLinkVideoOutputConnections") ?? 0)
        inputConnectors = VideoConnector.set(fromBits: int("BMDDeckLinkVideoInputConnections") ?? 0)
        supportsLevelA = flag("BMDDeckLinkSupportsSMPTELevelAOutput")
        supportsDualLink = flag("BMDDeckLinkSupportsDualLinkSDI")
        supportsQuadLink = flag("BMDDeckLinkSupportsQuadLinkSDI")
        supportsIdleOutput = flag("BMDDeckLinkSupportsIdleOutput")
        supportsExternalKeying = flag("BMDDeckLinkSupportsExternalKeying")
        supportsInternalKeying = flag("BMDDeckLinkSupportsInternalKeying")
        supportsInputFormatDetection = flag("BMDDeckLinkSupportsInputFormatDetection")
        let minimum = Int(int("BMDDeckLinkMinimumPrerollFrames") ?? 0)
        minimumPrerollFrames = minimum
        recommendedPrerollFrames = max(DeviceCapabilities.minimumRecommendedPreroll, minimum)
        maximumAudioChannels = Int(int("BMDDeckLinkMaximumAudioChannels") ?? 0)
        maximumHDMIAudioChannels = int("BMDDeckLinkMaximumHDMIAudioChannels").map { Int($0) }

        let reportFailure = !DeviceCapabilities.wrongFailedModeQueryIsEmptyList
        outputModesQueryFailed = reportFailure && device.output.ok && !(device.output.value?.displayModes.ok ?? true)
        inputModesQueryFailed = reportFailure && device.input.ok && !(device.input.value?.displayModes.ok ?? true)
        let output = device.output.value?.displayModes.value ?? []
        let input = device.input.value?.displayModes.value ?? []
        outputModes = output.map(ModeCapability.init)
        inputModes = input.map(ModeCapability.init)
        var unknown = Set<String>()
        for mode in output + input where DeckLinkTables.displayMode(fourCC: mode.fourCC) == nil { unknown.insert(mode.fourCC) }
        unknownModeFourCCs = unknown.sorted()
    }

    // MARK: Queries

    public func outputMode(_ fourCC: String) -> ModeCapability? { outputModes.first { $0.fourCC == fourCC } }
    public func inputMode(_ fourCC: String) -> ModeCapability? { inputModes.first { $0.fourCC == fourCC } }

    /// D2 (SPEC §0): a mode is supported on a connector when ANY probed pixel format is supported for it, because the driver
    /// converts BGRA in the client process on devices that do not list it.
    public func supportsOutput(mode: String, on connector: VideoConnector) -> Bool {
        !(outputMode(mode)?.pixelFormats[connector]?.isEmpty ?? true)
    }

    public func supportsInput(mode: String, on connector: VideoConnector) -> Bool {
        !(inputMode(mode)?.pixelFormats[connector]?.isEmpty ?? true)
    }

    /// The pixel formats the device lists as supported for this output mode and connector. A format missing here is still
    /// usable (converted in MK Wall's process, M0) but gets a note.
    public func nativePixelFormats(output mode: String, on connector: VideoConnector) -> Set<String> {
        outputMode(mode)?.pixelFormats[connector] ?? []
    }

    public func nativePixelFormats(input mode: String, on connector: VideoConnector) -> Set<String> {
        inputMode(mode)?.pixelFormats[connector] ?? []
    }

    /// The output modes that work on a connector, in the device's order.
    public func outputModes(on connector: VideoConnector) -> [ModeCapability] {
        outputModes.filter { !($0.pixelFormats[connector]?.isEmpty ?? true) }
    }

    public func inputModes(on connector: VideoConnector) -> [ModeCapability] {
        inputModes.filter { !($0.pixelFormats[connector]?.isEmpty ?? true) }
    }

    /// Whether the signal on the wire is 3G-SDI, which is where SDI Level A/B applies (SPEC §3.1).
    ///
    /// - Single link (and dual link): a progressive picture of 1080 lines (HD 1920x1080 and DCI 2K 2048x1080) above 30 frames/s.
    ///   720p, 1080i and 1080p up to 30 are 1.5G; single-link 4K is 6G/12G (own fixed mapping).
    /// - Quad link: every link of a progressive 4K picture (height 2160 or more) above 30 frames/s is 3G (each link carries 1080p50/60);
    ///   at 30 frames/s or less each link is 1.5G and has no Level A/B.
    ///
    /// Width, height, rate and scan come from the device's own mode data (output side first, then input), and fall back to
    /// `DeckLinkModeCatalog` when the device does not list the mode. Unknown mode: false.
    public func isThreeGigabit(mode: String, link: SDILinkConfiguration) -> Bool {
        guard let geometry = ModeGeometry(mode: mode, in: self) else { return false }
        if link == .quad { return geometry.height >= 2160 && geometry.isProgressive && geometry.framesPerSecond > 30 }
        return geometry.isProgressive && geometry.height == 1080 && geometry.framesPerSecond > 30
    }
}

/// Width, height, rate and scan of a mode, from the device or else from the catalog.
public struct ModeGeometry {
    public let width: Int
    public let height: Int
    public let frameDuration: Int64
    public let timeScale: Int64
    public let isProgressive: Bool

    public var framesPerSecond: Double { frameDuration > 0 ? Double(timeScale) / Double(frameDuration) : 0 }

    public init(width: Int, height: Int, frameDuration: Int64, timeScale: Int64, isProgressive: Bool) {
        self.width = width
        self.height = height
        self.frameDuration = frameDuration
        self.timeScale = timeScale
        self.isProgressive = isProgressive
    }

    public init?(mode fourCC: String, in device: DeviceCapabilities) {
        if let m = device.outputMode(fourCC) ?? device.inputMode(fourCC), m.width > 0, m.frameDuration > 0 {
            self.init(mode: m)
            return
        }
        guard let name = DeckLinkTables.displayMode(fourCC: fourCC)?.name,
              let info = DeckLinkModeCatalog.modes.first(where: { $0.name == name }) else { return nil }
        self.init(width: info.width, height: info.height, frameDuration: Int64(info.frameRateDenominator),
                  timeScale: Int64(info.frameRateNumerator), isProgressive: info.scan == .progressive || info.scan == .psf)
    }

    public init(mode m: ModeCapability) {
        self.init(width: m.width, height: m.height, frameDuration: m.frameDuration, timeScale: m.timeScale,
                  isProgressive: m.isProgressive)
    }
}

extension ModeCapability {
    init(_ mode: DeviceSnapshot.DisplayMode) {
        fourCC = mode.fourCC
        name = mode.name.value ?? ""
        width = Int(mode.width)
        height = Int(mode.height)
        // A failed frame-rate query falls back to the catalog; no catalog row means 0, which matches nothing.
        if let rate = mode.frameRate.value, rate.duration > 0 {
            frameDuration = rate.duration
            timeScale = rate.timeScale
        } else if let name = DeckLinkTables.displayMode(fourCC: mode.fourCC)?.name,
                  let info = DeckLinkModeCatalog.modes.first(where: { $0.name == name }) {
            frameDuration = Int64(info.frameRateDenominator)
            timeScale = Int64(info.frameRateNumerator)
        } else {
            frameDuration = 0
            timeScale = 0
        }
        switch mode.fieldDominance {
        case "prog": field = .progressive
        case "uppr": field = .upperFirst
        case "lowr": field = .lowerFirst
        case "psf ": field = .psf
        default: field = .unknown
        }
        // bmdSupportedVideoModePsF = 1 << 6 (DeckLinkAPI.h, BMDSupportedVideoModeFlags); the dump writes it as 64.
        let psfFlag: Int64 = 1 << 6
        let keyingFlag: Int64 = 1 << 0  // bmdSupportedVideoModeKeying
        var formats: [VideoConnector: Set<String>] = [:]
        var psfProbes: [VideoConnector: Bool] = [:]
        var keying: [VideoConnector: Set<String>] = [:]
        for probe in mode.support {
            guard let connector = VideoConnector(bit: probe.connectionBit) ?? VideoConnector(snapshotName: probe.connection),
                  let supported = probe.supported else { continue }
            if probe.flagsRequested == 0 {
                if supported { formats[connector, default: []].insert(probe.pixelFormat) }
            } else if probe.flagsRequested == psfFlag {
                psfProbes[connector] = (psfProbes[connector] ?? false) || supported
            } else if probe.flagsRequested == keyingFlag {
                if supported { keying[connector, default: []].insert(probe.pixelFormat) }
            }
        }
        pixelFormats = formats
        psf = psfProbes
        keyingPixelFormats = keying
    }
}
