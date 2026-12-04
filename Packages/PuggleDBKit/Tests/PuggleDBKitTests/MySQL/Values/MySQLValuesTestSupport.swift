import Foundation
@testable import PuggleDBKit

// Shared by the MySQL value suites.

/// Column definitions as the servers describe them, hex helpers, and shortcuts into the codec, so tests can write
/// values as the bytes a row carries.
enum MySQLValueVectors {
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

    /// A column definition, binary character set unless given, as the server would send it.
    static func column(_ type: MySQLFieldType, collation: UInt16 = MySQLCharacterSet.binaryID, length: UInt32 = 0, decimals: UInt8 = 0,
                       flags: MySQLColumnFlags = []) -> MySQLColumnDefinition {
        MySQLColumnDefinition(name: "v", characterSetID: collation, columnLength: length, type: type, flags: flags, decimals: decimals)
    }

    /// A text column in utf8mb4 (as results arrive after the server converts them).
    static func text(_ type: MySQLFieldType = .varString, length: UInt32 = 1020, flags: MySQLColumnFlags = []) -> MySQLColumnDefinition {
        column(type, collation: MySQLCharacterSet.utf8mb4DefaultID, length: length, flags: flags)
    }

    /// The canonical text of a text-protocol value given as hex.
    static func textRow(_ hex: String, _ column: MySQLColumnDefinition, limit: Int? = nil) throws -> String? {
        try MySQLValueCodec.text(fromTextProtocol: Data(bytes(hex)), column: column, limit: limit, spatialSystems: .builtIn).text
    }

    /// The canonical text of a text-protocol value given as text (its UTF-8 bytes).
    static func textRow(text: String, _ column: MySQLColumnDefinition, limit: Int? = nil) throws -> (String?, Bool) {
        let result = try MySQLValueCodec.text(fromTextProtocol: Data(text.utf8), column: column, limit: limit, spatialSystems: .builtIn)
        return (result.text, result.isTruncated)
    }

    /// The canonical text of a binary-protocol value given as hex.
    static func binaryRow(_ hex: String, _ column: MySQLColumnDefinition, limit: Int? = nil) throws -> String? {
        try MySQLValueCodec.text(fromBinaryProtocol: Data(bytes(hex)), column: column, limit: limit, spatialSystems: .builtIn).text
    }

    /// A value’s canonical text and whether it was cut, from either protocol.
    static func cut(_ hex: String, _ column: MySQLColumnDefinition, limit: Int?, binary: Bool = false) throws -> (String?, Bool) {
        let data = Data(bytes(hex))
        let result = binary ? try MySQLValueCodec.text(fromBinaryProtocol: data, column: column, limit: limit, spatialSystems: .builtIn)
            : try MySQLValueCodec.text(fromTextProtocol: data, column: column, limit: limit, spatialSystems: .builtIn)
        return (result.text, result.isTruncated)
    }

    /// A double’s 8 bytes as hex, little-endian, as a binary row carries it.
    static func doubleHex(_ value: Double) -> String {
        hex((0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * UInt64($0))) })
    }

    /// A float’s 4 bytes as hex, little-endian.
    static func floatHex(_ value: Float) -> String {
        hex((0..<4).map { UInt8(truncatingIfNeeded: value.bitPattern >> (8 * UInt32($0))) })
    }

    /// What `encodeParameter` sends, as (type, unsigned, hex of the bytes); "NULL" for no bytes.
    static func parameter(_ text: String?, _ type: RelationalColumnType?) throws -> (MySQLFieldType, Bool, String) {
        let result = try MySQLValueCodec.encodeParameter(text, type: type, spatialSystems: .builtIn)
        return (result.type, result.isUnsigned, result.data.map { hex($0) } ?? "NULL")
    }

    /// A column type from a type name, as the catalog would give it.
    static func type(_ name: String, collation: String? = nil) -> RelationalColumnType {
        MySQLValueCodec.columnType(forTypeName: name, collation: collation)
    }

    /// The semantics before connecting.
    static let semantics = MySQLValueSemantics(server: nil)
}
