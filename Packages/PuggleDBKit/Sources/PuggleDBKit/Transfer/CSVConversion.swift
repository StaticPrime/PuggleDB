import Foundation

/// Column names from a CSV header.
enum CSVColumnNames {
    static func placeholder(_ index: Int) -> String { "field_\(index)" }

    /// The header's names, trimmed: an empty one is `field_<index>`, and a name used before (scalar by scalar, as
    /// MongoDB tells field names apart) gets `_2`, `_3`… so every column keeps its own field.
    static func unique(_ header: [String]) -> [String] {
        var used = Set<ScalarName>()
        return header.enumerated().map { index, cell in
            let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? placeholder(index) : trimmed
            return claim(name, in: &used)
        }
    }

    /// `name`, or the first of `name_2`, `name_3`… not used yet.
    static func claim(_ name: String, in used: inout Set<String>) -> String {
        guard used.contains(name) else {
            used.insert(name)
            return name
        }
        var suffix = 2
        while used.contains("\(name)_\(suffix)") { suffix += 1 }
        used.insert("\(name)_\(suffix)")
        return "\(name)_\(suffix)"
    }

    /// `name`, or the first of `name_2`, `name_3`… not used yet, told apart from the used names by their scalars, as a
    /// server that keeps `é` and `e` with U+0301 apart does.
    static func claim(_ name: String, in used: inout Set<ScalarName>) -> String {
        guard used.contains(ScalarName(name)) else {
            used.insert(ScalarName(name))
            return name
        }
        var suffix = 2
        while used.contains(ScalarName("\(name)_\(suffix)")) { suffix += 1 }
        used.insert(ScalarName("\(name)_\(suffix)"))
        return "\(name)_\(suffix)"
    }
}

/// Finds a CSV column's type: the narrowest that every non-empty cell reads as without losing anything.
///
/// Int32, then Int64, then Double: a Double only for a plain decimal number whose digits a Double holds exactly, so
/// "007" and integers too big for an Int64 stay text. Booleans are true and false in any case; yes/no and 1/0 aren't
/// guessed, since a column of 0s and 1s is as often counts as flags, but a column chosen as Boolean reads them. Dates
/// are the first `CSVDateFormat` that reads every cell, and ObjectIds 24 hex digits. Decimal128 and JSON are never
/// guessed: the person chooses them.
struct CSVTypeDetector {
    static let candidates: [CSVValueType] = [.int32, .int64, .double, .bool, .objectId] + CSVDateFormat.allCases.map(CSVValueType.date)

    private var remaining = Array(repeating: true, count: candidates.count)
    private var sawValue = false

    /// A cell's text, after trimming; empty cells don't count.
    mutating func add(_ text: String) {
        guard !text.isEmpty else { return }
        sawValue = true
        for (index, type) in Self.candidates.enumerated() where remaining[index] {
            remaining[index] = CSVCells.readsExactly(text, as: type)
        }
    }

    var type: CSVValueType {
        guard sawValue, let index = remaining.firstIndex(of: true) else { return .string }
        return Self.candidates[index]
    }
}

/// A cell's text as a value of its column's type.
enum CSVCells {
    /// Whether `text` reads as `type` with nothing lost, for finding a column's type.
    static func readsExactly(_ text: String, as type: CSVValueType) -> Bool {
        switch type {
        case .string, .json: true
        case .int32: plainInteger(text).flatMap(Int32.init(exactly:)) != nil
        case .int64: plainInteger(text) != nil
        case .double: isExactDouble(text)
        case .decimal: Decimal128(text) != nil
        case .bool: ["true", "false"].contains(text.lowercased())
        case .objectId: ObjectId(hex: text) != nil
        case .date(let format): CSVDates.parse(text, format: format, exactly: true) != nil
        }
    }

