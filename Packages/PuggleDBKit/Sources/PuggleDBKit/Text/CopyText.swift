import Foundation

/// The text the results' Copy commands put on the pasteboard. Copy is
/// shell syntax, so it reads back as the same value; Copy as String is the bare text people
/// paste into tools that don't read shell syntax (its "raw" form here); documents are written as
/// the JSON view shows them.
public enum CopyText {
    /// Copy: one value in shell syntax, an object or array pretty-printed as the JSON view
    /// writes it.
    public static func value(_ value: BSONValue) -> String {
        var formatter = ShellSyntaxFormatter(style: .pretty)
        formatter.write(value)
        return formatter.rendering.text
    }

    /// Whether Copy as String applies: every value but an object or an array. Unlike
    /// `rawValue(_:)`, it formats nothing, so it's cheap enough for a menu's enabled state.
    public static func hasRawValue(_ value: BSONValue) -> Bool {
        switch value {
        case .document, .array: false
        default: true
        }
    }

    /// Copy as String: an ObjectId's hex, a date as the Table shows it, a string unquoted, Int64
    /// and Decimal128 digits, a UUID's string and other binary as base64. Nil for an object or an
    /// array, which have no raw form; every other value is written as Copy writes it.
    public static func rawValue(_ value: BSONValue) -> String? {
        switch value {
        case .objectId(let id): id.hex
        // ISO-8601 can't write a year past 9999, so such a date keeps its shell form, as on screen.
        case .date(let date): date.iso8601String ?? ShellSyntax.format(value)
        case .string(let string): string
        case .int64(let int): String(int)
        case .decimal128(let decimal): decimal.description
        case .binary(let binary): binary.uuid.map { $0.uuidString.lowercased() } ?? binary.data.base64EncodedString()
        case .document, .array: nil
        default: ShellSyntax.format(value)
        }
    }

    /// Copy or Copy as String for the values of one or more rows. One value is written as
    /// `value(_:)` or `rawValue(_:)` writes it; several go one per line, each object or array on
    /// one line. Nil when `raw` and a value has no raw form. Several values stop between two once
    /// `isCancelled` says so, leaving partial text for the caller to drop.
    public static func lines(_ values: [BSONValue], raw: Bool, stoppingWhen isCancelled: () -> Bool = { false }) -> String? {
        if values.count == 1, let only = values.first {
            return raw ? rawValue(only) : value(only)
        }
        var lines: [String] = []
        lines.reserveCapacity(values.count)
        for value in values {
            if isCancelled() { break }
            if raw {
                guard let line = rawValue(value) else { return nil }
                lines.append(line)
            } else {
                lines.append(ShellSyntax.format(value))
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Copy Document: one document exactly as the JSON view shows it; several as a list, which
    /// reads back as those documents in order. Several stop between two once `isCancelled` says
    /// so, leaving partial text for the caller to drop.
    public static func documents(_ documents: [BSONDocument], stoppingWhen isCancelled: () -> Bool = { false }) -> String {
        if documents.count == 1, let only = documents.first {
            return ShellSyntax.formatPretty(only)
        }
        var formatter = ShellSyntaxFormatter(style: .pretty)
        formatter.writeList(documents, stoppingWhen: isCancelled)
        return formatter.rendering.text
    }
}
