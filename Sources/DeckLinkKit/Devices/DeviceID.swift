import Foundation

/// Which card: the persistent ID, never a name or an index. `fallback` is used only when the persistent ID reads 0 (some models answer
/// 0 on removal) and then only when model and display name match exactly one device.
public struct DeviceID: Hashable, Sendable, Codable {
    public var persistentID: Int64
    public var fallback: Fallback?

    /// Equality and hashing compare model and display name by their UTF-16 code units, like the watcher's identity: two spellings that
    /// Swift's `String` calls equal (U+1D15E and U+1D157 U+1D165) are two different outputs and two different IDs. Codable is unchanged.
    public struct Fallback: Hashable, Sendable, Codable {
        public var modelName: String
        public var displayName: String
        public init(modelName: String, displayName: String) {
            self.modelName = modelName
            self.displayName = displayName
        }

        public static func == (lhs: Fallback, rhs: Fallback) -> Bool {
            if DeviceID.wrongComparesFallbackAsStrings { return lhs.modelName == rhs.modelName && lhs.displayName == rhs.displayName }
            return lhs.modelName.utf16.elementsEqual(rhs.modelName.utf16) && lhs.displayName.utf16.elementsEqual(rhs.displayName.utf16)
        }

        public func hash(into hasher: inout Hasher) {
            if DeviceID.wrongComparesFallbackAsStrings { hasher.combine(modelName); hasher.combine(displayName); return }
            hasher.combine(Array(modelName.utf16))
            hasher.combine(Array(displayName.utf16))
        }
    }

    public init(persistentID: Int64, fallback: Fallback? = nil) {
        self.persistentID = persistentID
        self.fallback = fallback
    }

    /// Builds the ID from a `DeviceRef`. With ID 0 the fallback carries `ref.displayName`: when the arrival's display name could not be
    /// read, that is the model name as a stand-in (see `DeviceCapabilities.displayNameRead`) and names no output: an ID built from it
    /// can select another card that reads that name. Prefer `init?(_ capabilities:)`, which refuses that case.
    public init(_ ref: DeviceRef) {
        persistentID = ref.persistentID
        fallback = ref.persistentID == 0 ? Fallback(modelName: ref.modelName, displayName: ref.displayName) : nil
    }
}

extension DeviceID {
    /// NEGATIVE CONTROL for the checks only: true reproduces the old rule, the substituted name is a name.
    nonisolated(unsafe) public static var wrongAcceptsUnreadName = false

    /// NEGATIVE CONTROL for the checks only (round 12): true restores `String` equality and hashing for `Fallback` (canonically equal
    /// spellings are one ID).
    nonisolated(unsafe) public static var wrongComparesFallbackAsStrings = false

    /// Round 10: the ID of a device, or nil when it cannot be told apart: an ID of 0 whose display name was not read (the name in
    /// `ref` is then the model name, not a name of this output).
    public init?(_ capabilities: DeviceCapabilities) {
        if capabilities.ref.persistentID == 0 && !capabilities.displayNameRead && !DeviceID.wrongAcceptsUnreadName { return nil }
        self.init(capabilities.ref)
    }
}

public struct DeviceInfo: Sendable {
    public var id: DeviceID
    public var modelName: String
    public var displayName: String
    /// Output/input, connectors, modes per direction, pixel formats per mode, Level A/B, keying, audio channels.
    public var capabilities: DeviceCapabilities

    /// `id` is built from `capabilities.ref` as before (released API), so for an ID-0 card whose display name was not read it carries the
    /// model name as a stand-in and is NOT an identity: it can select another card named like the model. `id` is an identity only when
    /// `DeviceID(capabilities)` is non-nil. `DeviceWatcher` never lists or announces such a card (`unidentifiedArrivals` counts it).
    public init(capabilities: DeviceCapabilities) {
        self.capabilities = capabilities
        modelName = capabilities.ref.modelName
        displayName = capabilities.ref.displayName
        id = DeviceID(capabilities.ref)
    }
}
