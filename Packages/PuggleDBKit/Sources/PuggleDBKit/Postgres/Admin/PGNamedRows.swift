import Foundation

/// A result's rows, read by column name. The administration's queries name every column they read, and turn values
/// into text the same way on every server: dates as seconds since 1970 (`extract(epoch FROM …)`), which no DateStyle
/// or time zone changes, and lists as JSON arrays (`to_json`).
struct PGNamedRows {
    private let indexes: [String: Int]
    private let rows: [PGRow]

    init(_ result: PGResult) {
        var indexes: [String: Int] = [:]
        for (index, column) in result.columns.enumerated() where indexes[column.name] == nil {
            indexes[column.name] = index
        }
        self.indexes = indexes
        rows = result.rows
    }

    var all: [PGNamedRow] { rows.map { PGNamedRow(indexes: indexes, values: $0) } }
}

/// One row of a `PGNamedRows`.
struct PGNamedRow {
    let indexes: [String: Int]
    let values: PGRow

    /// The column's text: nil for NULL, and for a column the result doesn't have.
    func text(_ column: String) -> String? {
        guard let index = indexes[column], values.indices.contains(index) else { return nil }
        return values[index]
    }

    /// The column's text, which every row must have.
    func required(_ column: String) throws -> String {
        guard let text = text(column) else { throw DatabaseError.invalidReply(InvalidReplyError(field: column)) }
        return text
    }

    /// A boolean (`t` or `f`); `otherwise` for NULL.
    func flag(_ column: String, otherwise: Bool = false) -> Bool {
        switch text(column) {
        case "t"?: true
        case "f"?: false
        default: otherwise
        }
    }

    func int64(_ column: String) -> Int64? {
        text(column).flatMap { Int64($0) }
    }

    func int(_ column: String) -> Int? {
        text(column).flatMap { Int($0) }
    }

    func uint32(_ column: String) -> UInt32? {
        text(column).flatMap { UInt32($0) }
    }

    func double(_ column: String) -> Double? {
        text(column).flatMap { Double($0) }
    }

    /// A date from seconds since 1970; `infinity` is `.distantFuture` and `-infinity` `.distantPast`.
    func date(_ column: String) -> Date? {
        guard let seconds = double(column), !seconds.isNaN else { return nil }
        if seconds.isInfinite { return seconds > 0 ? .distantFuture : .distantPast }
        return Date(timeIntervalSince1970: seconds)
    }

    /// A JSON array of strings; empty for NULL.
    func strings(_ column: String) -> [String] {
        guard let text = text(column) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? []
    }

    /// A JSON array of process IDs; empty for NULL.
    func processIDs(_ column: String) -> [Int32] {
        guard let text = text(column) else { return [] }
        return (try? JSONDecoder().decode([Int32].self, from: Data(text.utf8))) ?? []
    }
}

/// What the administration's statements share.
enum PGStatementWriting {
    /// A role as GRANT, REVOKE and the like name it: `PUBLIC` for everyone, others quoted when they must be.
    static func grantee(_ role: String) -> String {
        role == "PUBLIC" ? "PUBLIC" : PostgresSQL.quoteIdentifier(role)
    }

    /// `text` in dollar quotes whose tag it doesn't hold: `$tag$…$tag$`, or `$tag1$…$tag1$` and so on.
    static func dollarQuoted(_ text: String, tag: String) -> String {
        var delimiter = "$\(tag)$"
        var number = 1
        while text.range(of: delimiter, options: .literal) != nil {
            delimiter = "$\(tag)\(number)$"
            number += 1
        }
        return delimiter + text + delimiter
    }

    /// `date` as a `timestamp with time zone` literal's text, in UTC: "2027-01-01 00:00:00+00", with the
    /// microseconds when it has them and "BC" before year 1. Dates are Gregorian however far back, as PostgreSQL's
    /// are; one earlier than the type holds (4714-11-24 BC) is `-infinity`, and one after the year 292,000 `infinity`.
    static func timestamp(_ date: Date) -> String {
        let microseconds = (date.timeIntervalSince1970 * 1_000_000).rounded()
        guard !microseconds.isNaN, microseconds >= -210_866_803_200_000_000 else { return "-infinity" }
        guard microseconds < Double(Int64.max) else { return "infinity" }
        let total = Int64(microseconds)
        let fraction = Int(((total % 1_000_000) + 1_000_000) % 1_000_000)
        let seconds = (total - Int64(fraction)) / 1_000_000
        let days = Int((seconds - ((seconds % 86_400) + 86_400) % 86_400) / 86_400)
        let time = Int(seconds - Int64(days) * 86_400)
        let (year, month, day) = civilDate(daysSince1970: days)
        func padded(_ value: Int, _ width: Int) -> String {
            let digits = String(value)
            return String(repeating: "0", count: max(width - digits.count, 0)) + digits
        }
        var text = padded(year > 0 ? year : 1 - year, 4) + "-" + padded(month, 2) + "-" + padded(day, 2) + " "
            + padded(time / 3600, 2) + ":" + padded(time / 60 % 60, 2) + ":" + padded(time % 60, 2)
        if fraction > 0 {
            var digits = padded(fraction, 6)
            while digits.hasSuffix("0") { digits.removeLast() }
            text += "." + digits
        }
        text += "+00"
        if year <= 0 { text += " BC" }
        return text
    }

    /// The proleptic Gregorian year (0 for 1 BC, -1 for 2 BC…), month and day of a day counted from 1970-01-01.
    static func civilDate(daysSince1970 days: Int) -> (year: Int, month: Int, day: Int) {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    /// `values` without repeats, in their first order, told apart scalar by scalar as PostgreSQL tells names apart: two
    /// that differ only in how an accent is written are both kept.
    static func unique(_ values: [String]) -> [String] {
        values.uniqueByScalars()
    }
}
