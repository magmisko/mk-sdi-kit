import Foundation

// The Swift mirror of the JSON that `mkwall-devices --dump` writes (docs/schemas/device-snapshot.schema.json, T05).
// It is a pure model: no hardware, no DeckLink SDK. T08 builds the capability model and FakeDeckLink on it.
//
// Every device query is a `Query`: either it succeeded and carries its value, or it failed and carries the HRESULT.
// A failed query is data, never a guessed value.

/// A JSON value of any shape; attribute, status and configuration values are one of bool, integer, float or string.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a JSON value") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public var intValue: Int64? { if case .int(let v) = self { return v } else { return nil } }
    public var boolValue: Bool? { if case .bool(let v) = self { return v } else { return nil } }
    public var stringValue: String? { if case .string(let v) = self { return v } else { return nil } }
}

/// The result of one device call: `ok` with a value, or not `ok` with the HRESULT as "0x........".
public struct Query<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public let ok: Bool
    public let value: Value?
    public let hr: String?

    public init(value: Value) {
        ok = true
        self.value = value
        hr = nil
    }

    public init(failedWith hr: String) {
        ok = false
        value = nil
        self.hr = hr
    }

    private enum CodingKeys: String, CodingKey { case ok, value, hr }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let ok = try c.decode(Bool.self, forKey: .ok)
        if ok {
            guard let value = try c.decodeIfPresent(Value.self, forKey: .value) else {
                throw DecodingError.keyNotFound(CodingKeys.value, .init(codingPath: c.codingPath,
                    debugDescription: "a successful query needs a value"))
            }
            self.init(value: value)
        } else {
            guard let hr = try c.decodeIfPresent(String.self, forKey: .hr) else {
                throw DecodingError.keyNotFound(CodingKeys.hr, .init(codingPath: c.codingPath,
                    debugDescription: "a failed query needs its HRESULT"))
            }
            self.init(failedWith: hr)
        }
    }
}

/// v0.2.0 (K14, K15): which direction of a device another process uses, as a `skipBusy` snapshot read it. `.capture` leaves the output
/// side free, `.playback` the input side. `.unknown`: the busy probe failed: the device may be busy in either direction, so it is
/// identity only and is never read as free. Round 20: only bit 0 (capture) and bit 1 (playback) of the word are video busyness; the
/// serial-port bit (4) and any other bit are not (the raw word is `DeviceCapabilities.busyWord`).
public enum DeviceBusyState: Equatable, Sendable {
    case free, capture, playback, both, unknown

    /// NEGATIVE CONTROL for the checks only: true reads the whole word, so the serial-port bit makes the state `.unknown` (before round 20).
    nonisolated(unsafe) public static var wrongSerialBitIsVideo = false

    init(word: Int) {
        switch DeviceBusyState.wrongSerialBitIsVideo ? word : word & 3 {
        case 0: self = .free
        case 1: self = .capture
        case 2: self = .playback
        case 3: self = .both
        default: self = .unknown
        }
    }
}

/// Where the PersistentID of a hot-plug arrival was read (K5, K11). The bridge reads the identity once per arrival: the snapshot's
/// when that read succeeded, else the arrival callback's own read, else there is none (ID 0).
public enum ArrivalIdentitySource: String, Equatable, Sendable {
    case snapshot
    case callback
    /// The word is "none". Not named `none`: that would read as `Optional.none` when compared with an optional.
    case noIdentity = "none"
}

public struct DeviceSnapshot: Codable, Equatable, Sendable {
    public static let supportedSchema = 1

    public struct Host: Codable, Equatable, Sendable {
        public let model: String
        public let macOS: String

        public init(model: String, macOS: String) {
            self.model = model
            self.macOS = macOS
        }
    }

