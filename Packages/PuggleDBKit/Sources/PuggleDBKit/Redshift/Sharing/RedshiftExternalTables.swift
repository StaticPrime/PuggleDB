import Foundation

/// A column of an external table to make: its name, and its type as CREATE EXTERNAL TABLE writes it (`integer`,
/// `varchar(256)`, `decimal(8,2)`, `struct<a:int,b:array<varchar(20)>>`).
public struct RedshiftExternalColumnDraft: Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var type: String

    public init(name: String = "", type: String = "varchar(256)", id: UUID = UUID()) {
        self.id = id
        self.name = name
        self.type = type
    }
}

/// A table property or SerDe property: `'key'='value'`. Keys are case-sensitive.
public struct RedshiftExternalProperty: Hashable, Sendable, Identifiable {
    public var id: UUID
    public var key: String
    public var value: String

    public init(key: String = "", value: String = "", id: UUID = UUID()) {
        self.id = id
        self.key = key
        self.value = value
    }
}

/// How an external table's files are stored: STORED AS's words (dg/r_CREATE_EXTERNAL_TABLE.html).
public enum RedshiftExternalFileFormat: Hashable, Sendable {
    case parquet
    case orc
    /// Text files: delimited text, CSV and JSON.
    case textFile
    case rcFile
    case sequenceFile
    case avro
    /// Files read and written by these classes: `INPUTFORMAT '…' OUTPUTFORMAT '…'`.
    case classes(input: String, output: String)

    /// The formats STORED AS names, for the form.
    public static let named: [Self] = [.parquet, .orc, .textFile, .avro, .rcFile, .sequenceFile]

    /// The formats ALTER TABLE … SET FILE FORMAT takes (dg/r_ALTER_TABLE.html).
    public static let settable: [Self] = [.parquet, .textFile, .avro, .rcFile, .sequenceFile]

    /// STORED AS's words: `PARQUET`, `INPUTFORMAT '…' OUTPUTFORMAT '…'`.
    public var sql: String {
        switch self {
        case .parquet: "PARQUET"
        case .orc: "ORC"
        case .textFile: "TEXTFILE"
        case .rcFile: "RCFILE"
        case .sequenceFile: "SEQUENCEFILE"
        case .avro: "AVRO"
        case .classes(let input, let output):
            "INPUTFORMAT " + RedshiftLiterals.string(input.trimmingCharacters(in: .whitespaces))
                + " OUTPUTFORMAT " + RedshiftLiterals.string(output.trimmingCharacters(in: .whitespaces))
        }
    }

    /// What the form calls it.
    public var title: String {
        switch self {
        case .parquet: "Parquet"
        case .orc: "ORC"
        case .textFile: "Text"
        case .rcFile: "RCFile"
        case .sequenceFile: "SequenceFile"
        case .avro: "Avro"
        case .classes: "Input and output classes"
        }
    }

    /// The format a table's classes name, as SVV_EXTERNAL_TABLES gives them; `.classes` for others.
    public init(inputFormat: String, outputFormat: String) {
        switch inputFormat.trimmingCharacters(in: .whitespaces) {
        case "org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat": self = .parquet
        case "org.apache.hadoop.hive.ql.io.orc.OrcInputFormat": self = .orc
        case "org.apache.hadoop.mapred.TextInputFormat": self = .textFile
        case "org.apache.hadoop.hive.ql.io.RCFileInputFormat": self = .rcFile
        case "org.apache.hadoop.mapred.SequenceFileInputFormat": self = .sequenceFile
        case "org.apache.hadoop.hive.ql.io.avro.AvroContainerInputFormat": self = .avro
        default: self = .classes(input: inputFormat, output: outputFormat)
        }
    }
}

/// How an external table's text files are split into rows and fields: ROW FORMAT.
public enum RedshiftExternalRowFormat: Hashable, Sendable {
    /// Nothing written: the file format's own (Parquet, ORC, Avro).
    case none
    /// `ROW FORMAT DELIMITED`, fields ending at `fields` and rows at `lines`, each a character or an escape (`\t`, `\001`);
    /// "" for the default (`\001` and a line break).
    case delimited(fields: String, lines: String)
    /// `ROW FORMAT SERDE 'class'`, with its properties (`WITH SERDEPROPERTIES`).
    case serde(String, properties: [RedshiftExternalProperty])
}

/// A starting point for a new external table's format: the row format and file format a kind of file takes.
public enum RedshiftExternalTablePreset: String, CaseIterable, Hashable, Sendable, Identifiable {
    case parquet, orc, avro, csv, delimited, json

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .parquet: "Parquet"
        case .orc: "ORC"
        case .avro: "Avro"
        case .csv: "CSV, with quoted fields"
        case .delimited: "Delimited text"
        case .json: "JSON"
        }
    }

    public var rowFormat: RedshiftExternalRowFormat {
        switch self {
        case .parquet, .orc, .avro: .none
        case .csv: .serde(RedshiftExternalTables.csvSerDe, properties: [])
        case .delimited: .delimited(fields: ",", lines: "")
        case .json: .serde(RedshiftExternalTables.jsonSerDe, properties: [])
        }
    }

    public var fileFormat: RedshiftExternalFileFormat {
        switch self {
        case .parquet: .parquet
        case .orc: .orc
        case .avro: .avro
        case .csv, .delimited, .json: .textFile
        }
    }
}

/// A table property CREATE EXTERNAL TABLE documents, for the form to offer (dg/r_CREATE_EXTERNAL_TABLE.html).
public struct RedshiftExternalPropertyHint: Hashable, Sendable, Identifiable {
    /// The property's name, case and all.
    public let key: String
    /// What it does, in a sentence.
    public let help: String
    /// The values it takes, when it takes a few words.
    public let choices: [String]

