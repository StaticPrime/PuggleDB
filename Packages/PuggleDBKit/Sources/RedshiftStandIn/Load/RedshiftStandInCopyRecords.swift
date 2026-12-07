import Foundation

/// One field of a row COPY read from a load file.
struct RedshiftStandInCopyField: Sendable, Equatable {
    /// What a field holds: text from a text, CSV or fixed-width file, or one of JSON's kinds of value.
    enum Kind: Sendable, Equatable {
        case text
        case jsonString
        case jsonNumber
        case jsonBoolean
        /// A JSON object or array.
        case jsonNested
        case jsonNull
    }

    /// The field as written: what NULL AS and EMPTYASNULL look at, and STL_LOAD_ERRORS' raw_field_value. A JSON
    /// string's is its literal, quotes and escapes as written.
    var raw: [UInt8]
    /// The value, its quotes and escapes undone; a JSON object or array as compact JSON.
    var value: [UInt8]
    var kind: Kind

    init(raw: [UInt8], value: [UInt8], kind: Kind = .text) {
        self.raw = raw
        self.value = value
        self.kind = kind
    }

    /// A field written as its value.
    init(_ text: [UInt8]) {
        self.init(raw: text, value: text)
    }
}

/// A member of a JSON row's object.
struct RedshiftStandInCopyMember: Sendable, Equatable {
    var name: String
    var field: RedshiftStandInCopyField
}

/// Why COPY couldn't read a row or load one of its values, as STL_LOAD_ERRORS reports it
/// (dg/r_Load_Error_Reference.html).
struct RedshiftStandInCopyProblem: Error, Sendable, Equatable {
    /// The load error code: 1207 for an invalid digit, 1214 for a missing delimiter, and so on.
    var code: Int
    /// STL_LOAD_ERRORS' err_reason.
    var reason: String
    /// Where the problem is, in characters from 0: in the field, or in the row for a row that can't be read.
    var position: Int = 0
    /// The field it's in, from 0: the column it's reported against.
    var field: Int = 0
    /// Set for a value Redshift loads and the stand-in can't: the whole COPY is refused with this gap.
    var gap: String?
}

/// A row COPY read from a load file.
struct RedshiftStandInCopyRecord: Sendable, Equatable {
    /// The row's line in its file, from 1: the first line of a text or CSV row, and the last of a JSON object, as
    /// STL_LOAD_ERRORS' line_number counts them (dg/r_STL_LOAD_ERRORS.html).
    var line: Int
    /// The row as written, without its line break.
    var raw: [UInt8]
    /// Its fields in order: text, CSV and fixed-width rows.
    var fields: [RedshiftStandInCopyField] = []
    /// Its members in order: JSON rows.
    var members: [RedshiftStandInCopyMember] = []
    /// Why the row can't be read; nil when it can.
    var problem: RedshiftStandInCopyProblem?
}

/// Splits a load file into rows and fields as Redshift's COPY reads them (dg/copy-parameters-data-format.html,
/// dg/copy-parameters-data-conversion.html):
/// - IGNOREHEADER's lines are skipped at the start of every file, and IGNOREBLANKLINES skips lines holding only a line
///   feed;
/// - text: DELIMITER ('|' unless given) between fields. With ESCAPE a backslash makes the next character ordinary, a
///   line feed included. With REMOVEQUOTES a field in single or double quotes keeps the delimiters inside them and
///   loses its quotes, and one whose quote never closes can't be read;
/// - CSV: DELIMITER (',' unless given) between fields. A field in QUOTE characters ('"' unless given) may hold
///   delimiters, line breaks and doubled quote characters; white space between a delimiter and a quote is ignored; a
///   row may end in CR LF;
/// - FIXEDWIDTH: each field the given number of characters;
/// - JSON 'auto': one object a row, its members by name.
struct RedshiftStandInCopyReader: Sendable {
    let options: RedshiftStandInCopyOptions

    static let lineFeed = UInt8(ascii: "\n")
    static let carriageReturn = UInt8(ascii: "\r")
    static let backslash = UInt8(ascii: "\\")