    /// `text` as a value of `type`, or nil when it doesn't read as one. Number, date, ObjectId and Boolean cells may
    /// have spaces around them, and a number "+7" or "7.0" for an integer, or an exponent, but never leading zeros
    /// ("007" is a code, not 7), and a Double only the value it holds exactly. Booleans read true/false, yes/no and
    /// 1/0; a date's time past the millisecond is cut, as a BSON date holds no more.
    static func value(_ text: String, as type: CSVValueType) -> BSONValue? {
        if case .string = type { return .string(text) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case .string:
            return .string(text)
        case .int32:
            return integer(trimmed).flatMap(Int32.init(exactly:)).map(BSONValue.int32)
        case .int64:
            return integer(trimmed).map(BSONValue.int64)
        case .double:
            return double(trimmed).map(BSONValue.double)
        case .decimal:
            return Decimal128(trimmed).map(BSONValue.decimal128)
        case .bool:
            switch trimmed.lowercased() {
            case "true", "yes", "1": return .bool(true)
            case "false", "no", "0": return .bool(false)
            default: return nil
            }
        case .objectId:
            return ObjectId(hex: trimmed).map(BSONValue.objectId)
        case .date(let format):
            return CSVDates.parse(trimmed, format: format, exactly: false).map(BSONValue.date)
        case .json:
            var parser = ShellSyntaxParser(trimmed, mode: .json)
            if let value = try? parser.parseTopLevelValue() { return value }
            return try? ShellSyntax.parseValue(trimmed)
        }
    }

    /// Why a cell doesn't read as its column's type, in a sentence: "“abc” in price isn’t a Double."
    static func problem(_ text: String, field: String, type: CSVValueType) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .double = type, trimmed.utf8.allSatisfy({ isDigit($0) || "+-.eE".utf8.contains($0) }), let double = Double(trimmed),
           !double.isFinite || DecimalDigits(trimmed) != DecimalDigits(double.description) {
            return "\(TransferText.quoted(text)) in \(field) has more digits than a Double holds. Choose Decimal128 to keep them all."
        }
        return "\(TransferText.quoted(text)) in \(field) isn’t \(phrase(type))."
    }

    /// "an Int32", "a date (MM/DD/YYYY)": what a cell that doesn't read isn't.
    static func phrase(_ type: CSVValueType) -> String {
        switch type {
        case .string: "text"
        case .int32: "an Int32"
        case .int64: "an Int64"
        case .double: "a Double"
        case .decimal: "a Decimal128"
        case .bool: "a Boolean"
        case .objectId: "an ObjectId"
        case .date(let format): "a date (\(format.example))"
        case .json: "JSON or shell syntax"
        }
    }

    // MARK: Numbers

    /// "-?(0|[1-9][0-9]*)", but not "-0": an integer written plainly, so it reads back as the same text.
    private static func plainInteger(_ text: String) -> Int64? {
        let digits = text.hasPrefix("-") ? text.utf8.dropFirst() : text.utf8[...]
        guard !digits.isEmpty, digits.allSatisfy(isDigit) else { return nil }
        guard digits.first != UInt8(ascii: "0") || digits.count == 1 else { return nil }
        guard text != "-0" else { return nil }
        return Int64(text)
    }

    /// A whole number: "+7" and "7.0" read as 7, but "007" doesn't read, since its zeros would be lost.
    private static func integer(_ text: String) -> Int64? {
        var digits = text.utf8[...]
        let isNegative = digits.first == UInt8(ascii: "-")
        if isNegative || digits.first == UInt8(ascii: "+") { digits = digits.dropFirst() }
        if let point = digits.firstIndex(of: UInt8(ascii: ".")) {
            guard digits[digits.index(after: point)...].allSatisfy({ $0 == UInt8(ascii: "0") }) else { return nil }
            digits = digits[..<point]
        }
        guard !digits.isEmpty, digits.allSatisfy(isDigit), digits.first != UInt8(ascii: "0") || digits.count == 1 else { return nil }
        return Int64((isNegative ? "-" : "") + String(decoding: digits, as: UTF8.self))
    }

    /// A number with an exponent or a leading "+", Infinity or NaN, but not hexadecimal, not with leading zeros, and
    /// only one a Double holds exactly: "0.1" reads, "0.10000000000000001" doesn't.
    private static func double(_ text: String) -> Double? {
        switch text.lowercased() {
        case "nan": return .nan
        case "inf", "infinity", "+inf", "+infinity": return .infinity
        case "-inf", "-infinity": return -.infinity
        default:
            guard !text.isEmpty, text.utf8.allSatisfy({ isDigit($0) || "+-.eE".utf8.contains($0) }) else { return nil }
            let whole = text.utf8.drop { $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "-") }.prefix(while: isDigit)
            guard whole.first != UInt8(ascii: "0") || whole.count <= 1 else { return nil }
            guard let double = Double(text), double.isFinite, DecimalDigits(text) == DecimalDigits(double.description) else { return nil }
            return double
        }
    }

    /// A plain decimal number ("-12.50", "3") whose value a Double holds exactly: "0.1" is, "0.10000000000000001" isn't.
    private static func isExactDouble(_ text: String) -> Bool {
        let unsigned = text.hasPrefix("-") ? text.utf8.dropFirst() : text.utf8[...]
        let parts = unsigned.split(separator: UInt8(ascii: "."), maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, !whole.isEmpty, whole.allSatisfy(isDigit), whole.first != UInt8(ascii: "0") || whole.count == 1 else { return false }
        if parts.count == 2 { guard !parts[1].isEmpty, parts[1].allSatisfy(isDigit) else { return false } }
        guard let double = Double(text), double.isFinite else { return false }
        return DecimalDigits(text) == DecimalDigits(double.description)
    }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
}