    public var id: String { key }
}

// MARK: Creating

/// An external table to make in an external schema: CREATE EXTERNAL TABLE (dg/r_CREATE_EXTERNAL_TABLE.html). Redshift
/// refuses it inside a transaction block, so it runs on its own.
public struct RedshiftExternalTableDraft: Hashable, Sendable {
    /// The external schema it's made in, as Redshift keeps its name.
    public var schema: String
    /// The table's name, as typed; it's made folded as Redshift keeps it.
    public var name: String
    public var columns: [RedshiftExternalColumnDraft]
    /// The columns the files are partitioned by (`PARTITIONED BY`), which can't share a name with a column.
    public var partitionColumns: [RedshiftExternalColumnDraft] = []
    public var rowFormat: RedshiftExternalRowFormat
    public var fileFormat: RedshiftExternalFileFormat
    /// The Amazon S3 folder with the files (`s3://bucket/folder/`), or a manifest file listing them.
    public var location = ""
    /// TABLE PROPERTIES, in order.
    public var properties: [RedshiftExternalProperty] = []

    public init(schema: String, name: String = "", columns: [RedshiftExternalColumnDraft] = [RedshiftExternalColumnDraft()],
                preset: RedshiftExternalTablePreset = .parquet) {
        self.schema = schema
        self.name = name
        self.columns = columns
        rowFormat = preset.rowFormat
        fileFormat = preset.fileFormat
    }

    /// The table's name as Redshift keeps it.
    public func storedName(dialect: RedshiftDialect = RedshiftDialect()) -> String {
        RedshiftSharingNames.newName(name, dialect: dialect)
    }

    /// The table it makes, in `database`.
    public func ref(in database: String, dialect: RedshiftDialect = RedshiftDialect()) -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: schema, name: storedName(dialect: dialect))
    }

    /// Why it can't be made yet, in a sentence; nil when it can.
    public func problem(dialect: RedshiftDialect = RedshiftDialect()) -> String? {
        if schema.isEmpty { return "Choose the external schema to make the table in." }
        if let problem = RedshiftSharingNames.problem(name, naming: "the table") { return problem }
        if columns.isEmpty { return "Add the table’s columns." }
        if columns.count + partitionColumns.count > RedshiftExternalTables.maxColumns {
            return "An external table has at most \(RedshiftExternalTables.maxColumns) columns, partition columns included."
        }
        var seen: Set<String> = []
        for (index, column) in (columns + partitionColumns).enumerated() {
            let isPartition = index >= columns.count
            let what = isPartition ? "partition column" : "column"
            if let problem = RedshiftSharingNames.problem(column.name, naming: "each \(what)") { return problem }
            let name = RedshiftSharingNames.newName(column.name, dialect: dialect)
            if RedshiftExternalTables.pseudocolumns.contains(name.lowercased()) {
                return "\(name) is a name Redshift keeps for its own pseudocolumn: choose another."
            }
            if !seen.insert(name).inserted {
                return isPartition && columns.contains(where: { RedshiftSharingNames.newName($0.name, dialect: dialect) == name })
                    ? "Partition column \(name) has a column’s name: a partition column can’t be one of the table’s columns."
                    : "Two columns are named \(name)."
            }
            if let problem = RedshiftExternalTables.typeProblem(column.type, column: name) { return problem }
            let base = RedshiftLiterals.baseTypeName(column.type)
            if base == "varbyte" || base == "varbinary" || base == "binary varying" {
                if isPartition { return "Partition column \(name) can’t be VARBYTE." }
                if fileFormat != .parquet && fileFormat != .orc { return "VARBYTE columns are read only from Parquet and ORC files." }
            }
        }
        if let problem = RedshiftExternalTables.locationProblem(location) { return problem }
        switch rowFormat {
        case .none:
            break
        case .delimited(let fields, let lines):
            if !fields.isEmpty, RedshiftExternalTables.delimiter(fields) == nil {
                return "The field delimiter is one ASCII character, or an escape: \\t, or octal \\001 to \\177."
            }
            if !lines.isEmpty, RedshiftExternalTables.delimiter(lines) == nil {
                return "The line delimiter is one ASCII character, or an escape: \\n, or octal \\001 to \\177."
            }
        case .serde(let serde, let properties):
            if !RedshiftExternalTables.isClassName(serde) { return "Type the SerDe’s class name: org.openx.data.jsonserde.JsonSerDe, for one." }
            if let problem = RedshiftExternalTables.propertiesProblem(properties, naming: "SerDe property") { return problem }
        }
        if case .classes(let input, let output) = fileFormat {
            if !RedshiftExternalTables.isClassName(input) { return "Type the input format’s class name." }
            if !RedshiftExternalTables.isClassName(output) { return "Type the output format’s class name." }
        }
        return RedshiftExternalTables.propertiesProblem(properties, naming: "table property")
    }

    /// CREATE EXTERNAL TABLE, its columns a line each, then a clause a line.
    public func createSQL(dialect: RedshiftDialect = RedshiftDialect()) -> String {
        func columnLine(_ column: RedshiftExternalColumnDraft) -> String {
            RedshiftSharingNames.quoted(RedshiftSharingNames.newName(column.name, dialect: dialect), dialect: dialect) + " "
                + column.type.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var lines = ["CREATE EXTERNAL TABLE " + RedshiftSharingNames.qualified(schema: schema, name: storedName(dialect: dialect), dialect: dialect) + " ("]
        lines += columns.enumerated().map { "  " + columnLine($0.element) + ($0.offset == columns.count - 1 ? "" : ",") }
        lines.append(")")
        if !partitionColumns.isEmpty { lines.append("PARTITIONED BY (" + partitionColumns.map(columnLine).joined(separator: ", ") + ")") }
        switch rowFormat {
        case .none:
            break
        case .delimited(let fields, let rows):
            lines.append("ROW FORMAT DELIMITED")
            if let character = RedshiftExternalTables.delimiter(fields) { lines.append("  FIELDS TERMINATED BY " + RedshiftLiterals.string(String(character))) }
            // A line break is the default; written, it would split the literal over two lines.
            if let character = RedshiftExternalTables.delimiter(rows), character != "\n" {
                lines.append("  LINES TERMINATED BY " + RedshiftLiterals.string(String(character)))
            }
        case .serde(let serde, let properties):
            lines.append("ROW FORMAT SERDE " + RedshiftLiterals.string(serde.trimmingCharacters(in: .whitespaces)))
            let written = properties.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
            if !written.isEmpty { lines.append("WITH SERDEPROPERTIES (" + RedshiftExternalTables.propertyList(written) + ")") }
        }
        lines.append("STORED AS " + fileFormat.sql)
        lines.append("LOCATION " + RedshiftLiterals.string(location.trimmingCharacters(in: .whitespacesAndNewlines)))
        let written = properties.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
        if !written.isEmpty { lines.append("TABLE PROPERTIES (" + RedshiftExternalTables.propertyList(written) + ")") }
        return lines.joined(separator: "\n")
    }

    /// The change that makes it: on its own, with what it reads and what comes next.
    public func createChange(dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let table = schema + "." + storedName(dialect: dialect)
        var notes = ["Makes external table \(table) over the \(fileFormat.title) files at \(location.trimmingCharacters(in: .whitespacesAndNewlines)). The files aren’t changed."]
        if case .delimited(let fields, let lines) = rowFormat {
            let field = RedshiftExternalTables.delimiter(fields).map(RedshiftExternalTables.describe) ?? "character \\001"
            let line = RedshiftExternalTables.delimiter(lines).map(RedshiftExternalTables.describe) ?? "line break"
            notes.append("Fields end at each \(field), and rows at each \(line).")
        }
        if !partitionColumns.isEmpty { notes.append("Add its partitions next: until they’re added, the table reads no rows.") }
        notes.append("Runs on its own: Redshift doesn’t make external tables inside a transaction.")
        return RedshiftSharingChange(statements: [createSQL(dialect: dialect)], runsAlone: true, notes: notes)
    }
}