    /// The rows of a file's bytes (decompressed and in UTF-8).
    func records(in bytes: [UInt8]) -> [RedshiftStandInCopyRecord] {
        var index = 0
        var line = 1
        var skipped = 0
        while skipped < options.ignoreHeader, index < bytes.count {
            while index < bytes.count, bytes[index] != Self.lineFeed { index += 1 }
            if index < bytes.count { index += 1 }
            line += 1
            skipped += 1
        }
        var records: [RedshiftStandInCopyRecord] = []
        if case .json = options.format {
            var scanner = RedshiftStandInJSONScanner(bytes, index: index, line: line)
            while let record = scanner.nextRow() { records.append(record) }
            return records
        }
        while index < bytes.count {
            if options.ignoreBlankLines, isBlankLine(bytes, at: index) {
                while bytes[index] != Self.lineFeed { index += 1 }
                index += 1
                line += 1
                continue
            }
            switch options.format {
            case .csv: records.append(csvRecord(bytes, &index, &line))
            case .fixedWidth(let widths): records.append(fixedWidthRecord(bytes, widths: widths, &index, &line))
            default: records.append(textRecord(bytes, &index, &line))
            }
        }
        return records
    }

    /// Whether the line at `index` holds only a line feed (CR LF too, in a CSV file).
    private func isBlankLine(_ bytes: [UInt8], at index: Int) -> Bool {
        if bytes[index] == Self.lineFeed { return true }
        return options.format == .csv && bytes[index] == Self.carriageReturn && index + 1 < bytes.count && bytes[index + 1] == Self.lineFeed
    }

    // MARK: Text

