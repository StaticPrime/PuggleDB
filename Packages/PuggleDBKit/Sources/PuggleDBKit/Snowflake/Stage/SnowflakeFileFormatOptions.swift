import Foundation

/// The kinds of file Snowflake loads from a stage (and CSV, JSON and Parquet, unloads into one).
public enum SnowflakeFileFormatType: String, CaseIterable, Hashable, Sendable, Identifiable {
    case csv = "CSV"
    case json = "JSON"
    case avro = "AVRO"
    case orc = "ORC"
    case parquet = "PARQUET"
    case xml = "XML"

    public var id: String { rawValue }

    /// COPY INTO a stage writes files of this type.
    public var canUnload: Bool { self == .csv || self == .json || self == .parquet }

    /// It's semi-structured: each record is one value (`$1`), not columns.
    public var isSemiStructured: Bool { self != .csv }

    /// The type a format's TYPE names ("csv", "Parquet"); nil for one PuggleDB doesn't know (CUSTOM).
    public init?(name: String) {
        self.init(rawValue: name.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'")).uppercased())
    }

    /// The options a format of this type takes, in the order the form shows them.
    public var options: [SnowflakeFileFormatOption] {
        SnowflakeFileFormatOption.all.filter { $0.types.contains(self) }
    }
}

/// One of a file format type's options: its name, the values it takes and its default, as DESCRIBE FILE FORMAT writes
/// them.
///
/// Text values are as SQL writes them inside quotes, escape sequences and all: `\n` is a new line, `\\` a backslash,
/// `\\N` a backslash and N (CSV's NULL marker); that's how DESCRIBE shows them too, so a value read is written back as it
/// was. A text option that also takes a word (NONE, AUTO) writes it bare.
public struct SnowflakeFileFormatOption: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        /// TRUE or FALSE.
        case boolean
        /// A whole number.
        case integer
        /// Text in quotes, or one of these words bare (NONE, AUTO).
        case text(words: [String])
        /// One of these words, bare.
        case choice([String])
        /// A list of texts: `('\\N', 'NULL')`.
        case list
    }

    public let name: String
    public let kind: Kind
    /// Its default, as DESCRIBE writes it.
    public let defaultValue: String
    public let types: Set<SnowflakeFileFormatType>
    /// What it does, in a sentence.
    public let help: String

    public var id: String { name }

    init(_ name: String, _ kind: Kind, _ defaultValue: String, _ types: Set<SnowflakeFileFormatType>, _ help: String) {
        self.name = name
        self.kind = kind
        self.defaultValue = defaultValue
        self.types = types
        self.help = help
    }

    /// A type's option by name ("field_delimiter" too).
    public static func named(_ name: String, of type: SnowflakeFileFormatType) -> SnowflakeFileFormatOption? {
        let upper = name.uppercased()
        return all.first { $0.name == upper && $0.types.contains(type) }
    }

    /// A value as SQL writes it after `NAME = `: TRUE, 3, GZIP, NONE, `'|'`, `('\\N', 'NULL')`. Nil for a value the
    /// option doesn't take (a word that isn't one of its choices, a number that isn't one), with `problem` saying why.
    public func sql(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .boolean:
            let upper = trimmed.uppercased()
            return ["TRUE", "FALSE"].contains(upper) ? upper : nil
        case .integer:
            return Int64(trimmed).map(String.init)
        case .choice(let words):
            let upper = trimmed.uppercased()
            return words.contains(upper) ? upper : nil
        case .text(let words):
            if words.contains(trimmed.uppercased()) { return trimmed.uppercased() }
            return SnowflakeFileFormatOption.quoted(value)
        case .list:
            return "(" + SnowflakeStageProperty.items(trimmed.hasPrefix("[") ? trimmed : "[" + trimmed + "]")
                .map(SnowflakeFileFormatOption.quoted).joined(separator: ", ") + ")"
        }
    }

    /// Why a value won't do, in a sentence; nil when it will.
    public func problem(_ value: String) -> String? {
        guard sql(value) == nil else { return nil }
        return switch kind {
        case .boolean: "\(name) is TRUE or FALSE."
        case .integer: "\(name) is a whole number."
        case .choice(let words): "\(name) is one of " + words.joined(separator: ", ") + "."
        case .text, .list: nil
        }
    }

    /// Text in single quotes with its escape sequences kept as typed (`\n` stays a new line to Snowflake): a quote is
    /// escaped, unless a backslash already escapes it, and a backslash left alone at the end stands for itself.
    public static func quoted(_ text: String) -> String {
        var result = "'"
        var backslashes = 0
        for character in text {
            if character == "\\" {
                backslashes += 1
                result.append(character)
                continue
            }
            if character == "'", backslashes % 2 == 0 { result += "\\" }
            result.append(character)
            backslashes = 0
        }
        if backslashes % 2 == 1 { result += "\\" }
        return result + "'"
    }

    // MARK: The options

    private static let compressions = ["AUTO", "GZIP", "BZ2", "BROTLI", "ZSTD", "DEFLATE", "RAW_DEFLATE", "NONE"]
    private static let csv: Set<SnowflakeFileFormatType> = [.csv]
    private static let json: Set<SnowflakeFileFormatType> = [.json]
    private static let parquet: Set<SnowflakeFileFormatType> = [.parquet]
    private static let xml: Set<SnowflakeFileFormatType> = [.xml]

    /// Every option of every type Snowflake documents, in the form's order: the ones most often set first.
    public static let all: [SnowflakeFileFormatOption] = [
        .init("COMPRESSION", .choice(compressions), "AUTO", [.csv, .json, .xml], "How the files are compressed; AUTO tells from the files."),
        .init("COMPRESSION", .choice(["AUTO", "GZIP", "BROTLI", "ZSTD", "DEFLATE", "RAW_DEFLATE", "NONE"]), "AUTO", [.avro],
              "How the files are compressed; AUTO tells from the files."),
        .init("COMPRESSION", .choice(["AUTO", "LZO", "SNAPPY", "NONE"]), "AUTO", parquet, "How the files’ columns are compressed."),
        .init("FIELD_DELIMITER", .text(words: ["NONE"]), ",", csv, "What separates fields: one or more characters, or NONE."),
        .init("RECORD_DELIMITER", .text(words: ["NONE"]), "\\n", csv, "What separates records: \\n is a new line; or NONE."),
        .init("SKIP_HEADER", .integer, "0", csv, "How many lines at the start of each file to skip."),
        .init("PARSE_HEADER", .boolean, "false", csv, "The first line names the columns (for MATCH_BY_COLUMN_NAME)."),
        .init("FIELD_OPTIONALLY_ENCLOSED_BY", .text(words: ["NONE"]), "NONE", csv, "The character fields may be enclosed in: \" or ', or NONE."),
        .init("NULL_IF", .list, "[\\\\N]", csv, "Texts read as NULL, separated by commas: \\\\N is a backslash and N."),
        .init("NULL_IF", .list, "[]", [.json, .avro, .orc, .parquet], "Texts read as NULL, separated by commas."),
        .init("EMPTY_FIELD_AS_NULL", .boolean, "true", csv, "An empty field is NULL."),
        .init("TRIM_SPACE", .boolean, "false", [.csv, .json, .avro, .orc, .parquet], "Spaces around fields are left out."),
        .init("ERROR_ON_COLUMN_COUNT_MISMATCH", .boolean, "true", csv, "A record with another number of fields than the table’s columns is an error."),
        .init("ESCAPE", .text(words: ["NONE"]), "NONE", csv, "The escape character for enclosed fields, or NONE."),
        .init("ESCAPE_UNENCLOSED_FIELD", .text(words: ["NONE"]), "\\\\", csv, "The escape character for fields not enclosed: \\\\ is a backslash; or NONE."),
        .init("SKIP_BLANK_LINES", .boolean, "false", csv, "Blank lines are skipped."),
        .init("MULTI_LINE", .boolean, "true", [.csv, .json], "A record may span lines."),
        .init("DATE_FORMAT", .text(words: ["AUTO"]), "AUTO", [.csv, .json], "How dates are written: YYYY-MM-DD, or AUTO."),
        .init("TIME_FORMAT", .text(words: ["AUTO"]), "AUTO", [.csv, .json], "How times are written: HH24:MI:SS, or AUTO."),
        .init("TIMESTAMP_FORMAT", .text(words: ["AUTO"]), "AUTO", [.csv, .json], "How timestamps are written, or AUTO."),
        .init("BINARY_FORMAT", .choice(["HEX", "BASE64", "UTF8"]), "HEX", [.csv, .json], "How binary values are written."),
        .init("ENCODING", .text(words: ["UTF8"]), "UTF8", csv, "The files’ character set: UTF8, or one such as 'ISO-8859-1'."),
        .init("FILE_EXTENSION", .text(words: ["NONE"]), "NONE", [.csv, .json], "The extension of unloaded files, or NONE for the type’s own."),
        .init("STRIP_OUTER_ARRAY", .boolean, "false", json, "An array around the records is taken off, each element a row."),
        .init("STRIP_NULL_VALUES", .boolean, "false", json, "Fields whose value is null are left out."),
        .init("ALLOW_DUPLICATE", .boolean, "false", json, "An object may name a field twice (the last value is kept)."),
        .init("ENABLE_OCTAL", .boolean, "false", json, "Numbers may be written in octal."),
        .init("IGNORE_UTF8_ERRORS", .boolean, "false", [.json, .xml], "Invalid UTF-8 is replaced rather than an error."),
        .init("BINARY_AS_TEXT", .boolean, "true", parquet, "Columns with no logical type are read as text."),
        .init("USE_LOGICAL_TYPE", .boolean, "false", parquet, "Parquet’s logical types are used for its values."),
        .init("USE_VECTORIZED_SCANNER", .boolean, "false", parquet, "Files are read with the vectorized scanner."),
        .init("PRESERVE_SPACE", .boolean, "false", xml, "Spaces in elements are kept."),
        .init("STRIP_OUTER_ELEMENT", .boolean, "false", xml, "The outer element is taken off, its children each a row."),
        .init("DISABLE_AUTO_CONVERT", .boolean, "false", xml, "Numbers and booleans stay text."),
        .init("REPLACE_INVALID_CHARACTERS", .boolean, "false", [.csv, .json, .avro, .orc, .parquet, .xml], "Invalid UTF-8 characters are replaced with �."),
        .init("SKIP_BYTE_ORDER_MARK", .boolean, "true", [.csv, .json, .xml], "A byte order mark at the start of a file is skipped."),
    ]
}

