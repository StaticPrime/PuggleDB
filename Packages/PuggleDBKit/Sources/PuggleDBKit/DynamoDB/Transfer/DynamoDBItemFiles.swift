import Foundation

/// The formats items are exported to files in and imported from.
public enum DynamoDBFileFormat: String, Hashable, Sendable, Codable, CaseIterable {
    /// DynamoDB JSON, every value with its type (`{"id":{"S":"p1"},"age":{"N":"3"}}`): nothing is lost.
    case dynamoDBJSON
    /// Plain JSON (`{"id":"p1","age":3}`): sets and binary data don't come back as themselves.
    case plainJSON
    /// CSV: a column per attribute, with type rules on the way back in.
    case csv

    public var displayName: String {
        switch self {
        case .dynamoDBJSON: "DynamoDB JSON"
        case .plainJSON: "JSON"
        case .csv: "CSV"
        }
    }

    public var fileExtension: String {
        self == .csv ? "csv" : "json"
    }
}

/// How JSON files hold their items.
public enum DynamoDBJSONLayout: String, Hashable, Sendable, Codable, CaseIterable {
    /// One item per line (JSON Lines), as DynamoDB's own exports write them.
    case lines
    /// A JSON array of items.
    case array

    public var displayName: String {
        switch self {
        case .lines: "One Item per Line"
        case .array: "JSON Array"
        }
    }
}

/// How an export writes its file.
public struct DynamoDBFileOptions: Hashable, Sendable, Codable {
    public var format: DynamoDBFileFormat
    public var layout: DynamoDBJSONLayout
    /// JSON with line breaks and two spaces per level (an array's items only; lines stay one per item).
    public var pretty: Bool
    /// CSV's delimiter: ",", ";", "\t" or "|".
    public var csvDelimiter: String
    /// CSV's first line names the columns.
    public var csvHeader: Bool
    /// CSV's columns, in order; empty for every attribute found (the keys first).
    public var csvColumns: [String]
    /// CSV's line ending: "\n" or "\r\n".
    public var csvLineEnding: String

    public init(format: DynamoDBFileFormat = .dynamoDBJSON, layout: DynamoDBJSONLayout = .lines, pretty: Bool = false, csvDelimiter: String = ",",
                csvHeader: Bool = true, csvColumns: [String] = [], csvLineEnding: String = "\n") {
        self.format = format
        self.layout = layout
        self.pretty = pretty
        self.csvDelimiter = csvDelimiter
        self.csvHeader = csvHeader
        self.csvColumns = csvColumns
        self.csvLineEnding = csvLineEnding
    }

    private enum CodingKeys: String, CodingKey {
        case format, layout, pretty, csvDelimiter, csvHeader, csvColumns, csvLineEnding
    }

    /// Reads what's there, so options saved by an older version (or with a member this one doesn't know) still open.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = (try? container.decode(DynamoDBFileFormat.self, forKey: .format)) ?? .dynamoDBJSON
        layout = (try? container.decode(DynamoDBJSONLayout.self, forKey: .layout)) ?? .lines
        pretty = (try? container.decode(Bool.self, forKey: .pretty)) ?? false
        csvDelimiter = (try? container.decode(String.self, forKey: .csvDelimiter)) ?? ","
        csvHeader = (try? container.decode(Bool.self, forKey: .csvHeader)) ?? true
        csvColumns = (try? container.decode([String].self, forKey: .csvColumns)) ?? []
        csvLineEnding = (try? container.decode(String.self, forKey: .csvLineEnding)) ?? "\n"
    }
}

// MARK: CSV cells

/// What a CSV column's cells become on import.
public enum DynamoDBCSVColumnType: String, Hashable, Sendable, Codable, CaseIterable {
    /// A number (as JSON writes one) becomes N, `true` and `false` BOOL, anything else S. A key attribute takes the
    /// table's type for it.
    case detect
    case string
    case number
    case boolean
    /// Base64 text.
    case binary
    /// Plain JSON text: an object becomes M, an array L, and so on.
    case json
    /// A DynamoDB JSON value: `{"SS":["a","b"]}`.
    case dynamoDBJSON
    /// A JSON array of strings, or strings between semicolons.
    case stringSet
    /// A JSON array of numbers, or numbers between semicolons.
    case numberSet
    /// Left out.
    case skip