/// A decimal number's significant digits and the power of ten of its last one, to compare numbers written
/// differently: "1.50" and "1.5" are the same, "1e-05" and "0.00001" too.
private struct DecimalDigits: Equatable {
    var isNegative: Bool
    var digits: [UInt8]
    var exponent: Int

    init?(_ text: String) {
        var bytes = Array(text.utf8)[...]
        isNegative = bytes.first == UInt8(ascii: "-")
        if isNegative || bytes.first == UInt8(ascii: "+") { bytes = bytes.dropFirst() }
        var exponent = 0
        if let marker = bytes.firstIndex(where: { $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E") }) {
            guard let value = Int(String(decoding: bytes[(marker + 1)...], as: UTF8.self)) else { return nil }
            exponent = value
            bytes = bytes[..<marker]
        }
        var digits: [UInt8] = []
        var sawPoint = false
        for byte in bytes {
            if byte == UInt8(ascii: ".") {
                sawPoint = true
            } else {
                digits.append(byte)
                if sawPoint { exponent -= 1 }
            }
        }
        digits.removeSubrange(..<(digits.firstIndex { $0 != UInt8(ascii: "0") } ?? digits.endIndex))
        while digits.last == UInt8(ascii: "0") {
            digits.removeLast()
            exponent += 1
        }
        if digits.isEmpty { exponent = 0 }
        self.digits = digits
        self.exponent = exponent
    }
}

/// Dates as CSV files write them, read in UTC unless they carry an offset.
enum CSVDates {
    /// Reads a date in `format`: its parts separated by `/`, `-` or `.` (ISO 8601 by `-` only), the year in four
    /// digits, and the month and day in one or two (two in ISO 8601). A time may follow after a space or `T`:
    /// `14:05`, `14:05:09`, `14:05:09.123`, with `AM` or `PM` except in ISO 8601, then `Z` or an offset such as
    /// `+01:00`.
    ///
    /// - Parameter exactly: refuse a time more precise than a millisecond, which a BSON date can't hold.
    static func parse(_ text: String, format: CSVDateFormat, exactly: Bool) -> BSONDate? {
        var scanner = DateScanner(Array(text.utf8))
        let year: Int, month: Int, day: Int
        switch format {
        case .iso8601:
            guard let y = scanner.digits(4...4), scanner.skip("-"), let m = scanner.digits(2...2), scanner.skip("-"), let d = scanner.digits(2...2) else {
                return nil
            }
            (year, month, day) = (y, m, d)
        case .yearMonthDay:
            guard let y = scanner.digits(4...4), let separator = scanner.separator(), let m = scanner.digits(1...2), scanner.skip(separator),
                  let d = scanner.digits(1...2) else { return nil }
            (year, month, day) = (y, m, d)
        case .monthDayYear:
            guard let m = scanner.digits(1...2), let separator = scanner.separator(), let d = scanner.digits(1...2), scanner.skip(separator),
                  let y = scanner.digits(4...4) else { return nil }
            (year, month, day) = (y, m, d)
        case .dayMonthYear:
            guard let d = scanner.digits(1...2), let separator = scanner.separator(), let m = scanner.digits(1...2), scanner.skip(separator),
                  let y = scanner.digits(4...4) else { return nil }
            (year, month, day) = (y, m, d)
        }
        var hour = 0, minute = 0, second = 0, millisecond = 0
        var zone = "Z"
        if !scanner.isAtEnd {
            guard scanner.skip("T") || scanner.skip("t") || scanner.skip(" ") else { return nil }
            guard let h = scanner.digits(format == .iso8601 ? 2...2 : 1...2), scanner.skip(":"), let m = scanner.digits(2...2) else { return nil }
            (hour, minute) = (h, m)
            if scanner.skip(":") {
                guard let s = scanner.digits(2...2) else { return nil }
                second = s
                if scanner.skip(".") {
                    guard let fraction = scanner.fraction(exactly: exactly) else { return nil }
                    millisecond = fraction
                }
            }
            if format != .iso8601 {
                let hadSpace = scanner.skip(" ")
                if let meridiem = scanner.meridiem() {
                    guard (1...12).contains(hour) else { return nil }
                    hour = hour % 12 + (meridiem == .pm ? 12 : 0)
                    _ = scanner.skip(" ")
                } else if hadSpace, scanner.isAtEnd {
                    return nil
                }
            }
            if !scanner.isAtEnd {
                guard let offset = scanner.zone() else { return nil }
                zone = offset
            }
        }
        guard scanner.isAtEnd, (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return nil }
        let iso = String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03d", year, month, day, hour, minute, second, millisecond) + zone
        return BSONDate(iso8601: iso)
    }
}

/// A cursor over a date's ASCII bytes.
private struct DateScanner {
    enum Meridiem { case am, pm }

