import Foundation

// MARK: Reply text

/// Replies written out the way Redis’s own command line shows them: `(integer) 1`, `(nil)`, `(error) ERR …`,
/// `"quoted"` strings, numbered and indented nested lists, `(empty array)`, RESP3 maps as `1# "key" => value`, sets
/// numbered `1~`, `(double) 1.5`, `(true)`, `(big number) …`, and verbatim text as it is.
///
/// Formatting is a function of the reply alone, so a result can be shown escaped, then raw, without running the
/// command again.
public enum RedisReplyText {
    /// How strings’ bytes become text.
    public enum Mode: String, Hashable, Sendable, Codable, CaseIterable {
        /// ASCII: bytes outside printable ASCII as `\xHH`, and `"`, `\`, line breaks, tabs, `\a` and `\b` escaped, so
        /// every byte can be seen (Redis’s own command line does this).
        case escaped
        /// UTF-8 text as it is, in quotes; only bytes that aren’t UTF-8 are written `\xHH`.
        case raw

        public var displayName: String {
            switch self {
            case .escaped: "Escaped"
            case .raw: "Raw"
            }
        }
    }

    /// A reply in the classic rendering, without a line break at the end.
    public static func format(_ value: RedisValue, mode: Mode = .escaped) -> String {
        render(value, prefix: "", mode: mode)
    }

    /// The text for a command’s reply: its text as lines for commands whose reply is a report to read (INFO, CLIENT
    /// LIST, CLUSTER NODES, MEMORY DOCTOR…), else the classic rendering.
    public static func format(_ value: RedisValue, for command: RedisCommand?, mode: Mode = .escaped) -> String {
        if let command, RedisCommandTraits.prefersPlainText(command), let text = plainText(value) { return text }
        return format(value, mode: mode)
    }

    /// A string reply’s text shown as lines (`\r\n` becomes `\n`, a line break at the end is dropped); nil for replies
    /// that aren’t strings.
    public static func plainText(_ value: RedisValue) -> String? {
        let text: String
        switch value {
        case .bulk(let data): text = decoded(data)
        case .verbatim(_, let content): text = content
        case .simple(let content): text = content
        default: return nil
        }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n")
        while lines.hasSuffix("\n") { lines.removeLast() }
        return lines
    }

    /// One string as the classic rendering writes it: in double quotes, escaped or raw.
    public static func quoted(_ data: Data, mode: Mode = .escaped) -> String {
        switch mode {
        case .escaped: escaped(data)
        case .raw: "\"" + decoded(data) + "\""
        }
    }

    // MARK: Rendering

    private static func render(_ value: RedisValue, prefix: String, mode: Mode) -> String {
        switch value {
        case .simple(let text): return text
        case .error(let error): return "(error) " + error.message
        case .integer(let number): return "(integer) \(number)"
        case .bulk(let data): return quoted(data, mode: mode)
        case .null: return "(nil)"
        case .double(let number): return "(double) " + RedisArgument.text(number)
        case .boolean(let flag): return flag ? "(true)" : "(false)"
        case .bigNumber(let digits): return "(big number) " + digits
        case .verbatim(_, let text): return text
        case .array(let elements): return list(elements.map { ($0, nil) }, marker: ")", empty: "(empty array)", prefix: prefix, mode: mode)
        case .push(let elements): return list(elements.map { ($0, nil) }, marker: ")", empty: "(empty push)", prefix: prefix, mode: mode)
        case .set(let elements): return list(elements.map { ($0, nil) }, marker: "~", empty: "(empty set)", prefix: prefix, mode: mode)
        case .map(let pairs): return list(pairs.map { ($0.key, $0.value) }, marker: "#", empty: "(empty map)", prefix: prefix, mode: mode)
        }
    }

    /// A numbered list: `1) …`, the numbers right-aligned to the widest, and each entry’s later lines indented past
    /// its number. A nested list’s first entry stays on its parent’s line. Map entries are `key => value`.
    private static func list(_ entries: [(RedisValue, RedisValue?)], marker: String, empty: String, prefix: String, mode: Mode) -> String {
        guard !entries.isEmpty else { return empty }
        let width = String(entries.count).count
        let childPrefix = prefix + String(repeating: " ", count: width + 2)
        var lines: [String] = []
        for (index, entry) in entries.enumerated() {
            let number = String(index + 1)
            let label = String(repeating: " ", count: width - number.count) + number + marker + " "
            var line = (index == 0 ? "" : prefix) + label + render(entry.0, prefix: childPrefix, mode: mode)
            if let value = entry.1 {
                line += " => " + render(value, prefix: childPrefix, mode: mode)
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Strings

    /// Bytes in double quotes, ASCII only: printable ASCII as it is, `"` and `\` escaped, `\n` `\r` `\t` `\a` `\b`
    /// as escapes, and every other byte as `\xHH`.
    static func escaped(_ data: Data) -> String {
        var result = "\""
        result.reserveCapacity(data.count + 2)
        for byte in data {
            switch byte {
            case 0x5C: result += "\\\\"
            case 0x22: result += "\\\""
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case 0x09: result += "\\t"
            case 0x07: result += "\\a"
            case 0x08: result += "\\b"
            case 0x20...0x7E: result.unicodeScalars.append(Unicode.Scalar(byte))
            default: result += "\\x" + QueryCodeText.hexDigits(byte, width: 2)
            }
        }
        return result + "\""
    }

    /// Bytes as UTF-8 text, with each byte that isn’t part of valid UTF-8 written `\xHH`.
    static func decoded(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        let bytes = Array(data)
        var result = ""
        var index = 0
        while index < bytes.count {
            let length = utf8Length(bytes[index])
            if length > 0, index + length <= bytes.count, let scalar = String(bytes: bytes[index..<index + length], encoding: .utf8) {
                result += scalar
                index += length
            } else {
                result += "\\x" + QueryCodeText.hexDigits(bytes[index], width: 2)
                index += 1
            }
        }
        return result
    }

    private static func utf8Length(_ first: UInt8) -> Int {
        switch first {
        case 0x00...0x7F: 1
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 0
        }
    }
}
