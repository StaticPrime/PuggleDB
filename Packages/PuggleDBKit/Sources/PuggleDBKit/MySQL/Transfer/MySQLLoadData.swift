import Foundation

/// `LOAD DATA LOCAL INFILE`’s side of a bulk load: the statement for a table’s columns, and rows written in the text
/// format it names (a tab between fields, a line feed after each row, `\` before a tab, line break, NUL or backslash in
/// a value, `\N` for NULL). Bytes travel as hex turned back with `UNHEX`, BIT values as binary digits turned into their
/// number with `CONV`, and vectors as their text turned back with `STRING_TO_VECTOR` (a VECTOR column takes no text), so
/// nothing depends on the file’s character set.
struct MySQLLoadDataPlan: Sendable {
    /// How a column’s values travel in the file.
    enum Field: Hashable, Sendable {
        /// As text, escaped.
        case text
        /// Bytes as hex digits, turned back into bytes with `UNHEX`.
        case hex
        /// A BIT value’s binary digits, turned into its number with `CONV`.
        case bits
        /// true and false as 1 and 0.
        case boolean
        /// A vector’s text (`[1,2.5]`), turned into the vector with `STRING_TO_VECTOR`.
        case vector
    }

    let table: RelationalObjectRef
    let columns: [RelationalColumnInfo]
    let fields: [Field]
    /// The name the statement asks for, which the local file provider answers and nothing else.
    let fileName: String
    /// The server is MariaDB, which turns a vector’s text into the vector with `VEC_FromText`.
    let isMariaDB: Bool

    init(table: RelationalObjectRef, columns: [RelationalColumnInfo], fileName: String = "puggledb-load-\(UUID().uuidString).tsv",
         isMariaDB: Bool = false) {
        self.table = table
        self.isMariaDB = isMariaDB
        self.columns = columns
        self.fileName = fileName
        fields = columns.map(Self.field)
    }

    /// How a column’s values travel: a BIT column’s (by its type’s name) as digits, bytes as hex, booleans as 1 or 0.
    static func field(for column: RelationalColumnInfo) -> Field {
        let name = column.type.name.trimmingCharacters(in: .whitespaces).lowercased()
        if column.type.category == .bitString || name == "bit" || name.hasPrefix("bit(") { return .bits }
        switch column.type.category {
        case .binary, .spatial: return .hex
        case .boolean: return .boolean
        case .vector: return .vector
        default: return .text
        }
    }

    /// `LOAD DATA LOCAL INFILE 'name' INTO TABLE … CHARACTER SET utf8mb4 FIELDS … LINES … (columns) SET …`, its
    /// terminators written in hex so the statement reads the same with or without `NO_BACKSLASH_ESCAPES`.
    var statement: String {
        var list: [String] = []
        var sets: [String] = []
        for (index, column) in columns.enumerated() {
            let name = MySQLTransferSQL.quote(column.name)
            switch fields[index] {
            case .text, .boolean:
                list.append(name)
            case .hex:
                list.append("@puggledb_v\(index)")
                sets.append("\(name) = UNHEX(@puggledb_v\(index))")
            case .bits:
                list.append("@puggledb_v\(index)")
                sets.append("\(name) = CAST(CONV(@puggledb_v\(index), 2, 10) AS UNSIGNED)")
            case .vector:
                list.append("@puggledb_v\(index)")
                sets.append("\(name) = \(isMariaDB ? "VEC_FromText" : "STRING_TO_VECTOR")(@puggledb_v\(index))")
            }
        }
        var sql = "LOAD DATA LOCAL INFILE '\(fileName)' INTO TABLE \(MySQLTransferSQL.qualifiedName(table)) CHARACTER SET utf8mb4"
            + " FIELDS TERMINATED BY X'09' ESCAPED BY X'5C' LINES TERMINATED BY X'0A' (" + list.joined(separator: ", ") + ")"
        if !sets.isEmpty { sql += " SET " + sets.joined(separator: ", ") }
        return sql
    }

    /// One row as a line of the file.
    func encode(_ row: RelationalRow, into buffer: inout [UInt8]) {
        for index in columns.indices {
            if index > 0 { buffer.append(0x09) }
            guard index < row.count, let value = row[index] else {
                buffer.append(UInt8(ascii: "\\"))
                buffer.append(UInt8(ascii: "N"))
                continue
            }
            switch fields[index] {
            case .text, .vector: Self.appendEscaped(value, into: &buffer)
            case .hex: buffer += Array(Self.hexDigits(of: value).utf8)
            case .bits: buffer += Array(Self.binaryDigits(of: value).utf8)
            case .boolean: Self.appendEscaped(Self.booleanDigit(value) ?? value, into: &buffer)
            }
        }
        buffer.append(0x0A)
    }