// MARK: Partitions

/// A partition column's value in a partition: `saledate='2008-01'`.
public struct RedshiftExternalPartitionValue: Hashable, Sendable {
    public var column: String
    public var value: String

    public init(column: String, value: String) {
        self.column = column
        self.value = value
    }
}

/// A partition: its columns' values, and the Amazon S3 folder (or manifest file) with its files.
public struct RedshiftExternalPartitionSpec: Hashable, Sendable {
    public var values: [RedshiftExternalPartitionValue]
    public var location: String

    public init(values: [RedshiftExternalPartitionValue], location: String) {
        self.values = values
        self.location = location
    }

    /// `saledate=2008-01, event=101`, for showing.
    public var displayName: String {
        values.map { $0.column + "=" + $0.value }.joined(separator: ", ")
    }
}

// MARK: Reading

/// An external table, as SVV_EXTERNAL_TABLES gives it (dg/r_SVV_EXTERNAL_TABLES.html).
public struct RedshiftExternalTableInfo: Hashable, Sendable, Identifiable {
    /// The Redshift database its external schema is in.
    public var database: String
    public var schema: String
    public var name: String
    /// The table's type, in Redshift's words.
    public var type: String
    public var location: String
    public var inputFormat: String
    public var outputFormat: String
    /// The SerDe that reads its rows.
    public var serializationLibrary: String
    public var serdeParameters: [String: String]
    public var isCompressed: Bool
    /// Its table properties, by name.
    public var parameters: [String: String]

    public var id: String { schema + "." + name }

    public init(database: String = "", schema: String, name: String, type: String = "", location: String = "", inputFormat: String = "",
                outputFormat: String = "", serializationLibrary: String = "", serdeParameters: [String: String] = [:], isCompressed: Bool = false,
                parameters: [String: String] = [:]) {
        self.database = database
        self.schema = schema
        self.name = name
        self.type = type
        self.location = location
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.serializationLibrary = serializationLibrary
        self.serdeParameters = serdeParameters
        self.isCompressed = isCompressed
        self.parameters = parameters
    }

    /// How its files are stored.
    public var fileFormat: RedshiftExternalFileFormat { RedshiftExternalFileFormat(inputFormat: inputFormat, outputFormat: outputFormat) }

    public var ref: RelationalObjectRef { RelationalObjectRef(database: database, schema: schema, name: name) }
}

/// A column of an external table, as SVV_EXTERNAL_COLUMNS gives it (dg/r_SVV_EXTERNAL_COLUMNS.html).
public struct RedshiftExternalColumnInfo: Hashable, Sendable, Identifiable {
    public var name: String
    /// Its type as the catalog keeps it: `int`, `varchar(256)`, `struct<…>`.
    public var type: String
    /// Its place, from 1.
    public var position: Int
    /// Its place among the partition columns, from 1; 0 for a column that isn't one.
    public var partitionKey: Int
    /// Whether it may be NULL, when the catalog says.
    public var isNullable: Bool?

    public var id: String { name }

    public init(name: String, type: String, position: Int, partitionKey: Int = 0, isNullable: Bool? = nil) {
        self.name = name
        self.type = type
        self.position = position
        self.partitionKey = partitionKey
        self.isNullable = isNullable
    }

    public var isPartitionKey: Bool { partitionKey > 0 }
}

