import Foundation

/// Reads the fields of a server's descriptions of itself leniently. A count may arrive as an Int32, an Int64 or a
/// Double, depending on the server's version, the platform and whether a router added it up (`dbStats` sends its sizes
/// as Doubles), so every numeric type is taken; a field that's missing or of another type reads as nil.
enum StatusReading {
    /// A whole number from any numeric type. A Double is cut to its whole part; NaN, infinity and Doubles past Int64's
    /// range give nil.
    static func int64(_ value: BSONValue?) -> Int64? {
        switch value {
        case .int32(let int)?: Int64(int)
        case .int64(let int)?: int
        case .double(let double)?: double.isFinite ? Int64(exactly: double.rounded(.towardZero)) : nil
        default: nil
        }
    }

    static func int(_ value: BSONValue?) -> Int? {
        int64(value).flatMap { Int(exactly: $0) }
    }

    static func double(_ value: BSONValue?) -> Double? {
        switch value {
        case .int32(let int)?: Double(int)
        case .int64(let int)?: Double(int)
        case .double(let double)?: double
        default: nil
        }
    }

    /// A yes-or-no field, sent as a boolean or as a number.
    static func bool(_ value: BSONValue?) -> Bool? {
        value?.flag
    }

    static func date(_ value: BSONValue?) -> Date? {
        if case .date(let date)? = value { date.date } else { nil }
    }

    /// A string that isn't empty.
    static func text(_ value: BSONValue?) -> String? {
        guard let string = value?.stringValue, !string.isEmpty else { return nil }
        return string
    }

    /// A value as a person reads it in a list: a string as it is, a number as digits, anything else in shell syntax.
    static func label(_ value: BSONValue) -> String {
        switch value {
        case .string(let string): string
        case .int32, .int64: int64(value).map(String.init) ?? ShellSyntax.format(value)
        case .binary(let binary): binary.uuid?.uuidString.lowercased() ?? ShellSyntax.format(value)
        default: ShellSyntax.format(value)
        }
    }
}