    private let bytes: [UInt8]
    private var index = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { index == bytes.count }

    mutating func skip(_ character: Unicode.Scalar) -> Bool {
        guard index < bytes.count, bytes[index] == UInt8(ascii: character) else { return false }
        index += 1
        return true
    }

    /// `/`, `-` or `.`, whichever comes next.
    mutating func separator() -> Unicode.Scalar? {
        for separator: Unicode.Scalar in ["/", "-", "."] where skip(separator) { return separator }
        return nil
    }

    /// As many digits as `count` allows (at least its lower bound).
    mutating func digits(_ count: ClosedRange<Int>) -> Int? {
        var value = 0
        var taken = 0
        while taken < count.upperBound, index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
            value = value * 10 + Int(bytes[index] - UInt8(ascii: "0"))
            taken += 1
            index += 1
        }
        return taken >= count.lowerBound ? value : nil
    }

    /// Fraction digits as milliseconds. With `exactly`, digits past the third must be zeros.
    mutating func fraction(exactly: Bool) -> Int? {
        var milliseconds = 0
        var taken = 0
        while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
            let digit = Int(bytes[index] - UInt8(ascii: "0"))
            if taken < 3 {
                milliseconds = milliseconds * 10 + digit
            } else if exactly, digit != 0 {
                return nil
            }
            taken += 1
            index += 1
        }
        guard taken > 0 else { return nil }
        for _ in taken..<max(taken, 3) { milliseconds *= 10 }
        return milliseconds
    }

    mutating func meridiem() -> Meridiem? {
        guard index + 1 < bytes.count else { return nil }
        let first = bytes[index] | 0x20
        guard bytes[index + 1] | 0x20 == UInt8(ascii: "m"), first == UInt8(ascii: "a") || first == UInt8(ascii: "p") else { return nil }
        index += 2
        return first == UInt8(ascii: "a") ? .am : .pm
    }

    /// `Z`, or `±HH:MM`, `±HHMM` or `±HH`, as ISO 8601 writes it: "+01:00".
    mutating func zone() -> String? {
        if skip("Z") || skip("z") { return "Z" }
        guard index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") else { return nil }
        let sign = bytes[index] == UInt8(ascii: "+") ? "+" : "-"
        index += 1
        guard let hours = digits(2...2), hours <= 23 else { return nil }
        var minutes = 0
        if !isAtEnd {
            _ = skip(":")
            guard let value = digits(2...2), value <= 59 else { return nil }
            minutes = value
        }
        return sign + String(format: "%02d:%02d", hours, minutes)
    }
}

/// What a CSV row becomes: each included column's place in the document, worked out once from the column names.
///
/// With `nestsDottedNames`, a name with dots ("address.city") is a field of an embedded document; without, the dots
/// become "_". With `makesArrays` too, names ending in item numbers ("tags.0", "tags.1") make an array when the
/// numbers run 0, 1, 2… with no gap; otherwise the numbers are field names. An array cell left out (an empty cell,
/// when they're omitted) before the array's last value is null, so later values keep their places.
struct CSVDocumentPlan {
    private struct Field {
        var column: CSVColumn
        var name: String
    }

    private struct Node {
        var key: String
        var children: [Int] = []
        /// Children by their keys' scalars: `é` and `e` with U+0301 are two fields.
        var childByKey: [ScalarName: Int] = [:]
        /// The field whose cell is this node's own value.
        var field: Int?
        var isArray = false
    }