    private func textRecord(_ bytes: [UInt8], _ index: inout Int, _ line: inout Int) -> RedshiftStandInCopyRecord {
        let start = index
        let firstLine = line
        var fields: [RedshiftStandInCopyField] = []
        var fieldStart = index
        var value: [UInt8] = []
        var problem: RedshiftStandInCopyProblem?
        scan: while index < bytes.count {
            let byte = bytes[index]
            if byte == Self.lineFeed { break }
            if options.escape, byte == Self.backslash, index + 1 < bytes.count {
                value.append(bytes[index + 1])
                if bytes[index + 1] == Self.lineFeed { line += 1 }
                index += 2
                continue
            }
            if startsDelimiter(bytes, at: index) {
                fields.append(RedshiftStandInCopyField(raw: Array(bytes[fieldStart..<index]), value: value))
                value = []
                index += options.delimiter.count
                fieldStart = index
                continue
            }
            if options.removeQuotes, index == fieldStart, byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                // The quote closes where the same quote character comes before a delimiter or the end of the row.
                var end = index + 1
                var inner: [UInt8] = []
                var closed = false
                while end < bytes.count, bytes[end] != Self.lineFeed {
                    if options.escape, bytes[end] == Self.backslash, end + 1 < bytes.count {
                        inner.append(bytes[end + 1])
                        if bytes[end + 1] == Self.lineFeed { line += 1 }
                        end += 2
                        continue
                    }
                    if bytes[end] == byte, end + 1 == bytes.count || bytes[end + 1] == Self.lineFeed || startsDelimiter(bytes, at: end + 1) {
                        closed = true
                        break
                    }
                    inner.append(bytes[end])
                    end += 1
                }
                guard closed else {
                    problem = RedshiftStandInCopyProblem(code: 1216, reason: RedshiftStandInLoadSentences.unclosedQuote,
                                                         position: Self.characters(bytes[start..<index]), field: fields.count)
                    index = end
                    break scan
                }
                value = inner
                index = end + 1
                continue
            }
            value.append(byte)
            index += 1
        }
        fields.append(RedshiftStandInCopyField(raw: Array(bytes[fieldStart..<index]), value: value))
        let record = RedshiftStandInCopyRecord(line: firstLine, raw: Array(bytes[start..<index]), fields: fields, problem: problem)
        if index < bytes.count {
            index += 1
            line += 1
        }
        return record
    }

    // MARK: CSV

    private func csvRecord(_ bytes: [UInt8], _ index: inout Int, _ line: inout Int) -> RedshiftStandInCopyRecord {
        let start = index
        let firstLine = line
        let quote = options.quote
        var fields: [RedshiftStandInCopyField] = []
        var problem: RedshiftStandInCopyProblem?
        while true {
            let fieldStart = index
            var look = index
            while look < bytes.count, isSpace(bytes[look]), !startsDelimiter(bytes, at: look) { look += 1 }
            if look < bytes.count, bytes[look] == quote {
                var end = look + 1
                var inner: [UInt8] = []
                var closed = false
                while end < bytes.count {
                    let byte = bytes[end]
                    if byte == quote {
                        if end + 1 < bytes.count, bytes[end + 1] == quote {
                            inner.append(quote)
                            end += 2
                            continue
                        }
                        closed = true
                        end += 1
                        break
                    }
                    if byte == Self.lineFeed { line += 1 }
                    inner.append(byte)
                    end += 1
                }
                var after = end
                while after < bytes.count, isSpace(bytes[after]), !startsDelimiter(bytes, at: after) { after += 1 }
                guard closed, endsRow(bytes, at: after) || startsDelimiter(bytes, at: after) else {
                    problem = RedshiftStandInCopyProblem(code: 1216, reason: RedshiftStandInLoadSentences.invalidCSVQuote,
                                                         position: Self.characters(bytes[start..<min(after, bytes.count)]), field: fields.count)
                    index = after
                    while index < bytes.count, bytes[index] != Self.lineFeed { index += 1 }
                    break
                }
                fields.append(RedshiftStandInCopyField(raw: Array(bytes[fieldStart..<after]), value: inner))
                index = after
            } else {
                var end = fieldStart
                while end < bytes.count, bytes[end] != Self.lineFeed, !startsDelimiter(bytes, at: end) { end += 1 }
                var fieldEnd = end
                if end == bytes.count || bytes[end] == Self.lineFeed, fieldEnd > fieldStart, bytes[fieldEnd - 1] == Self.carriageReturn {
                    fieldEnd -= 1
                }
                fields.append(RedshiftStandInCopyField(Array(bytes[fieldStart..<fieldEnd])))
                index = end
            }
            guard index < bytes.count, startsDelimiter(bytes, at: index) else { break }
            index += options.delimiter.count
        }
        // The row ends at a line feed, a CR LF or the end of the file.
        var rawEnd = index
        if index < bytes.count, bytes[index] == Self.carriageReturn {
            index += 1
        } else if rawEnd > start, bytes[rawEnd - 1] == Self.carriageReturn {
            rawEnd -= 1
        }
        let record = RedshiftStandInCopyRecord(line: firstLine, raw: Array(bytes[start..<rawEnd]), fields: fields, problem: problem)
        if index < bytes.count, bytes[index] == Self.lineFeed {
            index += 1
            line += 1
        }
        return record
    }

    /// Whether a CSV row ends at `index`: the end of the file, a line feed, or a CR before either.
    private func endsRow(_ bytes: [UInt8], at index: Int) -> Bool {
        guard index < bytes.count else { return true }
        if bytes[index] == Self.lineFeed { return true }
        return bytes[index] == Self.carriageReturn && (index + 1 == bytes.count || bytes[index + 1] == Self.lineFeed)
    }

    private func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09
    }

    // MARK: Fixed width

    private func fixedWidthRecord(_ bytes: [UInt8], widths: [Int], _ index: inout Int, _ line: inout Int) -> RedshiftStandInCopyRecord {
        let start = index
        var end = index
        while end < bytes.count, bytes[end] != Self.lineFeed { end += 1 }
        var fields: [RedshiftStandInCopyField] = []
        var position = start
        for width in widths {
            guard position < end else { break }
            var stop = position
            var count = 0
            while stop < end, count < width {
                stop += 1
                while stop < end, bytes[stop] & 0xC0 == 0x80 { stop += 1 }
                count += 1
            }
            fields.append(RedshiftStandInCopyField(Array(bytes[position..<stop])))
            position = stop
        }
        let record = RedshiftStandInCopyRecord(line: line, raw: Array(bytes[start..<end]), fields: fields)
        index = end < bytes.count ? end + 1 : end
        line += 1
        return record
    }

    // MARK: Helpers

    private func startsDelimiter(_ bytes: [UInt8], at index: Int) -> Bool {
        let delimiter = options.delimiter
        guard index + delimiter.count <= bytes.count else { return false }
        for offset in delimiter.indices where bytes[index + offset] != delimiter[offset] { return false }
        return true
    }

    /// How many characters UTF-8 bytes hold (a byte that can't start a character counts as one).
    static func characters(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { $1 & 0xC0 == 0x80 ? $0 : $0 + 1 }
    }
}

