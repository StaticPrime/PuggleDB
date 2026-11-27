import Foundation

/// Writes BSON values as shell syntax. Every value it writes parses back to the same value
/// (`ShellSyntaxParser`): Int32 is a bare integer, doubles always have a decimal point or a
/// special name, and every other type has a constructor. The exceptions are documents whose text
/// is ambiguous (`ShellSyntax.hasAmbiguousText(_:)`).
struct ShellSyntaxFormatter {
    enum Style {
        /// `{ a: 1, b: [1, 2] }` on one line.
        case inline
        /// Two-space indentation, one field per line, as the shell prints documents.
        case pretty
    }

    private let style: Style
    private var text = ""
    /// The text's length so far in UTF-16 units, the offsets `NSTextStorage` uses.
    private(set) var utf16Count = 0
    private var spans: [ShellSyntaxRendering.Span] = []
    private var depth = 0

    init(style: Style) {
        self.style = style
    }

    var rendering: ShellSyntaxRendering { ShellSyntaxRendering(text: text, spans: spans) }

    mutating func writeRaw(_ string: String) {
        text += string
        utf16Count += string.utf16.count
    }

    mutating func write(_ value: BSONValue) {
        switch value {
        case .document(let document): writeDocument(document)
        case .array(let elements): writeArray(elements)
        case .javascriptWithScope(let code, let scope):
            let start = utf16Count
            writeRaw("Code(" + Self.quoted(code) + ", ")
            var inline = ShellSyntaxFormatter(style: .inline)
            inline.write(.document(scope))
            writeRaw(inline.text + ")")
            spans.append(.init(utf16Range: start..<utf16Count, type: .javascriptWithScope))
        default:
            let start = utf16Count
            writeRaw(Self.leafText(value))
            spans.append(.init(utf16Range: start..<utf16Count, type: value.type))
        }
    }

    // MARK: Containers

    private mutating func writeDocument(_ document: BSONDocument) {
        guard !document.isEmpty else {
            writeRaw("{}")
            return
        }
        switch style {
        case .inline:
            writeRaw("{ ")
            for (index, element) in document.enumerated() {
                if index > 0 { writeRaw(", ") }
                writeRaw(Self.key(element.key) + ": ")
                write(element.value)
            }
            writeRaw(" }")
        case .pretty:
            writeRaw("{")
            depth += 1
            for (index, element) in document.enumerated() {
                writeRaw(index > 0 ? ",\n" : "\n")
                writeRaw(indentation + Self.key(element.key) + ": ")
                write(element.value)
            }
            depth -= 1
            writeRaw("\n" + indentation + "}")
        }
    }

    /// A list of documents, as `write(.array(…))` writes it, stopping between two documents once
    /// `isCancelled` says so: Copy Document's list. Stopped text is partial; the
    /// caller drops it.
    mutating func writeList(_ documents: [BSONDocument], stoppingWhen isCancelled: () -> Bool) {
        // Optional for the display path, which never stops, so the check costs it a nil test.
        withoutActuallyEscaping(isCancelled) { isCancelled in
            writeArray(documents.map(BSONValue.document), stoppingWhen: isCancelled)
        }
    }

    /// `isCancelled` is checked between elements; nested arrays never stop.
    private mutating func writeArray(_ elements: [BSONValue], stoppingWhen isCancelled: (() -> Bool)? = nil) {
        guard !elements.isEmpty else {
            writeRaw("[]")
            return
        }
        switch style {
        case .inline:
            writeRaw("[")
            for (index, element) in elements.enumerated() {
                if let isCancelled, isCancelled() { break }
                if index > 0 { writeRaw(", ") }
                write(element)
            }
            writeRaw("]")
        case .pretty:
            writeRaw("[")
            depth += 1
            for (index, element) in elements.enumerated() {
                if let isCancelled, isCancelled() { break }
                writeRaw(index > 0 ? ",\n" : "\n")
                writeRaw(indentation)
                write(element)
            }
            depth -= 1
            writeRaw("\n" + indentation + "]")
        }
    }

    private var indentation: String { String(repeating: "  ", count: depth) }

    // MARK: Leaves

    static func leafText(_ value: BSONValue) -> String {
        switch value {
        case .double(let double): doubleText(double)
        case .string(let string): quoted(string)
        case .binary(let binary): binaryText(binary)
        case .undefined: "undefined"
        case .objectId(let id): "ObjectId(\"\(id.hex)\")"
        case .bool(let bool): bool ? "true" : "false"
        case .date(let date): dateText(date)
        case .null: "null"
        case .regex(let regex): regexText(regex)
        case .dbPointer(let namespace, let id): "DBPointer(\(quoted(namespace)), ObjectId(\"\(id.hex)\"))"
        case .javascript(let code): "Code(\(quoted(code)))"
        case .symbol(let symbol): "Symbol(\(quoted(symbol)))"
        case .int32(let int): String(int)
        case .timestamp(let timestamp): "Timestamp({ t: \(timestamp.seconds), i: \(timestamp.increment) })"
        case .int64(let int): int64Text(int)
        case .decimal128(let decimal): "NumberDecimal(\"\(decimal)\")"
        case .minKey: "MinKey()"
        case .maxKey: "MaxKey()"
        // Containers are written by `write(_:)`; these only appear if a caller asks for one directly.
        case .document(let document):
            inlineText(.document(document))
        case .array(let elements):
            inlineText(.array(elements))
        case .javascriptWithScope(let code, let scope):
            "Code(\(quoted(code)), \(inlineText(.document(scope))))"
        }
    }

