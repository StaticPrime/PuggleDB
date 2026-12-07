import Foundation

/// Snowflake's column types read from their names as SQL writes them (`NUMBER(38,0)`, `VARCHAR(16777216)`,
/// `TIMESTAMP_NTZ(9)`, `ARRAY(NUMBER(38,0))`, `VECTOR(FLOAT, 256)`), with their synonyms (`INT`, `STRING`, `DOUBLE`,
/// `DATETIME`…) and the result's own type words (`FIXED`, `REAL`, `TEXT`) read as the types they stand for.
enum SnowflakeColumnTypes {
    /// The type families, by how values behave.
    enum Base: String, Hashable, Sendable {
        case number = "NUMBER", float = "FLOAT", varchar = "VARCHAR", binary = "BINARY", boolean = "BOOLEAN", date = "DATE", time = "TIME"
        case timestampNTZ = "TIMESTAMP_NTZ", timestampLTZ = "TIMESTAMP_LTZ", timestampTZ = "TIMESTAMP_TZ"
        case variant = "VARIANT", object = "OBJECT", array = "ARRAY", map = "MAP", geography = "GEOGRAPHY", geometry = "GEOMETRY"
        case vector = "VECTOR", decfloat = "DECFLOAT", interval = "INTERVAL", ipAddress = "IPADDRESS", other = ""
    }

    /// A type as its name says.
    struct Parsed: Hashable, Sendable {
        var base: Base
        /// The name's first word in capitals ("NUMBER", "INT", "STRING"), or the whole name for a type PuggleDB doesn't know.
        var word: String
        /// What's inside the parentheses, as written ("38,0", "NUMBER(38,0)", "FLOAT, 256"); empty without them.
        var arguments: String
        /// NUMBER's precision and scale (38 and 0 unless given).
        var precision: Int?
        var scale: Int?
        /// VARCHAR's and BINARY's length, in characters or bytes; nil without one.
        var length: Int?
        /// TIME's and the timestamps' fraction digits (9 unless given).
        var fractionDigits: Int?
        /// A structured ARRAY, OBJECT or MAP: the type of its elements or fields is written in parentheses.
        var isStructured: Bool { (base == .array || base == .object || base == .map) && !arguments.isEmpty }
        /// VECTOR's element type ("INT" or "FLOAT") and dimension.
        var vectorElement: String?
        var vectorDimension: Int?
    }

    /// The type a parameter is sent as when its value goes as text, for Snowflake to convert where it's used.
    static let textBind = RelationalColumnType(name: "TEXT", category: .text)

