import Foundation
@testable import PuggleDBKit

// Shared by the SQL Server value suites.

/// Hex helpers and a small reader for the TYPE_VARBYTE framing the codec writes, so tests can write values as hex and
/// round-trip what they encode.
enum SQLServerValueVectors {
    /// Bytes from hex text: `0x` optional, spaces ignored.
    static func bytes(_ hex: String) -> [UInt8] {
        var digits = hex.replacingOccurrences(of: " ", with: "")
        if digits.hasPrefix("0x") { digits.removeFirst(2) }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            bytes.append(UInt8(digits[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }

    /// Upper-case hex for bytes, no prefix.
    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    /// The canonical text of a value given as hex.
    static func text(_ hex: String, _ type: TDSTypeInfo, limit: Int? = nil, truncated: Bool = false) throws -> String? {
        try SQLServerValueCodec.text(of: TDSValue(bytes: Data(bytes(hex)), isTruncated: truncated), type: type, limit: limit).text
    }

    /// The canonical text of a value, and whether it was cut.
    static func cut(_ hex: String, _ type: TDSTypeInfo, limit: Int?, truncated: Bool = false) throws -> (String?, Bool) {
        let result = try SQLServerValueCodec.text(of: TDSValue(bytes: Data(bytes(hex)), isTruncated: truncated), type: type, limit: limit)
        return (result.text, result.isTruncated)
    }

    /// What `encode` writes, as hex.
    static func wire(_ text: String?, _ type: TDSTypeInfo, for target: TDSEncodingTarget = .parameter) throws -> String {
        hex(try SQLServerValueCodec.encode(text, as: type, for: target))
    }

    /// The data of an encoded value, without its framing; nil for its NULL marker.
    static func data(of encoded: Data, as type: TDSTypeInfo, for target: TDSEncodingTarget = .parameter) -> [UInt8]? {
        let bytes = [UInt8](encoded)
        let wire = type.sendable(for: target)
        if TDSValueEncoder.isPLP(wire) {
            let total = bytes.prefix(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
            if total == UInt64.max { return nil }
            var result: [UInt8] = []
            var index = 8
            while true {
                let chunk = Int(bytes[index..<index + 4].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
                index += 4
                if chunk == 0 { break }
                result += bytes[index..<index + chunk]
                index += chunk
            }
            return result
        }
        switch wire.type {
        case .bigChar, .bigVarChar, .nChar, .nVarChar, .bigBinary, .bigVarBinary, .vector:
            let length = Int(bytes[0]) | Int(bytes[1]) << 8
            return length == 0xFFFF ? nil : Array(bytes[2...])
        default:
            if wire.type.fixedLength != nil { return bytes }
            return bytes[0] == 0 && bytes.count == 1 ? nil : Array(bytes[1...])
        }
    }

    /// Encodes text and reads it back through the decoder, as a server would echo it.
    static func roundTrip(_ text: String, _ type: TDSTypeInfo) throws -> String? {
        let encoded = try SQLServerValueCodec.encode(text, as: type)
        let wire = type.sendable(for: .parameter)
        let value = data(of: encoded, as: type)
        return try SQLServerValueCodec.text(of: TDSValue(bytes: value.map { Data($0) }), type: wire, limit: nil).text
    }

    /// A collation from its five TDS bytes in hex.
    static func collation(_ hex: String) -> SQLServerCollation {
        SQLServerCollation(bytes: bytes(hex))!
    }
}
