import Foundation

// Finding the card a stored route belongs to (T08a, R§12.2): PersistentID, then model name + TopologicalID, then ask.
// Never by display name: it is editable and identical for two units of the same model.

public enum DeviceMatch: Equatable, Sendable {
    case persistentID(DeviceCapabilities)
    case modelAndTopology(DeviceCapabilities)
    /// No safe match. `sameModel` lists the connected devices of the same model, to ask the operator from.
    case missing(sameModel: [DeviceCapabilities])
}

public enum DeviceMatcher {
    public static func match(_ ref: DeviceRef, in devices: [DeviceCapabilities]) -> DeviceMatch {
        if let exact = devices.first(where: { $0.ref.persistentID == ref.persistentID }) {
            return .persistentID(exact)
        }
        // The fallback needs an equal model name AND a non-nil equal TopologicalID (the port the unit sits on).
        if let topology = ref.topologicalID,
           let found = devices.first(where: { $0.ref.modelName == ref.modelName && $0.ref.topologicalID == topology }) {
            return .modelAndTopology(found)
        }
        return .missing(sameModel: devices.filter { $0.ref.modelName == ref.modelName })
    }

    /// The other sub-devices of the same card when `device` is half duplex (a half-duplex sub-device shares its connector
    /// with its peer: using it for output takes it from input). Same DeviceGroupID, other PersistentID; empty when the device
    /// is not half duplex or has no DeviceGroupID.
    ///
    /// UNVERIFIED pairing rule: it is assumed from the SDK's DeviceGroupID description until a DeckLink Duo 2 is on the bench.
    public static func halfDuplexPeers(of device: DeviceCapabilities, in devices: [DeviceCapabilities]) -> [DeviceCapabilities] {
        guard device.duplex == .half, let group = device.ref.deviceGroupID else { return [] }
        return devices.filter { $0.ref.deviceGroupID == group && $0.ref.persistentID != device.ref.persistentID }
    }
}