/// A file format's type and the options it sets, as `FILE_FORMAT = ( … )` and CREATE FILE FORMAT write them.
public struct SnowflakeFileFormatSettings: Hashable, Sendable {
    public var type: SnowflakeFileFormatType
    /// Options set, by name, their values as DESCRIBE writes them; an option missing is its default.
    public var values: [String: String]

    public init(type: SnowflakeFileFormatType = .csv, values: [String: String] = [:]) {
        self.type = type
        self.values = values
    }

    /// An option's value: what's set, else its default.
    public func value(of option: SnowflakeFileFormatOption) -> String {
        values[option.name] ?? option.defaultValue
    }

    /// The options set to something other than their defaults, of the type's options, in the form's order.
    public var changedOptions: [SnowflakeFileFormatOption] {
        type.options.filter { option in values[option.name].map { !Self.same($0, option.defaultValue, kind: option.kind) } ?? false }
    }

    /// `TYPE = CSV FIELD_DELIMITER = '|' SKIP_HEADER = 1`: the type, then each option set to something other than its
    /// default.
    public var sql: String {
        ([("TYPE", type.rawValue)] + changedOptions.compactMap { option in option.sql(value(of: option)).map { (option.name, $0) } })
            .map { $0.0 + " = " + $0.1 }.joined(separator: " ")
    }

