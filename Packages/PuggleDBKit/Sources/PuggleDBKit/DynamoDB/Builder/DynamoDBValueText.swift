import Foundation

/// DynamoDB values as the item views and the builder show and take them: one line for a cell, a literal for an
/// expression read by people, the text a value is edited as, and text read back as a value of a type. Numbers are
/// their exact text everywhere, never a `Double`.
public enum DynamoDBValueText {
    // MARK: Showing

    /// One line for a cell: a string as it is (line breaks as spaces), a number's text, binary data in base64, true or
    /// false, "null", and sets, lists and maps as JSON-like text (`["a", "b"]`, `{"city": "Nelson"}`), cut at `limit`
    /// characters.
    public static func cell(_ value: DynamoDBValue, limit: Int = 300) -> String {
        var text = ""
        switch value {
        case .string(let string):
            text = string.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        case .number(let number):
            text = number.text
        case .binary(let data):
            text = data.base64EncodedString()
        case .bool(let flag):
            text = flag ? "true" : "false"
        case .null:
            text = "null"
        default:
            write(value, into: &text, limit: limit, quotesStrings: true)
        }
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// The value as people read it in an expression: strings in double quotes, numbers bare, sets in `<<…>>`, binary
    /// data as `b"base64"`, lists in brackets and maps in braces.
    public static func literal(_ value: DynamoDBValue, limit: Int = 300) -> String {
        var text = ""
        write(value, into: &text, limit: limit, quotesStrings: true, setBrackets: true)
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// Appends a value's text, stopping once the text is longer than `limit`.
    private static func write(_ value: DynamoDBValue, into text: inout String, limit: Int, quotesStrings: Bool, setBrackets: Bool = false) {
        guard text.count <= limit else { return }
        func list(_ parts: [DynamoDBValue], open: String, close: String) {
            text += open
            for (offset, part) in parts.enumerated() {
                if offset > 0 { text += ", " }
                write(part, into: &text, limit: limit, quotesStrings: quotesStrings, setBrackets: setBrackets)
                if text.count > limit { return }
            }
            text += close
        }
        switch value {
        case .string(let string):
            text += quotesStrings ? quoted(string) : string
        case .number(let number):
            text += number.text
        case .binary(let data):
            text += setBrackets ? "b" + quoted(data.base64EncodedString()) : quoted(data.base64EncodedString())
        case .bool(let flag):
            text += flag ? "true" : "false"
        case .null:
            text += "null"
        case .stringSet(let strings):
            list(strings.map(DynamoDBValue.string), open: setBrackets ? "<<" : "[", close: setBrackets ? ">>" : "]")
        case .numberSet(let numbers):
            list(numbers.map(DynamoDBValue.number), open: setBrackets ? "<<" : "[", close: setBrackets ? ">>" : "]")
        case .binarySet(let datas):
            list(datas.map(DynamoDBValue.binary), open: setBrackets ? "<<" : "[", close: setBrackets ? ">>" : "]")
        case .list(let elements):
            list(elements, open: "[", close: "]")
        case .map(let map):
            text += "{"
            for (offset, attribute) in map.attributes.enumerated() {
                if offset > 0 { text += ", " }
                text += quoted(attribute.name) + ": "
                write(attribute.value, into: &text, limit: limit, quotesStrings: quotesStrings, setBrackets: setBrackets)
                if text.count > limit { return }
            }
            text += "}"
        }
    }

    /// A string in double quotes, with quotes, backslashes and control characters escaped as JSON escapes them.
    public static func quoted(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    /// A short summary for a map's, list's or set's row: "3 attributes", "2 elements".
    public static func summary(_ value: DynamoDBValue) -> String? {
        func count(_ number: Int, _ one: String, _ many: String) -> String { "\(number) " + (number == 1 ? one : many) }
        switch value {
        case .map(let map): return count(map.count, "attribute", "attributes")
        case .list(let list): return count(list.count, "element", "elements")
        case .stringSet(let set): return count(set.count, "string", "strings")
        case .numberSet(let set): return count(set.count, "number", "numbers")
        case .binarySet(let set): return count(set.count, "binary value", "binary values")
        default: return nil
        }
    }

    // MARK: Editing

    /// The text a value is edited as in a field of its own type: a string as it is, a number's text, binary data in
    /// base64, true or false, nothing for null, a set's elements separated by commas (strings quoted when they need it),
    /// and a list or map as DynamoDB JSON.
    public static func editing(_ value: DynamoDBValue) -> String {
        switch value {
        case .string(let string): string
        case .number(let number): number.text
        case .binary(let data): data.base64EncodedString()
        case .bool(let flag): flag ? "true" : "false"
        case .null: ""
        case .stringSet(let strings): strings.map(listElement).joined(separator: ", ")
        case .numberSet(let numbers): numbers.map(\.text).joined(separator: ", ")
        case .binarySet(let datas): datas.map { $0.base64EncodedString() }.joined(separator: ", ")
        case .map(let map): DynamoDBJSON.text(map)
        case .list(let list):
            String(decoding: RelationalJSONWriter.bytes(.array(list.map { DynamoDBJSON.json($0) }), pretty: false), as: UTF8.self)
        }
    }

    /// A list element written so `splitList` reads it back: quoted when it has a comma, a quote or spaces at its ends.
    private static func listElement(_ string: String) -> String {
        let needsQuotes = string.isEmpty || string.contains { $0 == "," || $0 == "\"" } || string.first?.isWhitespace == true
            || string.last?.isWhitespace == true
        return needsQuotes ? "\"" + string.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : string
    }

    /// Reads text as a value of `type`, or says why it can't be one:
    /// - S: the text as it is;
    /// - N: a number DynamoDB keeps (38 significant digits, within its range), its text exact;
    /// - B: base64 text;
    /// - BOOL: true or false; NULL: anything;
    /// - SS, NS, BS: elements separated by commas (quotes keep commas and spaces in a string), at least one, no two the
    ///   same;
    /// - M: a JSON object of DynamoDB JSON values (`{"city": {"S": "Nelson"}}`), or plain JSON;
    /// - L: DynamoDB JSON values separated by commas, or a plain JSON array.
    public static func parse(_ raw: String, as type: DynamoDBValueType) -> Result<DynamoDBValue, DynamoDBValueError> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case .string:
            return .success(.string(raw))
        case .number:
            return number(text).map(DynamoDBValue.number)
        case .binary:
            return binary(text).map(DynamoDBValue.binary)
        case .bool:
            switch text.lowercased() {
            case "true", "yes", "1": return .success(.bool(true))
            case "false", "no", "0": return .success(.bool(false))
            default: return .failure(DynamoDBValueError("A Boolean is true or false."))
            }
        case .null:
            return .success(.null)
        case .stringSet:
            let parts = splitList(raw)
            return set(parts, of: "string").map { .stringSet(parts) }
        case .numberSet:
            var numbers: [DynamoDBNumber] = []
            for part in splitList(raw) {
                switch number(part) {
                case .success(let parsed): numbers.append(parsed)
                case .failure(let error): return .failure(error)
                }
            }
            return set(numbers, of: "number").map { .numberSet(numbers) }
        case .binarySet:
            var datas: [Data] = []
            for part in splitList(raw) {
                switch binary(part) {
                case .success(let parsed): datas.append(parsed)
                case .failure(let error): return .failure(error)
                }
            }
            return set(datas, of: "binary value").map { .binarySet(datas) }
        case .map:
            guard text.hasPrefix("{") else { return .failure(DynamoDBValueError("A map is a JSON object, such as {\"city\": {\"S\": \"Nelson\"}}.")) }
            if let item = try? DynamoDBJSON.item(from: text) { return .success(.map(item)) }
            do {
                return .success(.map(try DynamoDBPlainJSON.item(from: text)))
            } catch {
                return .failure(error)
            }
        case .list:
            let wrapped = text.hasPrefix("[") ? text : "[" + text + "]"
            if let value = try? DynamoDBJSON.value(from: "{\"L\": " + wrapped + "}") { return .success(value) }
            do {
                let value = try DynamoDBPlainJSON.value(from: wrapped)
                guard case .list = value else { return .failure(DynamoDBValueError("A list is a JSON array, such as [{\"S\": \"a\"}, {\"N\": \"1\"}].")) }
                return .success(value)
            } catch {
                return .failure(error)
            }
        }
    }

    /// A number DynamoDB keeps, or why it isn't one.
    public static func number(_ text: String) -> Result<DynamoDBNumber, DynamoDBValueError> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let number = DynamoDBNumber(trimmed) else {
            return .failure(DynamoDBValueError(trimmed.isEmpty ? "Type a number, such as 42 or 19.99."
                : "“\(trimmed)” isn’t a number. Numbers are written like 42, -0.5 or 6.02e23."))
        }
        if let problem = number.problem { return .failure(DynamoDBValueError(problem)) }
        return .success(number)
    }

