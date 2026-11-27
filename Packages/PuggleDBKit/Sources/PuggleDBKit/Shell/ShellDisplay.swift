/// How the shell prints values: shell syntax as `ShellSyntax` writes it (the same leaf text, keys and layout), plus
/// text for what BSON can't hold.
enum ShellDisplay {
    enum Style: String {
        /// `{ a: 1, b: [1, 2] }`
        case inline
        /// Two-space indentation, one field per line.
        case pretty
        /// Inline when that fits in `autoWidth` characters, pretty otherwise.
        case auto
    }

    /// The longest line `auto` keeps inline.
    static let autoWidth = 80

    static func format(_ value: ShellDisplayValue, style: Style) -> String {
        switch style {
        case .inline:
            return inline(value)
        case .pretty:
            var text = ""
            writePretty(value, depth: 0, into: &text)
            return text
        case .auto:
            let text = inline(value)
            guard text.count > autoWidth else { return text }
            return format(value, style: .pretty)
        }
    }

    private static func inline(_ value: ShellDisplayValue) -> String {
        switch value {
        case .leaf(let leaf):
            return ShellSyntax.format(leaf)
        case .text(let text):
            return text
        case .document(let elements):
            guard !elements.isEmpty else { return "{}" }
            return "{ " + elements.map { ShellSyntaxFormatter.key($0.key) + ": " + inline($0.value) }.joined(separator: ", ") + " }"
        case .array(let elements):
            return "[" + elements.map(inline).joined(separator: ", ") + "]"
        }
    }

    private static func writePretty(_ value: ShellDisplayValue, depth: Int, into text: inout String) {
        switch value {
        case .leaf(let leaf):
            switch leaf {
            case .document, .array:
                // Containers arrive as `.document` and `.array`; a leaf holding one is printed whole.
                text += ShellSyntax.format(leaf)
            default:
                text += ShellSyntaxFormatter.leafText(leaf)
            }
        case .text(let raw):
            text += raw
        case .document(let elements):
            guard !elements.isEmpty else {
                text += "{}"
                return
            }
            text += "{"
            for (index, element) in elements.enumerated() {
                text += index > 0 ? ",\n" : "\n"
                text += indentation(depth + 1) + ShellSyntaxFormatter.key(element.key) + ": "
                writePretty(element.value, depth: depth + 1, into: &text)
            }
            text += "\n" + indentation(depth) + "}"
        case .array(let elements):
            guard !elements.isEmpty else {
                text += "[]"
                return
            }
            text += "["
            for (index, element) in elements.enumerated() {
                text += index > 0 ? ",\n" : "\n"
                text += indentation(depth + 1)
                writePretty(element, depth: depth + 1, into: &text)
            }
            text += "\n" + indentation(depth) + "]"
        }
    }

    private static func indentation(_ depth: Int) -> String {
        String(repeating: "  ", count: depth)
    }
}

/// Extended JSON for `EJSON.stringify`: canonical, or relaxed (numbers as JSON numbers, recent dates as ISO-8601
/// text), on one line or indented as `JSON.stringify` indents.
enum ShellExtendedJSON {
    static func string(_ value: BSONValue, relaxed: Bool, indent: String?) -> String {
        var text = ""
        write(node(value, relaxed: relaxed), indent: indent, depth: 0, into: &text)
        return text
    }

    /// JSON's own values, which Extended JSON's wrappers are made of.
    private indirect enum Node {
        case object([(String, Node)])
        case array([Node])
        case string(String)
        /// Already written as JSON.
        case raw(String)
    }

    private static func node(_ value: BSONValue, relaxed: Bool) -> Node {
        func wrapped(_ key: String, _ inner: Node) -> Node { .object([(key, inner)]) }
        switch value {
        case .double(let number):
            if relaxed, number.isFinite, !(number == 0 && number.sign == .minus) { return .raw(ExtendedJSON.doubleString(number)) }
            return wrapped("$numberDouble", .string(ExtendedJSON.doubleString(number)))
        case .string(let text):
            return .string(text)
        case .document(let document):
            return .object(document.map { ($0.key, node($0.value, relaxed: relaxed)) })
        case .array(let elements):
            return .array(elements.map { node($0, relaxed: relaxed) })
        case .binary(let binary):
            let subtype = String(binary.subtype, radix: 16)
            return wrapped("$binary", .object([
                ("base64", .string(binary.data.base64EncodedString())),
                ("subType", .string(subtype.count == 1 ? "0" + subtype : subtype)),
            ]))
        case .undefined:
            return wrapped("$undefined", .raw("true"))
        case .objectId(let id):
            return wrapped("$oid", .string(id.hex))
        case .bool(let flag):
            return .raw(flag ? "true" : "false")
        case .date(let date):
            if relaxed, (0...253_402_300_799_999).contains(date.millisecondsSinceEpoch), let iso = date.iso8601String {
                return wrapped("$date", .string(iso))
            }
            return wrapped("$date", wrapped("$numberLong", .string(String(date.millisecondsSinceEpoch))))
        case .null:
            return .raw("null")
        case .regex(let regex):
            return wrapped("$regularExpression", .object([("pattern", .string(regex.pattern)), ("options", .string(regex.options))]))
        case .dbPointer(let namespace, let id):
            return wrapped("$dbPointer", .object([("$ref", .string(namespace)), ("$id", wrapped("$oid", .string(id.hex)))]))
        case .javascript(let code):
            return wrapped("$code", .string(code))
        case .symbol(let symbol):
            return wrapped("$symbol", .string(symbol))
        case .javascriptWithScope(let code, let scope):
            return .object([("$code", .string(code)), ("$scope", node(.document(scope), relaxed: relaxed))])
        case .int32(let number):
            return relaxed ? .raw(String(number)) : wrapped("$numberInt", .string(String(number)))
        case .timestamp(let timestamp):
            return wrapped("$timestamp", .object([("t", .raw(String(timestamp.seconds))), ("i", .raw(String(timestamp.increment)))]))
        case .int64(let number):
            return relaxed ? .raw(String(number)) : wrapped("$numberLong", .string(String(number)))
        case .decimal128(let decimal):
            return wrapped("$numberDecimal", .string(decimal.description))
        case .minKey:
            return wrapped("$minKey", .raw("1"))
        case .maxKey:
            return wrapped("$maxKey", .raw("1"))
        }
    }

    private static func write(_ node: Node, indent: String?, depth: Int, into text: inout String) {
        switch node {
        case .string(let value):
            text += ExtendedJSON.jsonString(value)
        case .raw(let value):
            text += value
        case .object(let members):
            guard !members.isEmpty else {
                text += "{}"
                return
            }
            text += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { text += "," }
                if let indent { text += "\n" + String(repeating: indent, count: depth + 1) }
                text += ExtendedJSON.jsonString(member.0) + (indent == nil ? ":" : ": ")
                write(member.1, indent: indent, depth: depth + 1, into: &text)
            }
            if let indent { text += "\n" + String(repeating: indent, count: depth) }
            text += "}"
        case .array(let elements):
            guard !elements.isEmpty else {
                text += "[]"
                return
            }
            text += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { text += "," }
                if let indent { text += "\n" + String(repeating: indent, count: depth + 1) }
                write(element, indent: indent, depth: depth + 1, into: &text)
            }
            if let indent { text += "\n" + String(repeating: indent, count: depth) }
            text += "]"
        }
    }
}