    /// Why the settings won't do, in a sentence (the first option with a value it doesn't take); nil when they will.
    public var problem: String? {
        type.options.lazy.compactMap { option in self.values[option.name].flatMap(option.problem) }.first
    }

    /// The settings DESCRIBE FILE FORMAT (or a stage's STAGE_FILE_FORMAT) gives: its TYPE and every option's value.
    public init(properties: [SnowflakeStageProperty]) {
        let byName = Dictionary(properties.map { ($0.name.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        type = byName["TYPE"].flatMap { SnowflakeFileFormatType(name: $0.value) } ?? .csv
        var values: [String: String] = [:]
        for option in type.options {
            guard let property = byName[option.name] else { continue }
            values[option.name] = Self.formValue(property.value, kind: option.kind)
        }
        self.values = values
    }

    /// A value as the form shows it: a list without its brackets ("\\N, NULL"), booleans in lower case.
    public static func formValue(_ value: String, kind: SnowflakeFileFormatOption.Kind) -> String {
        switch kind {
        case .list: SnowflakeStageProperty.items(value).joined(separator: ", ")
        case .boolean: value.lowercased()
        default: value
        }
    }

    /// Whether two values mean the same for an option: booleans and words in any case, lists by their items.
    public static func same(_ lhs: String, _ rhs: String, kind: SnowflakeFileFormatOption.Kind) -> Bool {
        switch kind {
        case .boolean, .choice, .integer:
            lhs.trimmingCharacters(in: .whitespaces).uppercased() == rhs.trimmingCharacters(in: .whitespaces).uppercased()
        case .list:
            SnowflakeStageProperty.items(lhs.hasPrefix("[") ? lhs : "[" + lhs + "]") == SnowflakeStageProperty.items(rhs.hasPrefix("[") ? rhs : "[" + rhs + "]")
        case .text(let words):
            lhs == rhs || (words.contains(lhs.uppercased()) && lhs.uppercased() == rhs.uppercased())
        }
    }
}

/// Which file format a stage, a COPY or a query of staged files uses.
public enum SnowflakeFileFormatChoice: Hashable, Sendable {
    /// The stage's own (COPY), or CSV's defaults (a stage): nothing is written.
    case stageDefault
    /// A file format made with CREATE FILE FORMAT: `FILE_FORMAT = (FORMAT_NAME = 'DB.S.NAME')`.
    case named(RelationalObjectRef)
    /// Options of its own: `FILE_FORMAT = (TYPE = CSV …)`.
    case inline(SnowflakeFileFormatSettings)

    /// `FILE_FORMAT = ( … )`; nil for the stage's own.
    public var clause: String? {
        switch self {
        case .stageDefault: nil
        case .named(let ref): "FILE_FORMAT = (FORMAT_NAME = " + SnowflakeNames.literal(SnowflakeNames.qualified(ref)) + ")"
        case .inline(let settings): "FILE_FORMAT = (" + settings.sql + ")"
        }
    }

    /// The type it names, when it says (a named format's isn't known here).
    public var type: SnowflakeFileFormatType? {
        if case .inline(let settings) = self { return settings.type }
        return nil
    }
}
