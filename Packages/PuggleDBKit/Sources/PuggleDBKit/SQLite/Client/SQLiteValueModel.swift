import Foundation
internal import CSQLite

/// How SQLite's columns and values arrive in the shared relational model.
///
/// SQLite is dynamically typed: a column's declared type only gives it an affinity, and each value keeps its own storage
/// class. So a value's text is made from its storage class, whatever the column's category says:
/// - NULL is nil; INTEGER is its decimal digits ("-42"); REAL is the shortest text that reads back as the same number
///   ("0.1", "1e-07", "inf" and "-inf" for SQLite's infinities); TEXT is the text as stored; BLOB is `0x` and upper-case
///   hex digits ("0x00FF").
/// - A column's type (`columnType(declared:)`) is its declared type as written (`name`), its affinity in `nativeID`
///   ("INTEGER", "TEXT", "BLOB", "REAL", "NUMERIC"; empty without a declared type), and a category from SQLite's affinity
///   rules, with names that say more within NUMERIC (DECIMAL, BOOLEAN, DATE, TIME, DATETIME, TIMESTAMP, JSON, UUID)
///   taking theirs. A column of a result without a declared type (an expression) takes its category from its first
///   value's storage class.
enum SQLiteValueModel {
    /// SQLite's five affinities.
    enum Affinity: String, Sendable {
        case integer = "INTEGER", text = "TEXT", blob = "BLOB", real = "REAL", numeric = "NUMERIC"

        /// The affinity SQLite gives a declared type, by its rules (the first that applies): INT gives INTEGER; CHAR, CLOB
        /// or TEXT give TEXT; BLOB or no type give BLOB; REAL, FLOA or DOUB give REAL; anything else NUMERIC.
        init(declaredType: String) {
            let type = declaredType.uppercased()
            if type.contains("INT") {
                self = .integer
            } else if type.contains("CHAR") || type.contains("CLOB") || type.contains("TEXT") {
                self = .text
            } else if type.contains("BLOB") || type.trimmingCharacters(in: .whitespaces).isEmpty {
                self = .blob
            } else if type.contains("REAL") || type.contains("FLOA") || type.contains("DOUB") {
                self = .real
            } else {
                self = .numeric
            }
        }
    }

    /// A declared column's type in the shared model; nil (or empty) for a column without one.
    static func columnType(declared: String?) -> RelationalColumnType {
        guard let declared, !declared.trimmingCharacters(in: .whitespaces).isEmpty else {
            return RelationalColumnType(name: "", category: .other)
        }
        let affinity = Affinity(declaredType: declared)
        return RelationalColumnType(name: declared, category: category(declared: declared, affinity: affinity), nativeID: affinity.rawValue)
    }

    /// The category of a column without a declared type, from the storage class of its first value
    /// (`SQLITE_INTEGER` 1, `SQLITE_FLOAT` 2, `SQLITE_TEXT` 3, `SQLITE_BLOB` 4, `SQLITE_NULL` 5).
    static func category(storageClass: Int32) -> RelationalValueCategory {
        switch storageClass {
        case 1: .integer
        case 2: .floatingPoint
        case 3: .text
        case 4: .binary
        default: .other
        }
    }

    private static func category(declared: String, affinity: Affinity) -> RelationalValueCategory {
        switch affinity {
        case .integer: return .integer
        case .text: return .text
        case .blob: return .binary
        case .real: return .floatingPoint
        case .numeric: break
        }
        let type = declared.uppercased()
        if type.contains("BOOL") { return .boolean }
        if type.contains("DATETIME") || type.contains("TIMESTAMP") { return .timestamp }
        if type.contains("DATE") { return .date }
        if type.contains("TIME") { return .time }
        if type.contains("JSON") { return .json }
        if type.contains("UUID") || type.contains("GUID") { return .uuid }
        return .decimal
    }

    /// Bytes as `0x` and upper-case hex digits, as SQLite's blobs are written.
    static func hex(_ bytes: UnsafeRawBufferPointer) -> String {
        let digits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var text = [UInt8](repeating: 0, count: 2 + bytes.count * 2)
        text[0] = UInt8(ascii: "0")
        text[1] = UInt8(ascii: "x")
        for (index, byte) in bytes.enumerated() {
            text[2 + index * 2] = digits[Int(byte >> 4)]
            text[3 + index * 2] = digits[Int(byte & 0x0F)]
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// A REAL's text: the shortest that reads back as the same number ("inf" and "-inf" for infinities; SQLite has no NaN).
    static func text(of value: Double) -> String {
        "\(value)"
    }

    /// The bytes `0x` and hex digits stand for ("0x00ff", "0X"), as blobs are written; nil for any other text.
    static func bytes(ofHex text: String) -> [UInt8]? {
        let utf8 = Array(text.utf8)
        guard utf8.count >= 2, utf8[0] == UInt8(ascii: "0"), utf8[1] | 0x20 == UInt8(ascii: "x"), utf8.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count / 2 - 1)
        var index = 2
        while index < utf8.count {
            guard let high = nibble(utf8[index]), let low = nibble(utf8[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    /// SQLite copies what's bound with it before the bind returns (`SQLITE_TRANSIENT`, a macro Swift can't import).
    static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }
}