    /// A value’s UTF-8 bytes with a backslash before each backslash, and tab, line feed, carriage return and NUL as `\t`,
    /// `\n`, `\r` and `\0`.
    static func appendEscaped(_ value: String, into buffer: inout [UInt8]) {
        for byte in value.utf8 {
            switch byte {
            case UInt8(ascii: "\\"): buffer += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
            case 0x09: buffer += [UInt8(ascii: "\\"), UInt8(ascii: "t")]
            case 0x0A: buffer += [UInt8(ascii: "\\"), UInt8(ascii: "n")]
            case 0x0D: buffer += [UInt8(ascii: "\\"), UInt8(ascii: "r")]
            case 0x00: buffer += [UInt8(ascii: "\\"), UInt8(ascii: "0")]
            default: buffer.append(byte)
            }
        }
    }

    /// A binary value’s bytes as hex digits: its canonical `0x…` text without the prefix (a leading 0 added to an odd
    /// count), or for other text, the hex of its UTF-8 bytes.
    static func hexDigits(of value: String) -> String {
        if value.hasPrefix("0x") || value.hasPrefix("0X") {
            let digits = value.dropFirst(2)
            if digits.allSatisfy(\.isHexDigit) { return digits.count % 2 == 1 ? "0" + digits : String(digits) }
        }
        return MySQLTransferSQL.hex(value.utf8)
    }

    /// A BIT value as binary digits: its canonical digits, `b'…'` or `0b…` without their marks, true and false as 1 and
    /// 0, and a decimal number turned into binary.
    static func binaryDigits(of value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespaces)
        if let digit = booleanDigit(text), !["0", "1"].contains(text) { return digit }
        if (text.hasPrefix("b'") || text.hasPrefix("B'")), text.hasSuffix("'"), text.count >= 3 {
            text = String(text.dropFirst(2).dropLast())
        } else if text.hasPrefix("0b") || text.hasPrefix("0B") {
            text = String(text.dropFirst(2))
        }
        if !text.isEmpty, text.allSatisfy({ $0 == "0" || $0 == "1" }) { return text }
        if let number = UInt64(text) { return String(number, radix: 2) }
        return text
    }

    /// "1" for true, t, yes and on, "0" for false, f, no and off (in any case), 1 and 0 themselves; nil for anything else.
    static func booleanDigit(_ value: String) -> String? {
        switch value.lowercased() {
        case "1", "true", "t", "yes", "on": "1"
        case "0", "false", "f", "no", "off": "0"
        default: nil
        }
    }
}

/// Rows handed over a batch at a time from a stream, to one reader at a time: the LOAD DATA file, or INSERT statements
/// when the server never asked for the file.
final class MySQLRowSource: @unchecked Sendable {
    // Unchecked: one reader at a time (the client reading the file while its statement runs, or the INSERTs after it).
    private var iterator: AsyncThrowingStream<[RelationalRow], any Error>.AsyncIterator
    /// Rows read so far.
    private(set) var rowsRead = 0
    /// Whether anything has been read.
    private(set) var isStarted = false

    init(_ rows: AsyncThrowingStream<[RelationalRow], any Error>) {
        iterator = rows.makeAsyncIterator()
    }

    /// The next batch, or nil at the end.
    func next() async throws -> [RelationalRow]? {
        isStarted = true
        var iterator = self.iterator
        let batch = try await iterator.next()
        self.iterator = iterator
        rowsRead += batch?.count ?? 0
        return batch
    }

    /// The rest of the rows as the file’s bytes, about `chunkBytes` at a time.
    func fileData(_ plan: MySQLLoadDataPlan, chunkBytes: Int = 1 << 18) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream(unfolding: { [self] in
            var buffer: [UInt8] = []
            buffer.reserveCapacity(chunkBytes + 4096)
            while buffer.count < chunkBytes, let batch = try await self.next() {
                for row in batch { plan.encode(row, into: &buffer) }
            }
            return buffer.isEmpty ? nil : Data(buffer)
        })
    }
}
