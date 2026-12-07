import Foundation

/// A result's rows read by column name, as Redshift's system views send them. AWS says their layouts change between
/// releases, so every reader goes by name: a column the view doesn't have reads as nil, as NULL does, and names match
/// whatever their case ("Est_reduction_pct", "est_reduction_pct").
struct RedshiftHealthRows {
    let rows: [RedshiftHealthRow]

    init(_ result: RelationalResult) {
        var indexes: [String: Int] = [:]
        for (index, column) in result.columns.enumerated() where indexes[column.name.lowercased()] == nil {
            indexes[column.name.lowercased()] = index
        }
        rows = result.rows.map { RedshiftHealthRow(indexes: indexes, values: $0) }
    }
}

/// One row of a `RedshiftHealthRows`.
struct RedshiftHealthRow {
    let indexes: [String: Int]
    let values: RelationalRow

    /// Whether the result has the column at all (a newer column an older release doesn't send).
    func has(_ column: String) -> Bool { indexes[column.lowercased()] != nil }

    /// The column's text without the blanks CHAR columns pad it with; nil for NULL, an empty value and a column the
    /// result doesn't have.
    func text(_ column: String) -> String? {
        guard let index = indexes[column.lowercased()], values.indices.contains(index), let value = values[index] else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The column's text, empty for none.
    func string(_ column: String) -> String { text(column) ?? "" }

    /// A whole number, read from integer or numeric text ("12", "12.00", "1.2e3").
    func int64(_ column: String) -> Int64? {
        guard let text = text(column) else { return nil }
        if let value = Int64(text) { return value }
        guard let value = Double(text), value.isFinite, abs(value) < 9.2e18 else { return nil }
        return Int64(value.rounded())
    }

    func int(_ column: String) -> Int? {
        int64(column).flatMap { Int(exactly: $0) }
    }

    func double(_ column: String) -> Double? {
        text(column).flatMap { Double($0) }
    }

    /// A boolean as Redshift writes one: `t`/`f`, `true`/`false`, `y`/`n`, `1`/`0`; nil for NULL and other text.
    func flag(_ column: String) -> Bool? {
        switch text(column)?.lowercased() {
        case "t", "true", "y", "yes", "1": true
        case "f", "false", "n", "no", "0": false
        default: nil
        }
    }

    /// A timestamp as Redshift writes one ("2026-12-07 01:02:03.123456"), read as UTC, which the system views keep.
    func date(_ column: String) -> Date? {
        text(column).flatMap(RedshiftHealthRows.date(from:))
    }
}

extension RedshiftHealthRows {
    /// A timestamp's text as a date in UTC: "2026-12-07 01:02:03", with or without fractions of a second, a `T` between
    /// the day and the time, or a trailing `Z` or `+00`; a day alone is its midnight. Nil for anything else.
    static func date(from text: String) -> Date? {
        var text = text.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("Z") { text.removeLast() }
        if text.hasSuffix("+00") { text.removeLast(3) }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "T" })
        guard (1...2).contains(parts.count) else { return nil }
        let day = parts[0].split(separator: "-")
        guard day.count == 3, let year = Int(day[0]), let month = Int(day[1]), let dayOfMonth = Int(day[2]) else { return nil }
        var components = DateComponents(year: year, month: month, day: dayOfMonth, hour: 0, minute: 0, second: 0)
        var fraction = 0.0
        if parts.count == 2 {
            let time = parts[1].split(separator: ":")
            guard time.count == 3, let hour = Int(time[0]), let minute = Int(time[1]) else { return nil }
            let secondText = time[2]
            let whole = secondText.split(separator: ".", maxSplits: 1)
            guard let second = Int(whole[0]) else { return nil }
            if whole.count == 2 {
                guard let value = Double("0." + whole[1]) else { return nil }
                fraction = value
            }
            components.hour = hour
            components.minute = minute
            components.second = second
        }
        guard (1...12).contains(month), (1...31).contains(dayOfMonth), let date = utcCalendar.date(from: components) else { return nil }
        return date.addingTimeInterval(fraction)
    }

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()
}