/// A partition of an external table, as SVV_EXTERNAL_PARTITIONS gives it (dg/r_SVV_EXTERNAL_PARTITIONS.html).
public struct RedshiftExternalPartitionInfo: Hashable, Sendable, Identifiable {
    /// Its partition columns' values, in the columns' order.
    public var values: [String]
    public var location: String
    public var inputFormat: String
    public var outputFormat: String
    public var serializationLibrary: String
    public var isCompressed: Bool
    public var parameters: [String: String]

    public var id: String { values.joined(separator: "\u{1F}") }

    public init(values: [String], location: String, inputFormat: String = "", outputFormat: String = "", serializationLibrary: String = "",
                isCompressed: Bool = false, parameters: [String: String] = [:]) {
        self.values = values
        self.location = location
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.serializationLibrary = serializationLibrary
        self.isCompressed = isCompressed
        self.parameters = parameters
    }

    /// SVV_EXTERNAL_PARTITIONS cuts locations at 128 characters, so a location that long may be longer.
    public var mayBeCut: Bool { location.count >= RedshiftExternalTables.partitionLocationLimit }

    /// The partition with its columns' names, to change or drop it; nil when the values don't match the columns.
    public func spec(keys: [String]) -> RedshiftExternalPartitionSpec? {
        guard keys.count == values.count, !keys.isEmpty else { return nil }
        return RedshiftExternalPartitionSpec(values: zip(keys, values).map { RedshiftExternalPartitionValue(column: $0, value: $1) }, location: location)
    }
}

/// External tables: their statements, each of which runs on its own, and their reads.
public enum RedshiftExternalTables {
    /// The most columns an external table may have, partition columns included, leaving room for its pseudocolumns.
    public static let maxColumns = 1_598
    /// The most partitions one ALTER TABLE adds to an AWS Glue Data Catalog table (dg/c-spectrum-external-tables.html).
    public static let maxPartitionsPerStatement = 100
    /// The characters of a partition's location SVV_EXTERNAL_PARTITIONS keeps.
    public static let partitionLocationLimit = 128
    /// The names Redshift keeps for an external table's pseudocolumns.
    public static let pseudocolumns: Set<String> = ["$path", "$size", "$spectrum_oid"]

    /// The SerDe for CSV files with quoted fields.
    public static let csvSerDe = "org.apache.hadoop.hive.serde2.OpenCSVSerde"
    /// The SerDe for JSON files.
    public static let jsonSerDe = "org.openx.data.jsonserde.JsonSerDe"
    /// The SerDes CREATE EXTERNAL TABLE documents, for the form to offer.
    public static let serdes = [csvSerDe, jsonSerDe, "org.apache.hadoop.hive.serde2.RegexSerDe", "com.amazonaws.glue.serde.GrokSerDe",
                                "com.amazon.ionhiveserde.IonHiveSerDe", "org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe"]

    /// The column types an external table takes (dg/r_CREATE_EXTERNAL_TABLE.html), for the form to offer.
    public static let columnTypes = ["smallint", "integer", "bigint", "decimal(18,2)", "real", "double precision", "boolean", "char(10)", "varchar(256)",
                                     "varbyte", "date", "timestamp"]

    /// The table properties CREATE EXTERNAL TABLE documents.
    public static let propertyHints: [RedshiftExternalPropertyHint] = [
        RedshiftExternalPropertyHint(key: "numRows", help: "How many rows the table has, for planning queries.", choices: []),
        RedshiftExternalPropertyHint(key: "skip.header.line.count", help: "Lines to skip at the top of each file: a header.", choices: []),
        RedshiftExternalPropertyHint(key: "serialization.null.format", help: "The text that stands for NULL.", choices: []),
        RedshiftExternalPropertyHint(key: "compression_type", help: "How the files are compressed, when their names don’t say.",
                                     choices: ["bzip2", "gzip", "none", "snappy"]),
        RedshiftExternalPropertyHint(key: "data_cleansing_enabled", help: "Whether the handling properties below apply.", choices: ["true", "false"]),
        RedshiftExternalPropertyHint(key: "invalid_char_handling", help: "What a value with characters that aren’t valid does.",
                                     choices: ["DISABLED", "FAIL", "SET_TO_NULL", "DROP_ROW", "REPLACE"]),
        RedshiftExternalPropertyHint(key: "replacement_char", help: "The character that replaces one that isn’t valid.", choices: []),
        RedshiftExternalPropertyHint(key: "numeric_overflow_handling", help: "What a number too big for its column does.",
                                     choices: ["DISABLED", "FAIL", "SET_TO_NULL", "DROP_ROW"]),
        RedshiftExternalPropertyHint(key: "surplus_bytes_handling", help: "What a VARBYTE value too long for its column does.",
                                     choices: ["SET_TO_NULL", "DISABLED", "FAIL", "DROP_ROW", "TRUNCATE"]),
        RedshiftExternalPropertyHint(key: "surplus_char_handling", help: "What text too long for its column does.",
                                     choices: ["SET_TO_NULL", "DISABLED", "FAIL", "DROP_ROW", "TRUNCATE"]),
        RedshiftExternalPropertyHint(key: "column_count_mismatch_handling", help: "What a row with more or fewer fields than columns does.",
                                     choices: ["DISABLED", "FAIL", "SET_TO_NULL", "DROP_ROW"]),
        RedshiftExternalPropertyHint(key: "orc.schema.resolution", help: "How ORC columns are matched: by name or by position.", choices: ["name", "position"]),
        RedshiftExternalPropertyHint(key: "write.parallel", help: "Whether INSERT writes files in parallel.", choices: ["on", "off"]),
        RedshiftExternalPropertyHint(key: "write.maxfilesize.mb", help: "The largest file INSERT writes, from 5 to 6200 MB.", choices: []),
        RedshiftExternalPropertyHint(key: "write.kms.key.id", help: "The AWS KMS key INSERT encrypts files with.", choices: []),
    ]