    /// Reads a type's name.
    static func parse(_ name: String) -> Parsed {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var head = trimmed
        var arguments = ""
        if let open = trimmed.firstIndex(of: "("), trimmed.hasSuffix(")") {
            head = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
            arguments = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)]).trimmingCharacters(in: .whitespaces)
        }
        let words = head.uppercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let word = words.first ?? trimmed.uppercased()
        let numbers = arguments.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        var parsed = Parsed(base: .other, word: word, arguments: arguments)
        switch word {
        case "NUMBER", "DECIMAL", "NUMERIC", "DEC", "FIXED":
            parsed.base = .number
            parsed.precision = numbers.first.flatMap { $0 } ?? 38
            parsed.scale = numbers.count > 1 ? numbers[1] ?? 0 : 0
        case "INT", "INTEGER", "BIGINT", "SMALLINT", "TINYINT", "BYTEINT":
            parsed.base = .number
            parsed.precision = 38
            parsed.scale = 0
        case "FLOAT", "FLOAT4", "FLOAT8", "DOUBLE", "REAL":
            parsed.base = .float
        case "VARCHAR", "CHAR", "CHARACTER", "NCHAR", "STRING", "TEXT", "NVARCHAR", "NVARCHAR2":
            parsed.base = .varchar
            parsed.length = numbers.first.flatMap { $0 } ?? ((word == "CHAR" || word == "CHARACTER" || word == "NCHAR") && !words.contains("VARYING") ? 1 : nil)
        case "BINARY", "VARBINARY":
            parsed.base = .binary
            parsed.length = numbers.first.flatMap { $0 }
        case "BOOLEAN":
            parsed.base = .boolean
        case "DATE":
            parsed.base = .date
        case "TIME":
            parsed.base = .time
            parsed.fractionDigits = numbers.first.flatMap { $0 } ?? 9
        case "TIMESTAMP_NTZ", "DATETIME", "TIMESTAMP", "TIMESTAMPNTZ":
            parsed.base = .timestampNTZ
            parsed.fractionDigits = numbers.first.flatMap { $0 } ?? 9
        case "TIMESTAMP_LTZ", "TIMESTAMPLTZ":
            parsed.base = .timestampLTZ
            parsed.fractionDigits = numbers.first.flatMap { $0 } ?? 9
        case "TIMESTAMP_TZ", "TIMESTAMPTZ":
            parsed.base = .timestampTZ
            parsed.fractionDigits = numbers.first.flatMap { $0 } ?? 9
        case "VARIANT": parsed.base = .variant
        case "OBJECT": parsed.base = .object
        case "ARRAY": parsed.base = .array
        case "MAP": parsed.base = .map
        case "GEOGRAPHY": parsed.base = .geography
        case "GEOMETRY": parsed.base = .geometry
        case "VECTOR":
            parsed.base = .vector
            let parts = arguments.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
            parsed.vectorElement = parts.first
            parsed.vectorDimension = parts.count > 1 ? Int(parts[1]) : nil
        case "DECFLOAT":
            parsed.base = .decfloat
        case "IPADDRESS":
            parsed.base = .ipAddress
        default:
            // INTERVAL YEAR TO MONTH, INTERVAL DAY TO SECOND…, and the result's own words (INTERVAL_YEAR_MONTH).
            if word.hasPrefix("INTERVAL") { parsed.base = .interval }
        }
        if word == "TIMESTAMP", words.count >= 3, words.contains("ZONE") {
            parsed.base = words.contains("LOCAL") ? .timestampLTZ : words.contains("WITHOUT") ? .timestampNTZ : .timestampTZ
        }
        return parsed
    }

    /// How a type's values behave: NUMBER with scale 0 whole numbers, with a scale exact decimals; FLOAT floating point;
    /// text, bytes, true or false, dates, times, timestamps (TIMESTAMP_LTZ and TIMESTAMP_TZ with their offset); VARIANT,
    /// OBJECT, ARRAY and MAP, structured or not, JSON; GEOGRAPHY and GEOMETRY spatial; VECTOR a vector.
    static func category(of name: String) -> RelationalValueCategory {
        category(of: parse(name))
    }

    static func category(of parsed: Parsed) -> RelationalValueCategory {
        switch parsed.base {
        case .number: (parsed.scale ?? 0) == 0 ? .integer : .decimal
        case .float: .floatingPoint
        case .varchar: .text
        case .binary: .binary
        case .boolean: .boolean
        case .date: .date
        case .time: .time
        case .timestampNTZ: .timestamp
        case .timestampLTZ, .timestampTZ: .timestampWithTimeZone
        case .variant, .object, .array, .map: .json
        case .geography, .geometry: .spatial
        case .vector: .vector
        case .decfloat: .decimal
        case .interval: .interval
        case .ipAddress: .network
        case .other: .other
        }
    }

    /// A column type by its name as SQL writes it, with its category.
    static func columnType(_ name: String) -> RelationalColumnType {
        RelationalColumnType(name: name, category: category(of: name))
    }

    /// The type's name as Snowflake writes it in DESCRIBE, synonyms resolved, to tell whether two names are one type:
    /// `INT` is `NUMBER(38,0)`, `STRING` is `VARCHAR(16777216)`, `DOUBLE` is `FLOAT`, `DATETIME` is
    /// `TIMESTAMP_NTZ(9)`. A type PuggleDB doesn't know comes back in capitals, as written.
    static func normalized(_ name: String) -> String {
        let parsed = parse(name)
        switch parsed.base {
        case .number: return "NUMBER(\(parsed.precision ?? 38),\(parsed.scale ?? 0))"
        case .float: return "FLOAT"
        case .varchar: return "VARCHAR(\(parsed.length ?? 16_777_216))"
        case .binary: return "BINARY(\(parsed.length ?? 8_388_608))"
        case .time, .timestampNTZ, .timestampLTZ, .timestampTZ: return parsed.base.rawValue + "(\(parsed.fractionDigits ?? 9))"
        case .array, .object, .map:
            guard parsed.isStructured else { return parsed.base.rawValue }
            return parsed.base.rawValue + "(" + parsed.arguments.uppercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") + ")"
        case .vector: return "VECTOR(\(parsed.vectorElement ?? "FLOAT"), \(parsed.vectorDimension.map(String.init) ?? ""))"
        case .other, .interval: return name.uppercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        default: return parsed.base.rawValue
        }
    }
}