    public var displayName: String {
        switch self {
        case .detect: "Detect"
        case .string: "String (S)"
        case .number: "Number (N)"
        case .boolean: "Boolean (BOOL)"
        case .binary: "Binary (B, base64)"
        case .json: "JSON (M, L…)"
        case .dynamoDBJSON: "DynamoDB JSON"
        case .stringSet: "String Set (SS)"
        case .numberSet: "Number Set (NS)"
        case .skip: "Skip"
        }
    }
}

/// What an empty CSV cell becomes on import. A quoted empty cell (`""`) is always an empty string.
public enum DynamoDBCSVEmptyCells: String, Hashable, Sendable, Codable, CaseIterable {
    /// The attribute is left out of the item.
    case omit
    case emptyString
    case null

    public var displayName: String {
        switch self {
        case .omit: "Leave the Attribute Out"
        case .emptyString: "Empty String"
        case .null: "NULL"
        }
    }
}

/// How an import reads CSV: its delimiter, where the column names come from, and each column's type.
public struct DynamoDBCSVImportOptions: Hashable, Sendable, Codable {
    /// ",", ";", "\t", "|"; empty to detect it from the first lines.
    public var delimiter: String
    /// The first line names the columns.
    public var hasHeader: Bool
    /// The columns' names, for a file without a header line.
    public var columnNames: [String]
    /// Each column's type by name; a column that's not here is `detect`.
    public var types: [String: DynamoDBCSVColumnType]
    public var emptyCells: DynamoDBCSVEmptyCells

    public init(delimiter: String = "", hasHeader: Bool = true, columnNames: [String] = [], types: [String: DynamoDBCSVColumnType] = [:],
                emptyCells: DynamoDBCSVEmptyCells = .omit) {
        self.delimiter = delimiter
        self.hasHeader = hasHeader
        self.columnNames = columnNames
        self.types = types
        self.emptyCells = emptyCells
    }

    private enum CodingKeys: String, CodingKey {
        case delimiter, hasHeader, columnNames, types, emptyCells
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        delimiter = (try? container.decode(String.self, forKey: .delimiter)) ?? ""
        hasHeader = (try? container.decode(Bool.self, forKey: .hasHeader)) ?? true
        columnNames = (try? container.decode([String].self, forKey: .columnNames)) ?? []
        types = (try? container.decode([String: DynamoDBCSVColumnType].self, forKey: .types)) ?? [:]
        emptyCells = (try? container.decode(DynamoDBCSVEmptyCells.self, forKey: .emptyCells)) ?? .omit
    }
}

/// Items as CSV cells and back.
public enum DynamoDBCSVCells {
    /// A value as a CSV cell's text: S as it is, N its digits, BOOL `true` or `false`, NULL empty, B base64, and sets,
    /// maps and lists as plain JSON.
    public static func text(_ value: DynamoDBValue) -> String {
        switch value {
        case .string(let text): text
        case .number(let number): number.text
        case .bool(let flag): flag ? "true" : "false"
        case .null: ""
        case .binary(let data): data.base64EncodedString()
        default: DynamoDBPlainJSON.text(value)
        }
    }

