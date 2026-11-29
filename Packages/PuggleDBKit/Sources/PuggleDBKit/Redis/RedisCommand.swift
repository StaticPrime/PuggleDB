import Foundation

/// One argument of a command, as the bytes sent: text as UTF-8, numbers written out the way Redis reads them.
public struct RedisArgument: Hashable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    public var data: Data

    public init(_ data: Data) { self.data = data }
    public init(_ text: String) { data = Data(text.utf8) }
    public init(_ value: Int) { data = Data(String(value).utf8) }
    public init(_ value: Int64) { data = Data(String(value).utf8) }
    public init(_ value: Double) { data = Data(Self.text(value).utf8) }
    public init(stringLiteral value: String) { self.init(value) }
    public init(integerLiteral value: Int) { self.init(value) }

    /// A double as Redis reads and writes it: the shortest form that reads back exactly, `inf` and `-inf` for the
    /// infinities, and no ".0" on whole numbers (`3`, not `3.0`).
    public static func text(_ value: Double) -> String {
        if value == .infinity { return "inf" }
        if value == -.infinity { return "-inf" }
        if value.isNaN { return "nan" }
        if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
        return "\(value)"
    }
}

/// A command and its arguments, as sent: the name is the first argument.
public struct RedisCommand: Hashable, Sendable, CustomStringConvertible {
    public var arguments: [Data]

    public init(arguments: [Data]) { self.arguments = arguments }

    public init(_ name: String, arguments: [RedisArgument]) {
        self.arguments = [Data(name.utf8)] + arguments.map(\.data)
    }

    public init(_ name: String, _ arguments: RedisArgument...) {
        self.init(name, arguments: arguments)
    }

    /// The command's name in capitals ("GET", "CLIENT"); empty for a command with no arguments.
    public var name: String {
        arguments.first.map { String(decoding: $0, as: UTF8.self).uppercased() } ?? ""
    }

    /// The command as a line `RedisCommandLine.split` reads back: `SET "a key" value`.
    public var description: String { RedisCommandLine.line(arguments) }
}

/// Reading and writing commands as lines of text, the way Redis's own command line does: arguments are separated by
/// spaces; double quotes allow `\n`, `\r`, `\t`, `\b`, `\a`, `\\`, `\"` and `\xHH` escapes; single quotes allow only
/// `\'`; a closing quote must be followed by a space or the end of the line. A quote in the middle of an argument
/// starts a quoted part of it (`a"b c"` is the one argument `ab c`).
public enum RedisCommandLine {
    /// The arguments of one line, as bytes. An empty or blank line has none.
    public static func split(_ line: String) throws(RedisCommandLineError) -> [Data] {
        let bytes = Array(line.utf8)
        var arguments: [Data] = []
        var index = 0
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C }
        func hexValue(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
        while true {
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { return arguments }
            var current: [UInt8] = []
            var inDoubleQuotes = false
            var inSingleQuotes = false
            var done = false
            while !done {
                if inDoubleQuotes {
                    guard index < bytes.count else { throw .unbalancedQuotes }
                    let byte = bytes[index]
                    if byte == 0x5C, index + 3 < bytes.count, bytes[index + 1] == 0x78,
                       let high = hexValue(bytes[index + 2]), let low = hexValue(bytes[index + 3]) {
                        current.append(high << 4 | low)
                        index += 4
                    } else if byte == 0x5C, index + 1 < bytes.count {
                        let escaped = bytes[index + 1]
                        switch escaped {
                        case 0x6E: current.append(0x0A)
                        case 0x72: current.append(0x0D)
                        case 0x74: current.append(0x09)
                        case 0x62: current.append(0x08)
                        case 0x61: current.append(0x07)
                        default: current.append(escaped)
                        }
                        index += 2
                    } else if byte == 0x22 {
                        if index + 1 < bytes.count, !isSpace(bytes[index + 1]) { throw .textAfterClosingQuote }
                        index += 1
                        done = true
                    } else {
                        current.append(byte)
                        index += 1
                    }
                } else if inSingleQuotes {
                    guard index < bytes.count else { throw .unbalancedQuotes }
                    let byte = bytes[index]
                    if byte == 0x5C, index + 1 < bytes.count, bytes[index + 1] == 0x27 {
                        current.append(0x27)
                        index += 2
                    } else if byte == 0x27 {
                        if index + 1 < bytes.count, !isSpace(bytes[index + 1]) { throw .textAfterClosingQuote }
                        index += 1
                        done = true
                    } else {
                        current.append(byte)
                        index += 1
                    }
                } else if index >= bytes.count || isSpace(bytes[index]) {
                    done = true
                } else if bytes[index] == 0x22 {
                    inDoubleQuotes = true
                    index += 1
                } else if bytes[index] == 0x27 {
                    inSingleQuotes = true
                    index += 1
                } else {
                    current.append(bytes[index])
                    index += 1
                }
            }
            arguments.append(Data(current))
        }
    }

    /// One argument written so `split` reads it back as the same bytes: bare when that's safe, else in double quotes
    /// with escapes (`\xHH` for bytes that aren't printable or aren't UTF-8).
    public static func quote(_ argument: Data) -> String {
        if let text = String(data: argument, encoding: .utf8), !text.isEmpty,
           !text.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || $0 == "\"" || $0 == "'" || $0 == "\\" }) {
            return text
        }
        var result = "\""
        if let text = String(data: argument, encoding: .utf8) {
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\\": result += "\\\\"
                case "\"": result += "\\\""
                case "\n": result += "\\n"
                case "\r": result += "\\r"
                case "\t": result += "\\t"
                case "\u{07}": result += "\\a"
                case "\u{08}": result += "\\b"
                default:
                    if scalar.value < 0x20 || scalar.value == 0x7F {
                        result += String(format: "\\x%02x", scalar.value)
                    } else {
                        result.unicodeScalars.append(scalar)
                    }
                }
            }
        } else {
            for byte in argument {
                switch byte {
                case 0x5C: result += "\\\\"
                case 0x22: result += "\\\""
                case 0x0A: result += "\\n"
                case 0x0D: result += "\\r"
                case 0x09: result += "\\t"
                case 0x20...0x7E: result.unicodeScalars.append(Unicode.Scalar(byte))
                default: result += String(format: "\\x%02x", byte)
                }
            }
        }
        return result + "\""
    }

    /// A whole command written as one line.
    public static func line(_ arguments: [Data]) -> String {
        arguments.map(quote).joined(separator: " ")
    }
}

/// Why a line couldn't be read as a command.
public enum RedisCommandLineError: Error, Hashable, Sendable, LocalizedError {
    /// A quote was opened and never closed.
    case unbalancedQuotes
    /// A closing quote was followed by something other than a space.
    case textAfterClosingQuote

    public var errorDescription: String? {
        switch self {
        case .unbalancedQuotes: "A quote isn’t closed. Close it, or put a backslash before a quote that’s part of the text."
        case .textAfterClosingQuote: "A closing quote must be followed by a space or the end of the line."
        }
    }
}