// MARK: - JSON

/// JSON read byte by byte, as COPY's JSON 'auto' and SUPER columns read it (dg/copy-usage_notes-copy-from-json.html):
/// objects into members, and any value into compact JSON (no white space outside strings, strings as written).
struct RedshiftStandInJSONScanner {
    private struct Failure: Error {}

    let bytes: [UInt8]
    private(set) var index: Int
    /// The line `index` is on, from 1.
    private(set) var line: Int

    init(_ bytes: [UInt8], index: Int = 0, line: Int = 1) {
        self.bytes = bytes
        self.index = index
        self.line = line
    }

    /// A text's value as compact JSON, when it's one JSON value and nothing more: how COPY reads a SUPER field from a
    /// text or CSV file (dg/copy_json.html).
    static func compact(_ bytes: [UInt8]) -> [UInt8]? {
        var scanner = RedshiftStandInJSONScanner(bytes)
        var output: [UInt8] = []
        guard (try? scanner.appendCompact(&output)) != nil else { return nil }
        scanner.skipSpace()
        return scanner.index == bytes.count ? output : nil
    }

    /// The next row of a JSON 'auto' file: one object. A row that isn't an object, or isn't JSON, can't be read; the
    /// scanner goes on at the next line. Nil at the end.
    mutating func nextRow() -> RedshiftStandInCopyRecord? {
        skipSpace()
        guard index < bytes.count else { return nil }
        let start = index
        do {
            guard bytes[index] == UInt8(ascii: "{") else { throw Failure() }
            let members = try object()
            return RedshiftStandInCopyRecord(line: line, raw: Array(bytes[start..<index]), members: members)
        } catch {
            let position = RedshiftStandInCopyReader.characters(bytes[start..<min(index, bytes.count)])
            while index < bytes.count, bytes[index] != RedshiftStandInCopyReader.lineFeed { index += 1 }
            return RedshiftStandInCopyRecord(line: line, raw: Array(bytes[start..<index]),
                                             problem: RedshiftStandInCopyProblem(code: 1216, reason: RedshiftStandInLoadSentences.invalidJSON,
                                                                                 position: position))
        }
    }

