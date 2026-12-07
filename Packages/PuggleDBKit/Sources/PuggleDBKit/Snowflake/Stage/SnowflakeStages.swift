import Foundation

/// A named stage as SHOW STAGES lists it.
public struct SnowflakeStageInfo: Hashable, Sendable {
    public var ref: RelationalObjectRef
    /// Its files are in cloud storage at `url` (an external stage), rather than kept by Snowflake (an internal one).
    public var isExternal: Bool
    /// It lasts as long as the session that made it.
    public var isTemporary: Bool
    /// An external stage's URL (`s3://bucket/path/`); "" for an internal one.
    public var url: String
    /// Where an external stage's files are, as SHOW STAGES says: its `cloud` ("AWS", "AZURE", "GCP") and `region`.
    public var cloud: String
    public var region: String
    /// The storage integration an external stage reaches its files through; "" when it has none.
    public var storageIntegration: String
    /// It keeps credentials of its own (an external stage without an integration).
    public var hasCredentials: Bool
    /// It has a directory table, listing its files for queries.
    public var hasDirectoryTable: Bool
    public var owner: String
    public var comment: String
    public var createdOn: String

    public init(ref: RelationalObjectRef, isExternal: Bool = false, isTemporary: Bool = false, url: String = "", cloud: String = "", region: String = "",
                storageIntegration: String = "", hasCredentials: Bool = false, hasDirectoryTable: Bool = false, owner: String = "", comment: String = "",
                createdOn: String = "") {
        self.ref = ref
        self.isExternal = isExternal
        self.isTemporary = isTemporary
        self.url = url
        self.cloud = cloud
        self.region = region
        self.storageIntegration = storageIntegration
        self.hasCredentials = hasCredentials
        self.hasDirectoryTable = hasDirectoryTable
        self.owner = owner
        self.comment = comment
        self.createdOn = createdOn
    }

    /// A stage from a SHOW STAGES row, in the schema given when the row doesn't say.
    init(_ row: SnowflakeShowRow, database: String, schema: String) {
        let type = (row["type"] ?? "").uppercased()
        self.init(ref: RelationalObjectRef(database: row.text("database_name") ?? database, schema: row.text("schema_name") ?? schema, name: row.name),
                  isExternal: type.contains("EXTERNAL") || row.text("url") != nil, isTemporary: type.contains("TEMPORARY"), url: row.text("url") ?? "",
                  cloud: row.text("cloud") ?? "", region: row.text("region") ?? "", storageIntegration: row.text("storage_integration") ?? "",
                  hasCredentials: row.flag("has_credentials"), hasDirectoryTable: row.flag("directory_enabled"), owner: row.text("owner") ?? "",
                  comment: row.text("comment") ?? "", createdOn: row.text("created_on") ?? "")
    }

    /// A stage from the values an explorer row keeps (SHOW STAGES' columns, by name).
    public init(explorerValues values: [String: String], ref: RelationalObjectRef) {
        self.init(SnowflakeShowRow(values), database: ref.database, schema: ref.schema)
        self.ref = ref
    }

    /// "Internal", "External", "Temporary internal".
    public var kindName: String {
        (isTemporary ? "Temporary " : "") + (isTemporary ? (isExternal ? "external" : "internal") : (isExternal ? "External" : "Internal"))
    }
}

/// One of DESCRIBE STAGE's or DESCRIBE FILE FORMAT's properties.
public struct SnowflakeStageProperty: Hashable, Sendable, Identifiable {
    /// What it belongs to, as DESCRIBE STAGE groups them: STAGE_FILE_FORMAT, STAGE_COPY_OPTIONS, STAGE_LOCATION,
    /// STAGE_INTEGRATION, STAGE_CREDENTIALS, DIRECTORY…; "" for a file format's.
    public var group: String
    /// Its name: FIELD_DELIMITER, ON_ERROR, URL.
    public var name: String
    /// Its type as Snowflake says: String, Integer, Boolean, List.
    public var type: String
    /// Its value and its default, as DESCRIBE writes them (`,`, `\n`, `[\\N]`, `true`).
    public var value: String
    public var defaultValue: String

    public init(group: String = "", name: String, type: String = "String", value: String, defaultValue: String = "") {
        self.group = group
        self.name = name
        self.type = type
        self.value = value
        self.defaultValue = defaultValue
    }

