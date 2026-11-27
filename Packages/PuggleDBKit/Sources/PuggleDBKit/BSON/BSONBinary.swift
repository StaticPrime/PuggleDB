import Foundation

/// BSON binary data with its subtype byte.
public struct BSONBinary: Sendable, Hashable {
    public var subtype: UInt8
    public var data: Data

    public init(subtype: UInt8, data: Data) {
        self.subtype = subtype
        self.data = data
    }

    /// Subtype 0x02, the deprecated "binary (old)" form, carries an extra length prefix in BSON.
    public static let oldBinarySubtype: UInt8 = 0x02
    /// Subtype 0x04, the standard UUID.
    public static let uuidSubtype: UInt8 = 0x04

    /// A standard (subtype 4) UUID from its 16 bytes.
    public init(uuid: UUID) {
        let value = uuid.uuid
        self.init(subtype: Self.uuidSubtype, data: Data([
            value.0, value.1, value.2, value.3, value.4, value.5, value.6, value.7,
            value.8, value.9, value.10, value.11, value.12, value.13, value.14, value.15,
        ]))
    }

    /// The UUID, when this is a well-formed subtype-4 value.
    public var uuid: UUID? {
        guard subtype == Self.uuidSubtype, data.count == 16 else { return nil }
        let b = Array(data)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