    mutating func skipSpace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0D: index += 1
            case 0x0A:
                index += 1
                line += 1
            default: return
            }
        }
    }

    private var next: UInt8? {
        index < bytes.count ? bytes[index] : nil
    }

    /// An object's members, from its `{` to after its `}`.
    private mutating func object() throws -> [RedshiftStandInCopyMember] {
        index += 1
        var members: [RedshiftStandInCopyMember] = []
        skipSpace()
        if next == UInt8(ascii: "}") {
            index += 1
            return members
        }
        while true {
            skipSpace()
            guard next == UInt8(ascii: "\"") else { throw Failure() }
            let name = String(decoding: try string().value, as: UTF8.self)
            skipSpace()
            guard next == UInt8(ascii: ":") else { throw Failure() }
            index += 1
            skipSpace()
            members.append(RedshiftStandInCopyMember(name: name, field: try field()))
            skipSpace()
            switch next {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "}"):
                index += 1
                return members
            default: throw Failure()
            }
        }
    }

    /// The value at `index` as a row's field.
    private mutating func field() throws -> RedshiftStandInCopyField {
        switch next {
        case UInt8(ascii: "\""):
            let (value, raw) = try string()
            return RedshiftStandInCopyField(raw: raw, value: value, kind: .jsonString)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var output: [UInt8] = []
            try appendCompact(&output)
            return RedshiftStandInCopyField(raw: output, value: output, kind: .jsonNested)
        case UInt8(ascii: "t"), UInt8(ascii: "f"):
            let word = try literal()
            guard word == Array("true".utf8) || word == Array("false".utf8) else { throw Failure() }
            return RedshiftStandInCopyField(raw: word, value: word, kind: .jsonBoolean)
        case UInt8(ascii: "n"):
            let word = try literal()
            guard word == Array("null".utf8) else { throw Failure() }
            return RedshiftStandInCopyField(raw: word, value: [], kind: .jsonNull)
        default:
            let number = try number()
            return RedshiftStandInCopyField(raw: number, value: number, kind: .jsonNumber)
        }
    }

    /// Appends the value at `index` to `output` as compact JSON.
    private mutating func appendCompact(_ output: inout [UInt8]) throws {
        skipSpace()
        guard let first = next else { throw Failure() }
        switch first {
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            let close = first == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
            output.append(first)
            index += 1
            skipSpace()
            if next == close {
                output.append(close)
                index += 1
                return
            }
            while true {
                skipSpace()
                if first == UInt8(ascii: "{") {
                    guard next == UInt8(ascii: "\"") else { throw Failure() }
                    output += try string().raw
                    skipSpace()
                    guard next == UInt8(ascii: ":") else { throw Failure() }
                    index += 1
                    output.append(UInt8(ascii: ":"))
                }
                try appendCompact(&output)
                skipSpace()
                if next == UInt8(ascii: ",") {
                    output.append(UInt8(ascii: ","))
                    index += 1
                } else if next == close {
                    output.append(close)
                    index += 1
                    return
                } else {
                    throw Failure()
                }
            }
        case UInt8(ascii: "\""):
            output += try string().raw
        case UInt8(ascii: "t"), UInt8(ascii: "f"), UInt8(ascii: "n"):
            let word = try literal()
            guard ["true", "false", "null"].contains(String(decoding: word, as: UTF8.self)) else { throw Failure() }
            output += word
        default:
            output += try number()
        }
    }

    /// A string at `index`: its value with escapes undone, and its literal as written.
    private mutating func string() throws -> (value: [UInt8], raw: [UInt8]) {
        let start = index
        index += 1
        var value: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "\""):
                index += 1
                return (value, Array(bytes[start..<index]))
            case UInt8(ascii: "\\"):
                guard index + 1 < bytes.count else { throw Failure() }
                let escaped = bytes[index + 1]
                index += 2
                switch escaped {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): value.append(escaped)
                case UInt8(ascii: "b"): value.append(0x08)
                case UInt8(ascii: "f"): value.append(0x0C)
                case UInt8(ascii: "n"): value.append(0x0A)
                case UInt8(ascii: "r"): value.append(0x0D)
                case UInt8(ascii: "t"): value.append(0x09)
                case UInt8(ascii: "u"): value += Array(String(Character(try unicodeEscape())).utf8)
                default: throw Failure()
                }
            case 0x00..<0x20:
                throw Failure()
            default:
                value.append(byte)
                index += 1
            }
        }
        throw Failure()
    }

    private mutating func hexQuad() throws -> UInt32 {
        guard index + 4 <= bytes.count else { throw Failure() }
        var value: UInt32 = 0
        for byte in bytes[index..<(index + 4)] {
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - 0x30)
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - 0x61 + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - 0x41 + 10)
            default: throw Failure()
            }
            value = value * 16 + digit
        }
        index += 4
        return value
    }

    /// The character a `\u` escape names, a surrogate pair's two escapes together.
    private mutating func unicodeEscape() throws -> Unicode.Scalar {
        let first = try hexQuad()
        if (0xD800...0xDBFF).contains(first) {
            guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") else { throw Failure() }
            index += 2
            let second = try hexQuad()
            guard (0xDC00...0xDFFF).contains(second), let scalar = Unicode.Scalar(0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)) else {
                throw Failure()
            }
            return scalar
        }
        guard let scalar = Unicode.Scalar(first) else { throw Failure() }
        return scalar
    }

    /// A number as written: `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`.
    private mutating func number() throws -> [UInt8] {
        let start = index
        func digits() -> Int {
            let from = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            return index - from
        }
        if next == UInt8(ascii: "-") { index += 1 }
        let leadingZero = next == UInt8(ascii: "0")
        let whole = digits()
        guard whole > 0, !leadingZero || whole == 1 else { throw Failure() }
        if next == UInt8(ascii: ".") {
            index += 1
            guard digits() > 0 else { throw Failure() }
        }
        if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
            index += 1
            if next == UInt8(ascii: "+") || next == UInt8(ascii: "-") { index += 1 }
            guard digits() > 0 else { throw Failure() }
        }
        return Array(bytes[start..<index])
    }

    /// The run of ASCII letters at `index`: `true`, `false` or `null` where JSON allows them.
    private mutating func literal() throws -> [UInt8] {
        let start = index
        while index < bytes.count, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(bytes[index]) { index += 1 }
        guard index > start else { throw Failure() }
        return Array(bytes[start..<index])
    }
}
