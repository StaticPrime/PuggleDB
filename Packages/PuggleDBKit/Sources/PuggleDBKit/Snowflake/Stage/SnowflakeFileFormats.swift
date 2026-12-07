import Foundation

/// A named file format as SHOW FILE FORMATS lists it.
public struct SnowflakeFileFormatInfo: Hashable, Sendable, Identifiable {
    public var ref: RelationalObjectRef
    /// Its TYPE as SHOW says ("CSV"); nil for one PuggleDB doesn't know (CUSTOM).
    public var type: SnowflakeFileFormatType?
    public var typeName: String
    public var owner: String
    public var comment: String
    public var createdOn: String

    public init(ref: RelationalObjectRef, typeName: String, owner: String = "", comment: String = "", createdOn: String = "") {
        self.ref = ref
        self.typeName = typeName
        type = SnowflakeFileFormatType(name: typeName)
        self.owner = owner
        self.comment = comment
        self.createdOn = createdOn
    }

    public var id: String { SnowflakeNames.qualified(ref) }

    init(_ row: SnowflakeShowRow, database: String, schema: String) {
        self.init(ref: RelationalObjectRef(database: row.text("database_name") ?? database, schema: row.text("schema_name") ?? schema, name: row.name),
                  typeName: row.text("type") ?? "", owner: row.text("owner") ?? "", comment: row.text("comment") ?? "", createdOn: row.text("created_on") ?? "")
    }
}

/// A file format to make or change: CREATE FILE FORMAT, and the ALTER FILE FORMAT statements that turn one into
/// another.
public struct SnowflakeFileFormatDraft: Hashable, Sendable {
    public var ref: RelationalObjectRef
    /// It lasts as long as the session that makes it.
    public var isTemporary = false
    public var settings: SnowflakeFileFormatSettings
    public var comment = ""

    public init(ref: RelationalObjectRef, settings: SnowflakeFileFormatSettings = SnowflakeFileFormatSettings(), comment: String = "",
                isTemporary: Bool = false) {
        self.ref = ref
        self.settings = settings
        self.comment = comment
        self.isTemporary = isTemporary
    }

    /// The format as DESCRIBE FILE FORMAT and SHOW FILE FORMATS give it.
    public init(ref: RelationalObjectRef, properties: [SnowflakeStageProperty], comment: String) {
        self.init(ref: ref, settings: SnowflakeFileFormatSettings(properties: properties), comment: comment)
    }

    /// Why it can't be made yet, in a sentence; nil when it can.
    public var problem: String? {
        if ref.name.trimmingCharacters(in: .whitespaces).isEmpty { return "Type a name for the file format." }
        return settings.problem
    }

    /// `CREATE FILE FORMAT DB.S.NAME TYPE = CSV …`, each option set to something other than its default on a line of
    /// its own.
    public var createSQL: String {
        var lines = ["CREATE " + (isTemporary ? "TEMPORARY " : "") + "FILE FORMAT " + SnowflakeNames.qualified(ref), "  TYPE = " + settings.type.rawValue]
        for option in settings.changedOptions {
            if let value = option.sql(settings.value(of: option)) { lines.append("  " + option.name + " = " + value) }
        }
        if !comment.isEmpty { lines.append("  COMMENT = " + SnowflakeNames.literal(comment)) }
        return lines.joined(separator: "\n")
    }

    /// The ALTER FILE FORMAT statements that make `original` this: the options changed (an option put back to its
    /// default is set to it), the comment, then the new name. A format's type can't be changed: nil when it would be.
    public func alterStatements(from original: SnowflakeFileFormatDraft) -> [String]? {
        guard settings.type == original.settings.type else { return nil }
        let name = SnowflakeNames.qualified(original.ref)
        var sets: [String] = []
        for option in settings.type.options {
            let new = settings.value(of: option), old = original.settings.value(of: option)
            guard !SnowflakeFileFormatSettings.same(new, old, kind: option.kind), let value = option.sql(new) else { continue }
            sets.append(option.name + " = " + value)
        }
        if comment != original.comment { sets.append("COMMENT = " + SnowflakeNames.literal(comment)) }
        var statements = sets.isEmpty ? [] : ["ALTER FILE FORMAT " + name + " SET " + sets.joined(separator: " ")]
        if ref.name != original.ref.name {
            statements.append("ALTER FILE FORMAT " + name + " RENAME TO " + SnowflakeNames.qualified(RelationalObjectRef(database: original.ref.database,
                                                                                                                       schema: original.ref.schema, name: ref.name)))
        }
        return statements
    }
}

/// Reading named file formats: SHOW FILE FORMATS and DESCRIBE FILE FORMAT, which need no warehouse.
public enum SnowflakeFileFormats {
    /// The file formats in a schema, by name.
    public static func formats(inDatabase database: String, schema: String, session: any RelationalSession) async throws -> [SnowflakeFileFormatInfo] {
        let rows = try await SnowflakeShowCommands.rows("SHOW FILE FORMATS IN " + SnowflakeShowCommands.schemaScope(database, schema), in: session,
                                                        database: database)
        return rows.map { SnowflakeFileFormatInfo($0, database: database, schema: schema) }.sorted { $0.ref.name < $1.ref.name }
    }

    /// One file format as SHOW FILE FORMATS lists it; nil when it isn't there.
    public static func info(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> SnowflakeFileFormatInfo? {
        let rows = try await SnowflakeShowCommands.rows("SHOW FILE FORMATS " + SnowflakeShowCommands.like(ref.name) + " IN "
            + SnowflakeShowCommands.schemaScope(ref.database, ref.schema), in: session, database: ref.database)
        return rows.first { SnowflakeNames.same($0.name, ref.name) }.map { SnowflakeFileFormatInfo($0, database: ref.database, schema: ref.schema) }
    }

    /// `DESCRIBE FILE FORMAT DB.S.NAME`.
    public static func describeSQL(_ ref: RelationalObjectRef) -> String {
        "DESCRIBE FILE FORMAT " + SnowflakeNames.qualified(ref)
    }

    /// Every property DESCRIBE FILE FORMAT gives: its TYPE and each option's value and default.
    public static func describe(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> [SnowflakeStageProperty] {
        SnowflakeStages.properties(try await SnowflakeShowCommands.rows(describeSQL(ref), in: session, database: ref.database))
    }

    /// The format as it is now, to change: DESCRIBE FILE FORMAT's options and SHOW's comment.
    public static func draft(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> SnowflakeFileFormatDraft {
        let properties = try await describe(ref, session: session)
        let info = try await info(ref, session: session)
        return SnowflakeFileFormatDraft(ref: ref, properties: properties, comment: info?.comment ?? "")
    }

    /// `DROP FILE FORMAT DB.S.NAME`.
    public static func dropSQL(_ ref: RelationalObjectRef) -> String {
        "DROP FILE FORMAT " + SnowflakeNames.qualified(ref)
    }
}