    /// Identity of one device or sub-device. Every key is required, so a dump without `persistentID` is refused.
    public struct Identity: Codable, Equatable, Sendable {
        public let modelName: Query<String>
        public let displayName: Query<String>
        public let persistentID: Query<Int64>
        public let topologicalID: Query<Int64>
        public let deviceGroupID: Query<Int64>
        public let numberOfSubDevices: Query<Int64>
        public let subDeviceIndex: Query<Int64>
        public let deviceInterface: Query<Int64>
        public let duplex: Query<Int64>
        public let profileID: Query<Int64>

        public init(modelName: Query<String>, displayName: Query<String>, persistentID: Query<Int64>,
                    topologicalID: Query<Int64>, deviceGroupID: Query<Int64>, numberOfSubDevices: Query<Int64>,
                    subDeviceIndex: Query<Int64>, deviceInterface: Query<Int64>, duplex: Query<Int64>,
                    profileID: Query<Int64>) {
            self.modelName = modelName
            self.displayName = displayName
            self.persistentID = persistentID
            self.topologicalID = topologicalID
            self.deviceGroupID = deviceGroupID
            self.numberOfSubDevices = numberOfSubDevices
            self.subDeviceIndex = subDeviceIndex
            self.deviceInterface = deviceInterface
            self.duplex = duplex
            self.profileID = profileID
        }
    }

    public struct Profile: Codable, Equatable, Sendable {
        public let profileID: Query<Int64>
        public let active: Query<Bool>
    }

    public struct FrameRate: Codable, Equatable, Sendable {
        public let duration: Int64
        public let timeScale: Int64
    }

    /// One `DoesSupportVideoMode` call. `supported` and `actualMode` exist only when the call itself succeeded (`hr` 0x00000000).
    public struct Probe: Codable, Equatable, Sendable {
        public let connection: String
        public let connectionBit: Int64
        public let pixelFormat: String
        public let flagsRequested: Int64
        public let hr: String
        public let supported: Bool?
        public let actualMode: String?
    }

    public struct DisplayMode: Codable, Equatable, Sendable {
        /// The mode's FourCC as the device reports it ("Hp50"), or "0x........" when it is not four printable characters.
        public let fourCC: String
        public let name: Query<String>
        public let width: Int64
        public let height: Int64
        public let frameRate: Query<FrameRate>
        /// What the device reports for `GetFieldDominance`: "prog", "lowr", "uppr", "psf ", "unknown" or "0x........".
        public let fieldDominance: String
        public let flags: Int64
        public let support: [Probe]
    }

    public struct Side: Codable, Equatable, Sendable {
        public let displayModes: Query<[DisplayMode]>
    }

    public struct Device: Codable, Equatable, Sendable {
        public let identity: Identity
        public let attributes: [String: Query<JSONValue>]
        public let profiles: Query<[Profile]>
        public let output: Query<Side>
        public let input: Query<Side>
        public let status: Query<[String: Query<JSONValue>]>
        public let configuration: Query<[String: Query<JSONValue>]>
        /// v0.2.0 (K11): only in the one-device snapshot of a hot-plug arrival: where the arrival's PersistentID came from, as the
        /// word the bridge wrote ("snapshot", "callback" or "none"). nil in every other document. See `arrivalIdentitySource`.
        public let identitySource: String?
        /// v0.2.0 (K14, K15): the busy probe of a snapshot read with `skipBusy`, as a query like any other read: the busy word (bit 0
        /// capture, bit 1 playback, see `DeckLinkBusy`), or a failed read. nil when the document has none (older, or no `skipBusy`).
        public let busy: Query<Int>?

        public var persistentID: Int64? { identity.persistentID.value }
        /// The typed `identitySource`; nil when the document has none (not an arrival) or the word is not known.
        public var arrivalIdentitySource: ArrivalIdentitySource? { identitySource.flatMap(ArrivalIdentitySource.init(rawValue:)) }
        public var displayName: String? { identity.displayName.value }
        public var modelName: String? { identity.modelName.value }
        /// The one busy model of K14 and K15; nil when the document has no busy probe. A failed probe is `.unknown`, never `.free`.
        /// Round 20: the raw busy word of the probe, nil when the document has no probe or the probe failed.
        public var busyWord: Int64? {
            guard let busy, busy.ok, let word = busy.value else { return nil }
            return Int64(word)
        }
        public var busyState: DeviceBusyState? {
            guard let busy else { return nil }
            guard busy.ok, let word = busy.value else { return .unknown }
            return DeviceBusyState(word: word)
        }
        public var hasOutput: Bool { output.ok }
        public var hasInput: Bool { input.ok }