    // MARK: Checks

    /// The character a delimiter's text stands for: the character itself (one ASCII character), or an escape: `\t`,
    /// `\n`, `\r`, `\\`, or octal `\001` to `\177` (dg/r_CREATE_EXTERNAL_TABLE.html). Nil for anything else.
    public static func delimiter(_ text: String) -> Character? {
        let scalars = Array(text.unicodeScalars)
        if scalars.count == 1 {
            return (1...127).contains(scalars[0].value) ? Character(scalars[0]) : nil
        }
        guard scalars.count >= 2, scalars[0] == "\\" else { return nil }
        let rest = scalars.dropFirst()
        if rest.count == 1 {
            switch rest.first {
            case "t": return "\t"
            case "n": return "\n"
            case "r": return "\r"
            case "\\": return "\\"
            default: break
            }
        }
        guard rest.count <= 3, rest.allSatisfy({ ("0"..."7").contains($0) }) else { return nil }
        let value = rest.reduce(UInt32(0)) { $0 * 8 + ($1.value - 48) }
        guard (1...127).contains(value), let scalar = Unicode.Scalar(value) else { return nil }
        return Character(scalar)
    }

    /// A delimiter in words, for the review: "tab", "‘|’", "character \001".
    static func describe(_ character: Character) -> String {
        switch character {
        case "\t": return "tab"
        case "\n": return "line break"
        case "\r": return "carriage return"
        case " ": return "space"
        default:
            let value = character.unicodeScalars.first?.value ?? 0
            if value >= 0x20, value != 0x7F { return "‘\(character)’" }
            let octal = String(value, radix: 8)
            return "character \\" + String(repeating: "0", count: max(0, 3 - octal.count)) + octal
        }
    }