    private var fields: [Field] = []
    private var nodes = [Node(key: "")]
    let options: CSVImportOptions

    init(columns: [CSVColumn], options: CSVImportOptions) {
        self.options = options
        var used = Set<ScalarName>()
        for column in columns.sorted(by: { $0.index < $1.index }) where column.isIncluded {
            let base = options.nestsDottedNames ? column.name : column.name.replacingOccurrences(of: ".", with: "_")
            // Two columns never write the same field.
            let name = CSVColumnNames.claim(base, in: &used)
            fields.append(Field(column: column, name: name))
            var path = options.nestsDottedNames ? name.split(separator: ".", omittingEmptySubsequences: false).map(String.init) : [name]
            // No deeper than MongoDB's levels: the rest of a longer name is one field's name.
            if path.count > BSONNesting.maxLevels {
                path = Array(path.prefix(BSONNesting.maxLevels - 1)) + [path.dropFirst(BSONNesting.maxLevels - 1).joined(separator: ".")]
            }
            var node = 0
            for key in path {
                if let child = nodes[node].childByKey[ScalarName(key)] {
                    node = child
                } else {
                    nodes.append(Node(key: key))
                    nodes[node].children.append(nodes.count - 1)
                    nodes[node].childByKey[ScalarName(key)] = nodes.count - 1
                    node = nodes.count - 1
                }
            }
            nodes[node].field = fields.count - 1
        }
        if options.nestsDottedNames, options.makesArrays {
            for index in nodes.indices.dropFirst() where !nodes[index].children.isEmpty {
                let keys = nodes[index].children.map { nodes[$0].key }
                nodes[index].isArray = keys.sorted(by: Self.numericOrder) == (0..<keys.count).map(String.init)
            }
        }
    }

    private static func numericOrder(_ lhs: String, _ rhs: String) -> Bool {
        (Int(lhs) ?? .max, lhs) < (Int(rhs) ?? .max, rhs)
    }

    /// A cell's value, and whether it came from an empty cell (which never clashes with fields under it).
    private struct Cell {
        var value: BSONValue
        var isEmpty: Bool
    }

    enum Outcome {
        case document(BSONDocument)
        /// A cell that doesn't read, or a field that would be both a value and a document.
        case failure(String)
    }

    /// The document a row's cells make. A row whose cells are all empty makes an empty document, which an import
    /// leaves out, whatever empty cells become.
    func document(from cells: [String]) -> Outcome {
        var values: [Cell?] = []
        values.reserveCapacity(fields.count)
        if fields.allSatisfy({ trim($0.column.index < cells.count ? cells[$0.column.index] : "").isEmpty }) { return .document([:]) }
        for field in fields {
            let raw = field.column.index < cells.count ? cells[field.column.index] : ""
            let text = trim(raw)
            guard !text.isEmpty else {
                switch options.emptyCells {
                case .omit: values.append(nil)
                case .null: values.append(Cell(value: .null, isEmpty: true))
                case .emptyString: values.append(Cell(value: .string(""), isEmpty: true))
                }
                continue
            }
            guard let value = CSVCells.value(text, as: field.column.type) else {
                return .failure(CSVCells.problem(text, field: field.name, type: field.column.type))
            }
            values.append(Cell(value: value, isEmpty: false))
        }
        do {
            let root = try value(of: 0, values)
            return .document(root?.value.documentValue ?? [:])
        } catch {
            return .failure(error.message)
        }
    }

    private struct Clash: Error {
        var message: String
    }

    private func value(of index: Int, _ values: [Cell?]) throws(Clash) -> Cell? {
        let node = nodes[index]
        let own = node.field.flatMap { values[$0] }
        if index != 0, node.children.isEmpty { return own }
        var children: [(key: String, cell: Cell, field: Int?)] = []
        for child in node.children {
            if let cell = try value(of: child, values) { children.append((nodes[child].key, cell, firstField(under: child))) }
        }
        guard !children.isEmpty else { return index == 0 ? Cell(value: .document([:]), isEmpty: false) : own }
        // An empty cell yields to the other side: a value to fields under it, or those fields to a value.
        let hasValuesUnder = children.contains { !$0.cell.isEmpty }
        if let own, !own.isEmpty, let field = node.field {
            guard !hasValuesUnder else {
                let inner = children.first { !$0.cell.isEmpty }?.field.map { fields[$0].name } ?? children[0].key
                throw Clash(message: "\(fields[field].name) and \(inner) both have a value, but \(fields[field].name) can’t be both a value and a document.")
            }
            return own
        }
        if node.isArray {
            var elements = Array(repeating: BSONValue.null, count: (children.compactMap { Int($0.key) }.max() ?? -1) + 1)
            for child in children {
                if let position = Int(child.key) { elements[position] = child.cell.value }
            }
            return Cell(value: .array(elements), isEmpty: !hasValuesUnder)
        }
        return Cell(value: .document(BSONDocument(elements: children.map { BSONElement(key: $0.key, value: $0.cell.value) })), isEmpty: !hasValuesUnder)
    }