        /// The duplex attribute as a word ("full", "half", "simplex", "inactive"), nil when unreadable or unknown.
        public var duplexName: String? {
            guard let raw = identity.duplex.value else { return nil }
            switch UInt32(truncatingIfNeeded: raw) {
            case 0x6478_6675: return "full"
            case 0x6478_6861: return "half"
            case 0x6478_7370: return "simplex"
            case 0x6478_696E: return "inactive"
            default: return nil
            }
        }
    }

    public let schema: Int
    public let tool: String
    public let sdkHeaders: String
    /// The Desktop Video API version string, nil when the device library did not report one.
    public let runtime: String?
    /// ISO-8601 time of the dump. A diff of two dumps ignores this field.
    public let capturedAt: String
    public let host: Host
    public let devices: [Device]

    public init(schema: Int = DeviceSnapshot.supportedSchema, tool: String = "mkwall-devices", sdkHeaders: String,
                runtime: String?, capturedAt: String, host: Host, devices: [Device]) {
        self.schema = schema
        self.tool = tool
        self.sdkHeaders = sdkHeaders
        self.runtime = runtime
        self.capturedAt = capturedAt
        self.host = host
        self.devices = devices
    }

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        /// The document is not valid JSON, or a required key is missing or has the wrong type.
        case malformed(String)
        /// The document's `schema` is not 1.
        case unsupportedSchema(Int)

        public var description: String {
            switch self {
            case .malformed(let detail): return "device snapshot is malformed: \(detail)"
            case .unsupportedSchema(let n): return "device snapshot schema \(n) is not supported (this build reads schema \(DeviceSnapshot.supportedSchema))"
            }
        }
    }

    private struct SchemaProbe: Decodable { let schema: Int }

    /// How many times `JSONDecoder.decode` has run inside `decode` since the process started (round 8, for the checks: an arrival
    /// document is decoded once). Counted at each decoder call, not at each `decode(_:)` call.
    public static var decodeCount: Int { decodeTally.value }

    public static func decode(_ data: Data) throws -> DeviceSnapshot {
        let decoder = JSONDecoder()
        do {
            // One decoder pass on the way that works; the schema is read off the model. Only a document that does not decode as
            // this model is probed, so that a document of another schema is told apart from a malformed one.
            decodeTally.add()
            let snapshot = try decoder.decode(DeviceSnapshot.self, from: data)
            guard snapshot.schema == supportedSchema else { throw DecodeError.unsupportedSchema(snapshot.schema) }
            return snapshot
        } catch let error as DecodeError {
            throw error
        } catch {
            decodeTally.add()
            if let probe = try? decoder.decode(SchemaProbe.self, from: data), probe.schema != supportedSchema {
                throw DecodeError.unsupportedSchema(probe.schema)
            }
            throw DecodeError.malformed(String(describing: error))
        }
    }

    /// Deterministic JSON: sorted keys, 2-space indent, trailing newline.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }

    /// Display-mode FourCCs (output and input sides) that `DeckLinkTables` does not know. They are kept in the model and
    /// listed here, never dropped: an unknown mode on a real device means the tables need a look.
    public func modeFourCCsUnknownToTables() -> [String] {
        var unknown = Set<String>()
        for device in devices {
            for side in [device.output, device.input] {
                for mode in side.value?.displayModes.value ?? [] where DeckLinkTables.displayMode(fourCC: mode.fourCC) == nil {
                    unknown.insert(mode.fourCC)
                }
            }
        }
        return unknown.sorted()
    }
}

private final class DecodeTally: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
private let decodeTally = DecodeTally()