    /// Why a column's type can't be written as typed, in a sentence; nil when it can. A type is letters, digits, spaces,
    /// `_ ( ) , < > : . "`, with its brackets and quotes closed, so nothing typed there can end the statement.
    static func typeProblem(_ type: String, column: String) -> String? {
        let text = type.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "Give column \(column) a type." }
        var parentheses = 0, angles = 0, quotes = 0
        for scalar in text.unicodeScalars {
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", " ", "_", ",", ":", ".": break
            case "(": parentheses += 1
            case ")": parentheses -= 1
            case "<": angles += 1
            case ">": angles -= 1
            case "\"": quotes += 1
            default: return "Column \(column)’s type has “\(Character(scalar))” in it, which a type doesn’t."
            }
            if parentheses < 0 || angles < 0 { return "Column \(column)’s type closes a bracket it didn’t open." }
        }
        if parentheses != 0 || angles != 0 || quotes % 2 != 0 { return "Column \(column)’s type leaves a bracket or a quote open." }
        return nil
    }

    /// Why a location can't be used, in a sentence; nil when it can: an Amazon S3 folder or manifest file.
    public static func locationProblem(_ location: String) -> String? {
        let text = location.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "Type the Amazon S3 folder with the table’s files: s3://bucket/folder/." }
        guard text.hasPrefix("s3://"), text.count > "s3://".count, !text.dropFirst("s3://".count).hasPrefix("/") else {
            return "The location is an Amazon S3 folder or manifest file: s3://bucket/folder/."
        }
        return nil
    }

    /// Whether text is a Java class's name: `org.openx.data.jsonserde.JsonSerDe`.
    static func isClassName(_ text: String) -> Bool {
        let name = text.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.hasPrefix("."), !name.hasSuffix(".") else { return false }
        return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "_$.".unicodeScalars.contains($0) }
    }

    /// Why properties can't be written, in a sentence; nil when they can: each has a key, and no key comes twice.
    static func propertiesProblem(_ properties: [RedshiftExternalProperty], naming what: String) -> String? {
        var keys: Set<String> = []
        for property in properties {
            let key = property.key.trimmingCharacters(in: .whitespaces)
            if key.isEmpty {
                if property.value.isEmpty { continue }
                return "Give each \(what) a name."
            }
            if !keys.insert(key).inserted { return "\(what.prefix(1).uppercased() + what.dropFirst()) \(key) is given twice." }
        }
        return nil
    }

    /// `'key'='value', 'key'='value'`.
    static func propertyList(_ properties: [RedshiftExternalProperty]) -> String {
        properties.map { RedshiftLiterals.string($0.key.trimmingCharacters(in: .whitespaces)) + "=" + RedshiftLiterals.string($0.value) }.joined(separator: ", ")
    }

    // MARK: Changing

    /// `PARTITION (saledate='2008-01', event='101')`.
    static func partitionClause(_ values: [RedshiftExternalPartitionValue], dialect: RedshiftDialect) -> String {
        "PARTITION (" + values.map { RedshiftSharingNames.quoted($0.column, dialect: dialect) + "=" + RedshiftLiterals.string($0.value) }.joined(separator: ", ") + ")"
    }

    /// Why partitions can't be added or changed as given, in a sentence; nil when they can. `keys` are the table's
    /// partition columns, in order.
    public static func partitionProblem(_ partitions: [RedshiftExternalPartitionSpec], keys: [String]) -> String? {
        if keys.isEmpty { return "The table isn’t partitioned." }
        if partitions.isEmpty { return "Add a partition." }
        var seen: Set<[String]> = []
        for partition in partitions {
            guard partition.values.map(\.column) == keys else { return "Give a value for each partition column: \(keys.joined(separator: ", "))." }
            if let problem = locationProblem(partition.location) { return problem }
            if !seen.insert(partition.values.map(\.value)).inserted { return "Partition \(partition.displayName) is given twice." }
        }
        return nil
    }

    /// ALTER TABLE … ADD PARTITION for each partition, at most 100 to a statement, skipping any the table has
    /// (`IF NOT EXISTS`).
    public static func addPartitions(_ partitions: [RedshiftExternalPartitionSpec], to table: RelationalObjectRef, ifNotExists: Bool = true,
                                     dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let name = RedshiftSharingNames.qualified(table, dialect: dialect)
        let statements = stride(from: 0, to: partitions.count, by: maxPartitionsPerStatement).map { start in
            let chunk = partitions[start..<min(start + maxPartitionsPerStatement, partitions.count)]
            return "ALTER TABLE " + name + " ADD" + (ifNotExists ? " IF NOT EXISTS" : "") + "\n"
                + chunk.map { "  " + partitionClause($0.values, dialect: dialect) + " LOCATION " + RedshiftLiterals.string($0.location.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .joined(separator: "\n")
        }
        var notes = partitions.count == 1
            ? ["Adds partition \(partitions[0].displayName) to \(table.displayName), reading the files at \(partitions[0].location.trimmingCharacters(in: .whitespacesAndNewlines))."]
            : ["Adds \(partitions.count) partitions to \(table.displayName)" + (statements.count > 1 ? ", \(maxPartitionsPerStatement) to a statement, the most an AWS Glue Data Catalog table takes at once." : ".")]
        if ifNotExists { notes.append("A partition the table has already is left as it is.") }
        notes.append(alone)
        return RedshiftSharingChange(statements: statements, runsAlone: true, notes: notes)
    }

    /// ALTER TABLE … DROP PARTITION, one for each partition. Only the catalog's entry goes; the files stay in Amazon S3.
    public static func dropPartitions(_ partitions: [RedshiftExternalPartitionSpec], from table: RelationalObjectRef,
                                      dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let name = RedshiftSharingNames.qualified(table, dialect: dialect)
        let statements = partitions.map { "ALTER TABLE " + name + " DROP " + partitionClause($0.values, dialect: dialect) }
        let which = partitions.count == 1 ? "partition \(partitions[0].displayName)" : "\(partitions.count) partitions"
        return RedshiftSharingChange(statements: statements, runsAlone: true,
                                     notes: ["Drops \(which) from \(table.displayName). Queries stop reading \(partitions.count == 1 ? "its" : "their") files, which stay in Amazon S3.", alone],
                                     isDestructive: true)
    }

    /// ALTER TABLE … PARTITION (…) SET LOCATION: the partition reads the files at `location` from now on.
    public static func setPartitionLocation(_ partition: RedshiftExternalPartitionSpec, to location: String, of table: RelationalObjectRef,
                                            dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let place = location.trimmingCharacters(in: .whitespacesAndNewlines)
        return RedshiftSharingChange(statements: ["ALTER TABLE " + RedshiftSharingNames.qualified(table, dialect: dialect) + " "
                                         + partitionClause(partition.values, dialect: dialect) + " SET LOCATION " + RedshiftLiterals.string(place)],
                                     runsAlone: true, notes: ["Partition \(partition.displayName) of \(table.displayName) reads the files at \(place) from now on.", alone])
    }

    /// ALTER TABLE … SET LOCATION: the table reads the files at `location` from now on.
    public static func setLocation(_ location: String, of table: RelationalObjectRef, dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let place = location.trimmingCharacters(in: .whitespacesAndNewlines)
        return RedshiftSharingChange(statements: ["ALTER TABLE " + RedshiftSharingNames.qualified(table, dialect: dialect) + " SET LOCATION " + RedshiftLiterals.string(place)],
                                     runsAlone: true, notes: ["\(table.displayName) reads the files at \(place) from now on. Its partitions keep their own locations.", alone])
    }

    /// ALTER TABLE … SET TABLE PROPERTIES.
    public static func setProperties(_ properties: [RedshiftExternalProperty], of table: RelationalObjectRef,
                                     dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        let written = properties.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
        return RedshiftSharingChange(statements: ["ALTER TABLE " + RedshiftSharingNames.qualified(table, dialect: dialect) + " SET TABLE PROPERTIES (" + propertyList(written) + ")"],
                                     runsAlone: true, notes: ["Sets \(written.map { $0.key.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")) on \(table.displayName).", alone])
    }

    /// Why SET TABLE PROPERTIES can't be sent as given, in a sentence; nil when it can. `current` is the table's properties
    /// now. A row with neither name nor value is left out. Names are case-sensitive, so one written like a documented
    /// property in another case is caught: Redshift would keep it as a property of its own, which nothing reads.
    public static func propertiesProblem(_ properties: [RedshiftExternalProperty], current: [String: String]) -> String? {
        let named = { (property: RedshiftExternalProperty) in property.key.trimmingCharacters(in: .whitespaces) }
        if properties.contains(where: { named($0).isEmpty && !$0.value.isEmpty }) { return "Name each property." }
        let written = properties.filter { !named($0).isEmpty }
        if written.isEmpty { return "Add a property to set." }
        var seen: Set<String> = []
        for property in written {
            let key = named(property)
            if !seen.insert(key).inserted { return "Property ‘\(key)’ is given twice." }
            if let hint = propertyHints.first(where: { $0.key != key && $0.key.caseInsensitiveCompare(key) == .orderedSame }) {
                return "Property names are case-sensitive: write ‘\(hint.key)’."
            }
        }
        guard written.allSatisfy({ current[named($0)] == $0.value }) else { return nil }
        return written.count == 1 ? "‘\(named(written[0]))’ has that value already." : "Each property has that value already."
    }

    /// Why SET FILE FORMAT can't be sent as chosen, in a sentence; nil when it can. `current` is how the table reads its
    /// files now.
    public static func fileFormatProblem(_ format: RedshiftExternalFileFormat, current: RedshiftExternalFileFormat) -> String? {
        guard RedshiftExternalFileFormat.settable.contains(format) else {
            let titles = RedshiftExternalFileFormat.settable.map(\.title)
            return "Redshift changes a table’s file format only to " + titles.dropLast().joined(separator: ", ") + " or " + (titles.last ?? "") + "."
        }
        return format == current ? "It reads its files as \(format.title) already." : nil
    }

    /// ALTER TABLE … SET FILE FORMAT: the table reads its files as `format` from now on; nil for a format it can't be set to.
    public static func setFileFormat(_ format: RedshiftExternalFileFormat, of table: RelationalObjectRef,
                                     dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange? {
        guard RedshiftExternalFileFormat.settable.contains(format) else { return nil }
        return RedshiftSharingChange(statements: ["ALTER TABLE " + RedshiftSharingNames.qualified(table, dialect: dialect) + " SET FILE FORMAT " + format.sql],
                                     runsAlone: true, notes: ["\(table.displayName) reads its files as \(format.title) from now on. The files aren’t changed.", alone])
    }

    /// DROP TABLE for external tables: their catalog entries go, and their files stay in Amazon S3.
    public static func drop(_ tables: [RelationalObjectRef], dialect: RedshiftDialect = RedshiftDialect()) -> RedshiftSharingChange {
        RedshiftSharingChange(statements: tables.map { "DROP TABLE " + RedshiftSharingNames.qualified($0, dialect: dialect) }, runsAlone: true,
                              notes: [(tables.count == 1 ? "Drops external table \(tables[0].displayName)" : "Drops external tables " + tables.map(\.displayName).joined(separator: ", "))
                                      + " from \(tables.count == 1 ? "its" : "their") catalog. The files stay in Amazon S3.", alone],
                              isDestructive: true)
    }

    private static let alone = "Each statement runs on its own: Redshift doesn’t change external tables inside a transaction."

    // MARK: Reading

    /// The external tables in an external schema.
    public static func listSQL(schema: String) -> String {
        "SELECT * FROM svv_external_tables WHERE schemaname = " + RedshiftLiterals.string(schema) + " ORDER BY tablename"
    }

    /// An external table's columns, partition columns included.
    public static func columnsSQL(of table: RelationalObjectRef) -> String {
        "SELECT * FROM svv_external_columns WHERE schemaname = " + RedshiftLiterals.string(table.schema)
            + " AND tablename = " + RedshiftLiterals.string(table.name) + " ORDER BY columnnum"
    }

    /// An external table's partitions.
    public static func partitionsSQL(of table: RelationalObjectRef) -> String {
        "SELECT * FROM svv_external_partitions WHERE schemaname = " + RedshiftLiterals.string(table.schema)
            + " AND tablename = " + RedshiftLiterals.string(table.name)
    }

    /// SHOW EXTERNAL TABLE … PARTITION: the table's definition, then an ALTER TABLE … ADD PARTITION for each partition with
    /// its whole location (dg/r_SHOW_EXTERNAL_TABLE.html).
    public static func showPartitionsSQL(of table: RelationalObjectRef, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        "SHOW EXTERNAL TABLE " + RedshiftSharingNames.qualified(table, dialect: dialect) + " PARTITION"
    }

    /// SVV_EXTERNAL_TABLES's rows, in name order; rows of another database's schema of the same name are left out.
    public static func tables(from result: RelationalResult, database: String = "") -> [RedshiftExternalTableInfo] {
        RedshiftSharingRow.rows(of: result).compactMap { row -> RedshiftExternalTableInfo? in
            let name = row.text("tablename"), rowDatabase = row.text("redshift_database_name")
            guard !name.isEmpty else { return nil }
            if !database.isEmpty, !rowDatabase.isEmpty, rowDatabase.caseInsensitiveCompare(database) != .orderedSame { return nil }
            return RedshiftExternalTableInfo(database: rowDatabase.isEmpty ? database : rowDatabase, schema: row.text("schemaname"), name: name,
                                             type: row.text("tabletype"), location: row.text("location"), inputFormat: row.text("input_format"),
                                             outputFormat: row.text("output_format"), serializationLibrary: row.text("serialization_lib"),
                                             serdeParameters: RedshiftSharingJSON.object(row.text("serde_parameters")), isCompressed: row.flag("compressed"),
                                             parameters: RedshiftSharingJSON.object(row.text("parameters")))
        }.sorted { RedshiftSharingNames.precedes($0.name, $1.name) }
    }

    /// SVV_EXTERNAL_COLUMNS's rows, in the table's order; rows of another database's table of the same name are left out.
    public static func columns(from result: RelationalResult, database: String = "") -> [RedshiftExternalColumnInfo] {
        RedshiftSharingRow.rows(of: result).compactMap { row -> RedshiftExternalColumnInfo? in
            let name = row.text("columnname"), rowDatabase = row.text("redshift_database_name")
            guard !name.isEmpty else { return nil }
            if !database.isEmpty, !rowDatabase.isEmpty, rowDatabase.caseInsensitiveCompare(database) != .orderedSame { return nil }
            let nullable: Bool? = switch row.text("is_nullable").lowercased() {
            case "true": true
            case "false": false
            default: nil
            }
            return RedshiftExternalColumnInfo(name: name, type: row.text("external_type"), position: row.int("columnnum") ?? 0,
                                              partitionKey: row.int("part_key") ?? 0, isNullable: nullable)
        }.sorted { $0.position < $1.position }
    }

    /// The partition columns among a table's columns, in their partition order.
    public static func partitionKeys(of columns: [RedshiftExternalColumnInfo]) -> [String] {
        columns.filter(\.isPartitionKey).sorted { $0.partitionKey < $1.partitionKey }.map(\.name)
    }

    /// SVV_EXTERNAL_PARTITIONS's rows, in order of their values. `values` comes as a JSON list (`["2008-01","101"]`).
    public static func partitions(from result: RelationalResult) -> [RedshiftExternalPartitionInfo] {
        RedshiftSharingRow.rows(of: result).map { row in
            let text = row.text("values")
            return RedshiftExternalPartitionInfo(values: RedshiftSharingJSON.list(text) ?? [text], location: row.text("location"),
                                                 inputFormat: row.text("input_format"), outputFormat: row.text("output_format"),
                                                 serializationLibrary: row.text("serialization_lib"), isCompressed: row.flag("compressed"),
                                                 parameters: RedshiftSharingJSON.object(row.text("parameters")))
        }.sorted { lhs, rhs in lhs.values.lexicographicallyPrecedes(rhs.values, by: RedshiftSharingNames.precedes) }
    }

    /// SHOW EXTERNAL TABLE's text: its rows' first column, joined, without the double quotes it may be wrapped in.
    public static func definitionText(from result: RelationalResult) -> String {
        var text = result.rows.compactMap { $0.first ?? nil }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2, text.dropFirst().uppercased().hasPrefix("CREATE") {
            text = String(text.dropFirst().dropLast())
        }
        return text
    }

    /// The partitions SHOW EXTERNAL TABLE … PARTITION lists, with their whole locations: each
    /// `ALTER TABLE … ADD IF NOT EXISTS PARTITION (k='v', …) LOCATION '…';`.
    public static func partitions(inDefinition text: String) -> [RedshiftExternalPartitionSpec] {
        var scanner = RedshiftExternalDefinitionScanner(text)
        var partitions: [RedshiftExternalPartitionSpec] = []
        while let word = scanner.nextWord() {
            guard word.uppercased() == "PARTITION", scanner.skip("("), let values = scanner.partitionValues(),
                  scanner.nextWord()?.uppercased() == "LOCATION", let location = scanner.literal() else { continue }
            partitions.append(RedshiftExternalPartitionSpec(values: values, location: location))
        }
        return partitions
    }
}

/// Reads SHOW EXTERNAL TABLE's text a word at a time, past its literals and quoted names, for the partitions in it.
private struct RedshiftExternalDefinitionScanner {
    private let scalars: [Unicode.Scalar]
    private var index = 0

    init(_ text: String) {
        scalars = Array(text.unicodeScalars)
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "_" || scalar == "$" || scalar.value > 0x7F
    }

    private mutating func skipSpaces() {
        while index < scalars.count, scalars[index].properties.isWhitespace { index += 1 }
    }

    /// The next bare word, skipping literals, quoted names and punctuation before it; nil at the end.
    mutating func nextWord() -> String? {
        while index < scalars.count {
            let scalar = scalars[index]
            if Self.isWordScalar(scalar) {
                var word = String.UnicodeScalarView()
                while index < scalars.count, Self.isWordScalar(scalars[index]) {
                    word.append(scalars[index])
                    index += 1
                }
                return String(word)
            }
            if scalar == "'" {
                _ = literal()
            } else if scalar == "\"" {
                _ = quotedName()
            } else {
                index += 1
            }
        }
        return nil
    }

    /// Skips spaces, then `character` if it's next.
    mutating func skip(_ character: Unicode.Scalar) -> Bool {
        skipSpaces()
        guard index < scalars.count, scalars[index] == character else { return false }
        index += 1
        return true
    }

    /// A `'…'` literal's text, its doubled quotes and backslash escapes read; nil when no literal is next.
    mutating func literal() -> String? {
        skipSpaces()
        guard index < scalars.count, scalars[index] == "'" else { return nil }
        index += 1
        var text = String.UnicodeScalarView()
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            if scalar == "\\", index < scalars.count {
                let escaped = scalars[index]
                index += 1
                switch escaped {
                case "n": text.append("\n")
                case "t": text.append("\t")
                case "r": text.append("\r")
                default: text.append(escaped)
                }
            } else if scalar == "'" {
                guard index < scalars.count, scalars[index] == "'" else { return String(text) }
                text.append("'")
                index += 1
            } else {
                text.append(scalar)
            }
        }
        return String(text)
    }

    /// A `"…"` name's text, its doubled quotes read.
    private mutating func quotedName() -> String {
        index += 1
        var text = String.UnicodeScalarView()
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            if scalar == "\"" {
                guard index < scalars.count, scalars[index] == "\"" else { break }
                index += 1
            }
            text.append(scalar)
        }
        return String(text)
    }

    /// A name, bare or quoted.
    private mutating func name() -> String? {
        skipSpaces()
        guard index < scalars.count else { return nil }
        if scalars[index] == "\"" { return quotedName() }
        guard Self.isWordScalar(scalars[index]) else { return nil }
        return nextWord()
    }

    /// `k='v', k2='v2')`, after PARTITION's opening parenthesis; nil when it isn't that.
    mutating func partitionValues() -> [RedshiftExternalPartitionValue]? {
        var values: [RedshiftExternalPartitionValue] = []
        repeat {
            guard let column = name(), skip("=") else { return nil }
            skipSpaces()
            let value: String
            if index < scalars.count, scalars[index] == "'" {
                guard let text = literal() else { return nil }
                value = text
            } else {
                var bare = String.UnicodeScalarView()
                while index < scalars.count, Self.isWordScalar(scalars[index]) || "-.+:".unicodeScalars.contains(scalars[index]) {
                    bare.append(scalars[index])
                    index += 1
                }
                guard !bare.isEmpty else { return nil }
                value = String(bare)
            }
            values.append(RedshiftExternalPartitionValue(column: column, value: value))
        } while skip(",")
        return skip(")") ? values : nil
    }
}