    /// The first field at or under a node, to name it in a clash.
    private func firstField(under index: Int) -> Int? {
        if let field = nodes[index].field { return field }
        for child in nodes[index].children {
            if let field = firstField(under: child) { return field }
        }
        return nil
    }

    private func trim(_ text: String) -> String {
        switch options.trimming {
        case .none: text
        case .leading: String(text.drop(while: \.isWhitespace))
        case .trailing: String(text.reversed().drop(while: \.isWhitespace).reversed())
        case .both: text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// A cell's text as the import reads it, after trimming.
    func trimmed(_ text: String) -> String { trim(text) }
}

/// Reads the start of a CSV source for the Import sheet, and the columns an import uses.
enum CSVAnalyzer {
    static func analyze(_ input: ImportInput, options: CSVImportOptions, limit: Int, chunkSize: Int) throws -> CSVAnalysis {
        let delimiter = try options.delimiter.flatMap { $0.isEmpty ? nil : $0 }
            ?? CSVDelimiterDetection.detect(in: input, skippedLines: options.skippedLines, qualifier: options.qualifier, chunkSize: chunkSize)
        var reader = CSVRecordReader(try ImportSources.text(input, chunkSize: chunkSize), delimiter: delimiter, qualifier: options.qualifier)
        try reader.skipLines(options.skippedLines)
        var header: [String]?
        if options.hasHeader, let record = try reader.next() {
            header = CSVColumnNames.unique(record.isBlank ? [] : record.cells)
        }
        var records: [CSVRecord] = []
        var issues: [TransferIssue] = []
        while records.count < limit, let record = try reader.next() {
            if record.isBlank { continue }
            if let problem = problem(with: record, columnCount: header?.count) {
                if issues.count < TransferReport.maxIssues { issues.append(problem) }
                continue
            }
            records.append(record)
        }
        let given = Dictionary(options.columns.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        let count = max(header?.count ?? records.map(\.cells.count).max() ?? 0, (options.columns.map(\.index).max() ?? -1) + 1)
        let plan = CSVDocumentPlan(columns: [], options: options)
        let columns = (0..<count).map { index -> CSVColumn in
            if let column = given[index] { return column }
            var detector = CSVTypeDetector()
            for record in records where index < record.cells.count {
                detector.add(plan.trimmed(record.cells[index]))
            }
            return CSVColumn(index: index, name: header?[index] ?? CSVColumnNames.placeholder(index), type: detector.type)
        }
        let documentPlan = CSVDocumentPlan(columns: columns, options: options)
        var documents: [BSONDocument] = []
        for record in records {
            switch documentPlan.document(from: record.cells) {
            case .document(let document):
                documents.append(document)
            case .failure(let message):
                if issues.count < TransferReport.maxIssues { issues.append(TransferIssue(location: DocumentLocation.row(record.row).description, message: message)) }
            }
        }
        return CSVAnalysis(delimiter: delimiter, columns: columns, rows: records.map(\.cells), documents: documents, issues: issues)
    }

    /// Why a record can't be imported at all, before its cells are read.
    static func problem(with record: CSVRecord, columnCount: Int?) -> TransferIssue? {
        let location = DocumentLocation.row(record.row).description
        if record.hasUnclosedQuote {
            return TransferIssue(location: location, message: "A quoted cell never closes, so this row runs to the end of the text.")
        }
        if record.hasInvalidText {
            return TransferIssue(location: location, message: "This row isn’t UTF-8 text.")
        }
        if let columnCount, record.cells.count > columnCount {
            return TransferIssue(location: location, message: "This row has \(record.cells.count) cells, more than the \(columnCount) columns.")
        }
        return nil
    }
}
