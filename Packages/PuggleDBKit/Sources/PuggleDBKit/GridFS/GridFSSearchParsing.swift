import Foundation

/// How the GridFS search field's text reads: as a name to find, an ID, a date or a size.
extension GridFSSearch {
    /// A case-insensitive regular expression matching the text anywhere, its special characters escaped.
    static func containing(_ text: String) -> BSONValue {
        .document(["$regex": .string(Condition.escaped(text)), "$options": .string("i")])
    }

    /// An ObjectId from 24 hex digits; else the text read as a value in shell syntax (`42`, `"a"`, `UUID("…")`); else
    /// the text itself, as a string.
    static func identifier(_ text: String) -> BSONValue {
        if let id = ObjectId(hex: text) { return .objectId(id) }
        if let value = try? ShellSyntax.parseValue(text) { return value }
        return .string(text)
    }

    /// "2024-03-01" as local midnight; with a time ("2024-03-01T14:30", "2024-03-01 14:30:15.250"), that local time;
    /// with a zone ("…Z", "…+02:00"), that moment.
    static func date(_ text: String) throws -> Date {
        guard let moment = BSONDate(iso8601: text) else {
            throw GridFSError.invalidSearch("“\(text)” isn’t a date. Write it as 2024-03-01.")
        }
        // The date takes the first ten characters; a zone after it says which moment it is.
        if text.dropFirst(10).contains(where: { "Zz+-".contains($0) }) { return moment.date }
        var universal = Calendar(identifier: .gregorian)
        universal.timeZone = .gmt
        let parts = universal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: moment.date)
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .current
        guard let date = local.date(from: parts) else {
            throw GridFSError.invalidSearch("“\(text)” isn’t a date. Write it as 2024-03-01.")
        }
        return date
    }

    /// Bytes per unit, by the unit's name in lowercase: none for bytes; KB, MB, GB and TB in powers of 1,000, and KiB,
    /// MiB, GiB and TiB in powers of 1,024.
    private static let units: [String: Decimal] = [
        "": 1, "b": 1, "byte": 1, "bytes": 1,
        "k": 1_000, "kb": 1_000, "m": 1_000_000, "mb": 1_000_000, "g": 1_000_000_000, "gb": 1_000_000_000,
        "t": 1_000_000_000_000, "tb": 1_000_000_000_000,
        "kib": 1_024, "mib": 1_048_576, "gib": 1_073_741_824, "tib": 1_099_511_627_776,
    ]

    /// A number of bytes, with a unit or without ("200 KB", "1.5 MiB", "3,000"): an Int64 when it's whole, else a
    /// Double.
    static func size(_ text: String) throws -> BSONValue {
        let lowered = text.lowercased()
        let numberEnd = lowered.firstIndex { !"0123456789.,".contains($0) } ?? lowered.endIndex
        let unit = lowered[numberEnd...].trimmingCharacters(in: .whitespaces)
        guard let multiplier = units[unit], let number = Self.number(String(lowered[..<numberEnd])) else {
            throw GridFSError.invalidSearch("“\(text)” isn’t a size. Write it as 200 KB or 1.5 MB.")
        }
        var bytes = number * multiplier
        var whole = Decimal()
        NSDecimalRound(&whole, &bytes, 0, .plain)
        if whole == bytes, let integer = Int64(whole.description) { return .int64(integer) }
        return .double(NSDecimalNumber(decimal: bytes).doubleValue)
    }

    /// Digits with an optional fraction after a point, the whole part perhaps grouped in threes by commas ("1,500").
    private static func number(_ text: String) -> Decimal? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        let groups = parts[0].split(separator: ",", omittingEmptySubsequences: false)
        if groups.count > 1 {
            guard (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        }
        let whole = groups.joined()
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        let digits = whole + fraction
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isWholeNumber }) else { return nil }
        return Decimal(string: (whole.isEmpty ? "0" : whole) + (fraction.isEmpty ? "" : "." + fraction), locale: Locale(identifier: "en_US_POSIX"))
    }
}
