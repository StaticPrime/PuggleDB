import Foundation
import PuggleDBKit

/// Values read by their category alone, for a grid that hasn’t been given its kind’s semantics: text cut to fit,
/// numbers compared as numbers, binary as `0x…`. A kind’s own semantics (`dialect.values`) replace it before the grid
/// shows that kind’s rows.
nonisolated struct RelationalPlainValues: RelationalValueSemantics {
    func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        var cut = Substring(text)
        var wasCut = false
        if limit > 0, let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex {
            cut = text[..<end]
            wasCut = true
        }
        let result = cut.contains(where: \.isNewline) ? String(cut.map { $0.isNewline ? "⏎" : $0 }) : String(cut)
        return wasCut ? result + "…" : result
    }

    /// Numbers by value, everything else by its text; NULLs last.
    func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (left?, right?):
            if type.category.isNumeric, let first = Decimal(string: left), let second = Decimal(string: right) {
                return first == second ? .orderedSame : (first < second ? .orderedAscending : .orderedDescending)
            }
            return left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        }
    }

    /// Whole numbers and decimals must read as numbers; the server checks the rest.
    func problem(with text: String, for type: RelationalColumnType) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch type.category {
        case .integer where Int64(trimmed) == nil:
            return "“\(text)” isn’t a whole number."
        case .decimal where Decimal(string: trimmed) == nil, .floatingPoint where Double(trimmed) == nil:
            return "“\(text)” isn’t a number."
        default:
            return nil
        }
    }

    func editingText(_ text: String?, type: RelationalColumnType) -> String {
        text ?? ""
    }

    /// `0x…` hex.
    func bytes(of text: String, type: RelationalColumnType) -> Data? {
        let digits = Array((text.hasPrefix("0x") || text.hasPrefix("0X") ? String(text.dropFirst(2)) : text).utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        func value(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
            default: nil
            }
        }
        var data = Data(capacity: digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return nil }
            data.append(high * 16 + low)
            index += 2
        }
        return data
    }

    func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        "0x" + data.map { String(format: "%02X", $0) }.joined()
    }

    /// INSERTs in standard SQL, a row each: names in double quotes when they need them, numbers and booleans bare, the
    /// rest string literals.
    static func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow]) -> [String] {
        func quote(_ name: String) -> String {
            let plain = name.first.map { $0 == "_" || $0.isLetter } == true && name.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
            return plain ? name : "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let target = table.schema.isEmpty ? quote(table.name) : quote(table.schema) + "." + quote(table.name)
        let names = columns.map { quote($0.name) }.joined(separator: ", ")
        return rows.map { row in
            let values = columns.indices.map { index -> String in
                guard row.indices.contains(index), let value = row[index] else { return "NULL" }
                switch RelationalRowsText.kind(of: columns[index].type.category) {
                case .number where Decimal(string: value) != nil: return value
                case .boolean where ["t", "true", "1"].contains(value.lowercased()): return "TRUE"
                case .boolean where ["f", "false", "0"].contains(value.lowercased()): return "FALSE"
                default: return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
                }
            }
            return "INSERT INTO \(target) (\(names)) VALUES (\(values.joined(separator: ", ")));"
        }
    }
}
