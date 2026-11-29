import Foundation

/// A Redis Cluster's hash slots: which of the 16,384 slots a key belongs to.
public enum RedisSlots {
    public static let count = 16384

    /// The slot of a key: CRC16 (XMODEM) of the key modulo 16,384, or of the part between the first `{` and the
    /// next `}` when that part isn't empty, so `{user1}.cart` and `{user1}.orders` share a slot.
    public static func slot(for key: Data) -> Int {
        let bytes = Array(key)
        var hashed = bytes[...]
        if let open = bytes.firstIndex(of: 0x7B), let close = bytes[(open + 1)...].firstIndex(of: 0x7D), close > open + 1 {
            hashed = bytes[(open + 1)..<close]
        }
        return Int(crc16(hashed) & 0x3FFF)
    }

    public static func slot(for key: String) -> Int { slot(for: Data(key.utf8)) }

    /// CRC16-CCITT (XMODEM): polynomial 0x1021, starting from 0, as Redis Cluster uses it.
    static func crc16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }
}