    /// Binary data from base64 text, or why it isn't.
    public static func binary(_ text: String) -> Result<Data, DynamoDBValueError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed) else {
            return .failure(DynamoDBValueError("Binary values are written in base64, such as AAEC."))
        }
        return .success(data)
    }

    /// The elements of a set: at least one, no two the same.
    private static func set<Element: Hashable>(_ elements: [Element], of what: String) -> Result<Void, DynamoDBValueError> {
        guard !elements.isEmpty else {
            return .failure(DynamoDBValueError("A set needs at least one \(what): DynamoDB doesn’t keep empty sets."))
        }
        guard Set(elements).count == elements.count else {
            return .failure(DynamoDBValueError("A set can’t have the same \(what) twice."))
        }
        return .success(())
    }

    /// "a, b, c" as its parts, trimmed. A part in double quotes keeps its commas and spaces, with `""` for a quote:
    /// `"a, b", c` is two parts.
    public static func splitList(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var wasQuoted = false
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if inQuotes {
                if character == "\"" {
                    if index + 1 < characters.count, characters[index + 1] == "\"" {
                        current.append("\"")
                        index += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(character)
                }
            } else if character == "\"", current.trimmingCharacters(in: .whitespaces).isEmpty {
                current = ""
                inQuotes = true
                wasQuoted = true
            } else if character == "," {
                parts.append(wasQuoted ? current : current.trimmingCharacters(in: .whitespaces))
                current = ""
                wasQuoted = false
            } else if !(wasQuoted && character.isWhitespace) {
                current.append(character)
            }
            index += 1
        }
        let last = wasQuoted ? current : current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || wasQuoted || !parts.isEmpty { parts.append(last) }
        // A trailing comma doesn't add an empty element.
        if let tail = parts.last, tail.isEmpty, !wasQuoted { parts.removeLast() }
        return parts
    }

    // MARK: Order

    /// How two values sort, as DynamoDB orders a sort key and compares in conditions: strings by their UTF-8 bytes,
    /// numbers by value, binary data by unsigned bytes. Nil when they aren't both one of those types, or not the same
    /// one.
    public static func compare(_ left: DynamoDBValue, _ right: DynamoDBValue) -> ComparisonResult? {
        switch (left, right) {
        case (.string(let a), .string(let b)):
            return order(Array(a.utf8), Array(b.utf8))
        case (.number(let a), .number(let b)):
            return a < b ? .orderedAscending : (a == b ? .orderedSame : .orderedDescending)
        case (.binary(let a), .binary(let b)):
            return order(Array(a), Array(b))
        default:
            return nil
        }
    }

    private static func order(_ a: [UInt8], _ b: [UInt8]) -> ComparisonResult {
        if a == b { return .orderedSame }
        return a.lexicographicallyPrecedes(b) ? .orderedAscending : .orderedDescending
    }

    /// The order a page's items sort in a table view's column: missing values first, then by type (null, Booleans,
    /// numbers, strings, binary, sets, lists, maps), then within a type as `compare` orders them (sets, lists and
    /// maps by their text).
    public static func viewOrder(_ left: DynamoDBValue?, _ right: DynamoDBValue?) -> ComparisonResult {
        guard let left else { return right == nil ? .orderedSame : .orderedAscending }
        guard let right else { return .orderedDescending }
        let ranks: [DynamoDBValueType] = [.null, .bool, .number, .string, .binary, .stringSet, .numberSet, .binarySet, .list, .map]
        let leftRank = ranks.firstIndex(of: left.type) ?? 0, rightRank = ranks.firstIndex(of: right.type) ?? 0
        if leftRank != rightRank { return leftRank < rightRank ? .orderedAscending : .orderedDescending }
        if let order = compare(left, right) { return order }
        if case .bool(let a) = left, case .bool(let b) = right { return a == b ? .orderedSame : (b ? .orderedAscending : .orderedDescending) }
        let a = cell(left, limit: 200), b = cell(right, limit: 200)
        return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }
}