    private static func inlineText(_ value: BSONValue) -> String {
        var formatter = ShellSyntaxFormatter(style: .inline)
        formatter.write(value)
        return formatter.text
    }

    /// Always a decimal point or a special name, so the value reads back as a Double.
    private static func doubleText(_ double: Double) -> String {
        if double.isNaN { return "NaN" }
        if double.isInfinite { return double < 0 ? "-Infinity" : "Infinity" }
        // Swift prints the shortest text that round-trips: "42.0", "0.1", "1e+16", "5e-324".
        var text = double.description
        if !text.contains("."), let exponent = text.firstIndex(of: "e") {
            text.insert(contentsOf: ".0", at: exponent)
        }
        return text
    }

    /// Quoted past ±2^53, as the shell does, so JavaScript can't round the value.
    private static func int64Text(_ int: Int64) -> String {
        int.magnitude > 1 << 53 ? "NumberLong(\"\(int)\")" : "NumberLong(\(int))"
    }

    private static func dateText(_ date: BSONDate) -> String {
        if let iso = date.iso8601String { return "ISODate(\"\(iso)\")" }
        return "new Date(\(date.millisecondsSinceEpoch))"
    }

    private static func binaryText(_ binary: BSONBinary) -> String {
        if let uuid = binary.uuid { return "UUID(\"\(uuid.uuidString.lowercased())\")" }
        return "BinData(\(binary.subtype), \"\(binary.data.base64EncodedString())\")"
    }

    /// `/pattern/flags` when the literal reads back byte for byte, `RegExp("…", "…")` for a
    /// pattern a literal can't hold, and `BSONRegExp("…", "…")` when the pattern leaves a `[`
    /// open or the flags go beyond the ones MongoDB supports, which only `BSONRegExp` accepts.
    private static func regexText(_ regex: BSONRegex) -> String {
        guard closesItsClasses(regex.pattern), regex.options.allSatisfy(ShellSyntaxParser.regexFlags.contains) else {
            return "BSONRegExp(\(quoted(regex.pattern)), \(quoted(regex.options)))"
        }
        if isLiteralSafe(regex.pattern) { return "/\(regex.pattern)/\(regex.options)" }
        return "RegExp(\(quoted(regex.pattern)), \(quoted(regex.options)))"
    }

    /// Whether every `[` closes, as the parser scans a literal: `\` escapes the next character,
    /// and a `/` inside `[…]` doesn't end the pattern. In `a[b` the class never closes, so the
    /// literal's closing `/` would be read as part of it.
    private static func closesItsClasses(_ pattern: String) -> Bool {
        var inClass = false
        var escaped = false
        for scalar in pattern.unicodeScalars {
            if escaped {
                escaped = false
                continue
            }
            switch scalar {
            case "\\": escaped = true
            case "[": inClass = true
            case "]": inClass = false
            default: break
            }
        }
        return !inClass
    }

    private static func isLiteralSafe(_ pattern: String) -> Bool {
        // Empty and `*`-leading patterns would read as comments.
        guard let first = pattern.unicodeScalars.first, first != "*" else { return false }
        var trailingBackslashes = 0
        for scalar in pattern.unicodeScalars {
            switch scalar {
            case "/", "\n", "\r", "\u{2028}", "\u{2029}": return false
            case "\\": trailingBackslashes += 1
            default: trailingBackslashes = 0
            }
        }
        // An odd trailing backslash would escape the closing slash.
        return trailingBackslashes.isMultiple(of: 2)
    }

    // MARK: Strings and keys

    /// Double-quoted with JSON escapes; control characters as `\u00XX`, everything else as is.
    static func quoted(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            case "\u{2028}": result += "\\u2028"
            case "\u{2029}": result += "\\u2029"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    /// Bare when it's a JavaScript identifier (`_id`, `orderNo`, `$in`), quoted otherwise.
    static func key(_ key: String) -> String {
        isIdentifier(key) ? key : quoted(key)
    }

    static func isIdentifier(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, isIdentifierStart(first) else { return false }
        return text.unicodeScalars.dropFirst().allSatisfy(isIdentifierPart)
    }

    static func isIdentifierStart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "$" || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    static func isIdentifierPart(_ scalar: Unicode.Scalar) -> Bool {
        isIdentifierStart(scalar) || ("0"..."9").contains(scalar)
    }
}