    /// A cell written for CSV: in quotes when it holds the delimiter, a quote, a line break or space at either end,
    /// or when it's an empty string (so it reads back as one, not as a missing attribute).
    static func quoted(_ text: String, delimiter: String, isEmptyString: Bool) -> String {
        if text.isEmpty { return isEmptyString ? "\"\"" : "" }
        let needsQuotes = text.contains(delimiter) || text.contains("\"") || text.contains("\n") || text.contains("\r")
            || text.first?.isWhitespace == true || text.last?.isWhitespace == true
        guard needsQuotes else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// One item as a CSV line of `columns`.
    static func line(_ item: DynamoDBItem, columns: [String], delimiter: String) -> String {
        columns.map { column in
            guard let value = item[column] else { return "" }
            return quoted(text(value), delimiter: delimiter, isEmptyString: value == .string(""))
        }.joined(separator: delimiter)
    }

    /// A cell's value by its column's type; nil to leave the attribute out. `keyType` is the table's type for a key
    /// attribute, which wins over detection. Throws `DynamoDBValueError` for a cell that isn't of its type.
    public static func value(_ text: String, quoted: Bool, type: DynamoDBCSVColumnType, keyType: DynamoDBValueType?,
                             emptyCells: DynamoDBCSVEmptyCells) throws(DynamoDBValueError) -> DynamoDBValue? {
        if type == .skip { return nil }
        if text.isEmpty, !quoted {
            if keyType != nil { throw DynamoDBValueError("A key attribute can’t be empty.") }
            switch emptyCells {
            case .omit: return nil
            case .emptyString: return .string("")
            case .null: return .null
            }
        }
        if let keyType {
            switch keyType {
            case .number:
                guard let number = DynamoDBNumber(text.trimmingCharacters(in: .whitespaces)) else {
                    throw DynamoDBValueError("\(TransferText.quoted(text)) isn’t a number, which the key attribute is.")
                }
                return .number(number)
            case .binary:
                guard let data = Data(base64Encoded: text) else {
                    throw DynamoDBValueError("\(TransferText.quoted(text)) isn’t base64, which the binary key attribute is written in.")
                }
                return .binary(data)
            default:
                return .string(text)
            }
        }
        switch type {
        case .detect:
            if quoted { return .string(text) }
            if text == "true" { return .bool(true) }
            if text == "false" { return .bool(false) }
            if isJSONNumber(text), let number = DynamoDBNumber(text) { return .number(number) }
            return .string(text)
        case .string:
            return .string(text)
        case .number:
            guard let number = DynamoDBNumber(text.trimmingCharacters(in: .whitespaces)) else {
                throw DynamoDBValueError("\(TransferText.quoted(text)) isn’t a number.")
            }
            return .number(number)
        case .boolean:
            switch text.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "yes", "1": return .bool(true)
            case "false", "no", "0": return .bool(false)
            default: throw DynamoDBValueError("\(TransferText.quoted(text)) isn’t true or false.")
            }
        case .binary:
            guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespaces)) else {
                throw DynamoDBValueError("\(TransferText.quoted(text)) isn’t base64.")
            }
            return .binary(data)
        case .json:
            return try DynamoDBPlainJSON.value(from: text)
        case .dynamoDBJSON:
            return try DynamoDBJSON.value(from: text)
        case .stringSet:
            let members = try setMembers(text)
            guard !members.isEmpty else { return nil }
            return .stringSet(members)
        case .numberSet:
            var numbers: [DynamoDBNumber] = []
            for member in try setMembers(text) {
                guard let number = DynamoDBNumber(member.trimmingCharacters(in: .whitespaces)) else {
                    throw DynamoDBValueError("\(TransferText.quoted(member)) in the number set isn’t a number.")
                }
                numbers.append(number)
            }
            guard !numbers.isEmpty else { return nil }
            return .numberSet(numbers)
        case .skip:
            return nil
        }
    }

    /// A set cell's members: a JSON array's items as text, or the text between semicolons. Duplicates are refused, as
    /// DynamoDB refuses them.
    private static func setMembers(_ text: String) throws(DynamoDBValueError) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var members: [String]
        if trimmed.hasPrefix("[") {
            guard case .list(let values) = try DynamoDBPlainJSON.value(from: trimmed) else { throw DynamoDBValueError("The set isn’t a JSON array.") }
            members = []
            for value in values {
                switch value {
                case .string(let text): members.append(text)
                case .number(let number): members.append(number.text)
                default: throw DynamoDBValueError("A set holds only strings or numbers.")
                }
            }
        } else {
            members = trimmed.split(separator: ";", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        }
        if Set(members).count != members.count { throw DynamoDBValueError("The set has the same member twice, which DynamoDB refuses.") }
        return members
    }

    /// Whether text is a number as JSON writes one: an optional minus, no leading zeros, digits, an optional fraction
    /// and exponent. "007", "+5" and "1." stay strings.
    static func isJSONNumber(_ text: String) -> Bool {
        var scalars = Substring(text).unicodeScalars[...]
        func digits() -> Int {
            var count = 0
            while let first = scalars.first, ("0"..."9").contains(first) {
                scalars = scalars.dropFirst()
                count += 1
            }
            return count
        }
        if scalars.first == "-" { scalars = scalars.dropFirst() }
        if scalars.first == "0" {
            scalars = scalars.dropFirst()
        } else if digits() == 0 {
            return false
        }
        if scalars.first == "." {
            scalars = scalars.dropFirst()
            guard digits() > 0 else { return false }
        }
        if scalars.first == "e" || scalars.first == "E" {
            scalars = scalars.dropFirst()
            if scalars.first == "+" || scalars.first == "-" { scalars = scalars.dropFirst() }
            guard digits() > 0 else { return false }
        }
        return scalars.isEmpty
    }
}