    public var id: String { group + "." + name }

    /// Its value is its default.
    public var isDefault: Bool { value == defaultValue }

    /// A group's name in words: "File format", "Copy options", "Location", "Directory table".
    public static func groupTitle(_ group: String) -> String {
        switch group.uppercased() {
        case "STAGE_FILE_FORMAT": "File format"
        case "STAGE_COPY_OPTIONS": "Copy options"
        case "STAGE_LOCATION": "Location"
        case "STAGE_INTEGRATION": "Storage integration"
        case "STAGE_CREDENTIALS": "Credentials"
        case "STAGE_ENCRYPTION": "Encryption"
        case "DIRECTORY": "Directory table"
        case "PRIVILEGES": "Privileges"
        case "": "Properties"
        default: group.replacingOccurrences(of: "STAGE_", with: "").replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// A list value's items (`[a, b]` is a and b; `[]` none); a plain value is its one item.
    public var listItems: [String] {
        SnowflakeStageProperty.items(value)
    }

    static func items(_ value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return trimmed.isEmpty ? [] : [trimmed] }
        let inner = trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return [] }
        return inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// Reading named stages: SHOW STAGES and DESCRIBE STAGE, which need no warehouse.
public enum SnowflakeStages {
    /// The stages in a schema, by name.
    public static func stages(inDatabase database: String, schema: String, session: any RelationalSession) async throws -> [SnowflakeStageInfo] {
        let rows = try await SnowflakeShowCommands.rows("SHOW STAGES IN " + SnowflakeShowCommands.schemaScope(database, schema), in: session, database: database)
        return rows.map { SnowflakeStageInfo($0, database: database, schema: schema) }.sorted { $0.ref.name < $1.ref.name }
    }

    /// One stage as SHOW STAGES lists it; nil when it isn't there (or the role can't see it).
    public static func info(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> SnowflakeStageInfo? {
        let rows = try await SnowflakeShowCommands.rows("SHOW STAGES " + SnowflakeShowCommands.like(ref.name) + " IN "
            + SnowflakeShowCommands.schemaScope(ref.database, ref.schema), in: session, database: ref.database)
        return rows.first { SnowflakeNames.same($0.name, ref.name) }.map { SnowflakeStageInfo($0, database: ref.database, schema: ref.schema) }
    }

    /// `DESCRIBE STAGE DB.S.NAME`.
    public static func describeSQL(_ ref: RelationalObjectRef) -> String {
        "DESCRIBE STAGE " + SnowflakeNames.qualified(ref)
    }

    /// Every property DESCRIBE STAGE gives, in its order: the file format's options, the copy options, the location,
    /// the integration and credentials (their secrets never shown), the directory table's settings.
    public static func describe(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> [SnowflakeStageProperty] {
        properties(try await SnowflakeShowCommands.rows(describeSQL(ref), in: session, database: ref.database))
    }

    /// DESCRIBE's rows as properties: `parent_property`, `property`, `property_type`, `property_value` and
    /// `property_default`.
    static func properties(_ rows: [SnowflakeShowRow]) -> [SnowflakeStageProperty] {
        rows.compactMap { row in
            guard let name = row["property"], !name.isEmpty else { return nil }
            return SnowflakeStageProperty(group: row["parent_property"] ?? "", name: name, type: row["property_type"] ?? "String",
                                          value: row["property_value"] ?? "", defaultValue: row["property_default"] ?? "")
        }
    }

    /// DESCRIBE's rows as properties, from a result's columns and rows.
    public static func properties(columns: [String], rows: [RelationalRow]) -> [SnowflakeStageProperty] {
        let columns = columns.map { $0.lowercased() }
        return properties(rows.map { SnowflakeShowRow(columns: columns, row: $0) })
    }
}

extension SnowflakeShowCommands {
    /// A command's rows, on one of the session's connections.
    static func rows(_ sql: String, in session: any RelationalSession, database: String) async throws -> [SnowflakeShowRow] {
        let result = try await session.query(sql, in: database)
        let columns = result.columns.map { $0.name.lowercased() }
        return result.rows.map { SnowflakeShowRow(columns: columns, row: $0) }
    }
}