// MARK: JSON items

/// Items in JSON files, DynamoDB JSON or plain.
public enum DynamoDBJSONItems {
    /// An item as a line or an array item of the format, compact or pretty.
    static func text(_ item: DynamoDBItem, format: DynamoDBFileFormat, pretty: Bool) -> String {
        format == .plainJSON ? DynamoDBPlainJSON.text(item, pretty: pretty) : DynamoDBJSON.text(item, pretty: pretty)
    }

    /// The items in one top-level JSON value of a file: an item, an export's line (`{"Item":{…}}`), a Scan's reply
    /// (`{"Items":[…]}`), or an array of any of those. Throws `DynamoDBValueError` for one that isn't.
    static func items(in json: RelationalJSONValue, format: DynamoDBFileFormat) throws(DynamoDBValueError) -> [DynamoDBItem] {
        switch json {
        case .array(let values):
            var items: [DynamoDBItem] = []
            for value in values { items += try self.items(in: value, format: format) }
            return items
        case .object(let members):
            if members.count == 1, let only = members.first {
                if only.key == "Item", case .object = only.value { return [try item(only.value, format: format)] }
                if only.key == "Items", case .array = only.value { return try items(in: only.value, format: format) }
            }
            return [try item(json, format: format)]
        default:
            throw DynamoDBValueError("An item must be a JSON object of attributes.")
        }
    }

    private static func item(_ json: RelationalJSONValue, format: DynamoDBFileFormat) throws(DynamoDBValueError) -> DynamoDBItem {
        if format == .plainJSON {
            guard case .map(let item) = DynamoDBPlainJSON.value(json) else { throw DynamoDBValueError("An item must be a JSON object of attributes.") }
            return item
        }
        return try DynamoDBJSON.item(json, path: "")
    }

    /// Whether a sample of a JSON file looks like DynamoDB JSON: its first item's values are all objects of one type
    /// tag.
    public static func looksLikeDynamoDBJSON(_ sample: String) -> Bool {
        let tags = Set(DynamoDBValueType.allCases.map(\.rawValue))
        var text = Substring(sample.drop { $0.isWhitespace || $0 == "[" })
        if text.hasPrefix("{\"Item\"") || text.hasPrefix("{ \"Item\"") { return true }
        guard text.first == "{" else { return false }
        text = text.dropFirst()
        // The first attribute's value: `"name": {"S"`.
        guard let colon = text.firstIndex(of: ":") else { return false }
        let rest = text[text.index(after: colon)...].drop { $0.isWhitespace }
        guard rest.first == "{" else { return false }
        let inner = rest.dropFirst().drop { $0.isWhitespace }
        guard inner.first == "\"" else { return false }
        let tag = inner.dropFirst().prefix { $0 != "\"" }
        return tags.contains(String(tag))
    }
}
