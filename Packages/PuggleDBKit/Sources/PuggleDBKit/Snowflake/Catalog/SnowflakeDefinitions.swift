import Foundation

/// Objects' definitions as SQL: GET_DDL for what Snowflake writes out (tables, views, sequences, functions,
/// procedures, streams, tasks, pipes, file formats, alerts, warehouses), with the objects' whole names; statements built
/// from SHOW for the rest (databases, schemas, stages, roles, users, a hybrid table's index). Each ends with `;` and a
/// newline.
enum SnowflakeDefinitions {
    /// GET_DDL's word for each kind of `.other` target it writes out.
    static let ddlTypes: [String: String] = [
        "stream": "STREAM", "task": "TASK", "pipe": "PIPE", "file format": "FILE_FORMAT", "alert": "ALERT", "warehouse": "WAREHOUSE", "tag": "TAG",
        "dynamic table": "DYNAMIC_TABLE", "event table": "EVENT_TABLE", "iceberg table": "ICEBERG_TABLE", "hybrid table": "TABLE",
        "external table": "TABLE", "table": "TABLE", "view": "VIEW", "materialized view": "VIEW", "sequence": "SEQUENCE",
    ]

    static func definition(of target: RelationalDefinitionTarget, on connection: any RelationalConnection) async throws -> String {
        switch target {
        case .object(let ref, let kind):
            let name = SnowflakeNames.qualified(ref)
            switch kind {
            case .view, .materializedView: return try await getDDL("VIEW", name, on: connection)
            case .sequence: return try await getDDL("SEQUENCE", name, on: connection)
            default:
                do {
                    return try await getDDL("TABLE", name, on: connection)
                } catch let error as RelationalStatementError {
                    // A dynamic or event table has a GET_DDL word of its own.
                    let found = try await SnowflakeCatalogReader.lookUp(ref, on: connection)
                    switch SnowflakeCatalogRows.tableKind(found.table, object: found.object) {
                    case .dynamic: return try await getDDL("DYNAMIC_TABLE", name, on: connection)
                    case .event: return try await getDDL("EVENT_TABLE", name, on: connection)
                    default: throw error
                    }
                }
            }
        case .routine(let routine):
            return try await getDDL(routine.kind == .procedure ? "PROCEDURE" : "FUNCTION", SnowflakeDDL.routineName(routine), on: connection)
        case .schema(let database, let name):
            return try await schema(name, in: database, on: connection)
        case .index(let table, let name):
            return try await index(name, on: table, on: connection)
        case .trigger:
            throw SnowflakeCatalogError.unsupported(target)
        case .other(let kind, let database, let schema, let name, _):
            switch kind.lowercased() {
            case "database": return try await self.database(name, on: connection)
            case "stage": return try await stage(name, database: database ?? "", schema: schema ?? "", on: connection)
            case "role": return try await role(name, on: connection)
            case "user": return try await user(name, on: connection)
            default:
                guard let type = ddlTypes[kind.lowercased()] else { throw SnowflakeCatalogError.unsupported(target) }
                return try await getDDL(type, SnowflakeDDL.otherName(database: database, schema: schema, name: name), on: connection)
            }
        }
    }

    /// `GET_DDL(type, name, TRUE)`: the statement with the object's whole name.
    static func getDDL(_ type: String, _ name: String, on connection: any RelationalConnection) async throws -> String {
        let result = try await connection.query("SELECT GET_DDL(" + SnowflakeNames.literal(type) + ", " + SnowflakeNames.literal(name) + ", TRUE)")
        guard let text = result.rows.first?.first ?? nil else { throw DatabaseError.invalidReply(InvalidReplyError(field: "GET_DDL")) }
        return statement(text)
    }

    /// Text as one statement: trimmed, ending with `;` and a newline.
    static func statement(_ text: String) -> String {
        var sql = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sql.hasSuffix(";") { sql += ";" }
        return sql + "\n"
    }

    /// The one row of a SHOW … LIKE whose name is `name`, or Snowflake's own words for why there's none.
    private static func one(_ command: String, _ name: String, in scope: String = "", on connection: any RelationalConnection) async throws -> SnowflakeShowRow {
        let rows = try await SnowflakeShowCommands.rows(command + " " + SnowflakeShowCommands.like(name) + scope, on: connection)
        guard let row = rows.first(where: { SnowflakeNames.same($0.name, name) }) else { throw SnowflakeCatalogError.missing(name) }
        return row
    }

    // MARK: Built from SHOW

    /// `CREATE DATABASE`, or for a shared one `CREATE DATABASE … FROM SHARE`.
    static func database(_ name: String, on connection: any RelationalConnection) async throws -> String {
        let row = try await one("SHOW DATABASES", name, on: connection)
        if SnowflakeCatalogRows.isSharedDatabase(row), let origin = row.text("origin") {
            return statement("CREATE DATABASE " + SnowflakeNames.quoted(name) + " FROM SHARE " + origin)
        }
        let transient = (row["options"] ?? "").uppercased().contains("TRANSIENT") ? "TRANSIENT " : ""
        return statement("CREATE " + transient + "DATABASE " + SnowflakeNames.quoted(name) + retention(row) + comment(row))
    }

    /// `CREATE SCHEMA`, transient or with managed access as it is.
    static func schema(_ name: String, in database: String, on connection: any RelationalConnection) async throws -> String {
        let row = try await one("SHOW SCHEMAS", name, in: " IN " + SnowflakeShowCommands.databaseScope(database), on: connection)
        let options = (row["options"] ?? "").uppercased()
        let managed = options.contains("MANAGED ACCESS") ? " WITH MANAGED ACCESS" : ""
        return statement("CREATE " + (options.contains("TRANSIENT") ? "TRANSIENT " : "") + "SCHEMA " + SnowflakeNames.qualified([database, name]) + managed
            + retention(row) + comment(row))
    }

    /// `CREATE STAGE` with what SHOW STAGES lists: its URL, storage integration, directory table and comment. Credentials,
    /// encryption and file format options aren't listed, so they aren't written.
    static func stage(_ name: String, database: String, schema: String, on connection: any RelationalConnection) async throws -> String {
        let row = try await one("SHOW STAGES", name, in: " IN " + SnowflakeShowCommands.schemaScope(database, schema), on: connection)
        var sql = "CREATE " + ((row["type"] ?? "").uppercased().contains("TEMPORARY") ? "TEMPORARY " : "") + "STAGE "
            + SnowflakeNames.qualified([database, schema, name])
        if let url = row.text("url") { sql += "\n  URL = " + SnowflakeNames.literal(url) }
        if let integration = row.text("storage_integration") { sql += "\n  STORAGE_INTEGRATION = " + SnowflakeNames.quoted(integration) }
        if row.flag("directory_enabled") { sql += "\n  DIRECTORY = (ENABLE = TRUE)" }
        if let text = row.text("comment") { sql += "\n  COMMENT = " + SnowflakeNames.literal(text) }
        return "-- Snowflake doesn’t list a stage’s credentials, encryption or file format options, so they aren’t here.\n" + statement(sql)
    }

    static func role(_ name: String, on connection: any RelationalConnection) async throws -> String {
        let row = try await one("SHOW ROLES", name, on: connection)
        return statement("CREATE ROLE " + SnowflakeNames.quoted(name) + comment(row))
    }

    /// `CREATE USER` with the user's names, defaults, type and state; never a password or key.
    static func user(_ name: String, on connection: any RelationalConnection) async throws -> String {
        let row = try await one("SHOW USERS", name, on: connection)
        var sql = "CREATE USER " + SnowflakeNames.quoted(name)
        for (column, property) in [("login_name", "LOGIN_NAME"), ("display_name", "DISPLAY_NAME"), ("first_name", "FIRST_NAME"), ("last_name", "LAST_NAME"),
                                   ("email", "EMAIL")] {
            if let value = row.text(column) { sql += "\n  " + property + " = " + SnowflakeNames.literal(value) }
        }
        if let warehouse = row.text("default_warehouse") { sql += "\n  DEFAULT_WAREHOUSE = " + SnowflakeNames.quoted(warehouse) }
        if let namespace = row.text("default_namespace") { sql += "\n  DEFAULT_NAMESPACE = " + SnowflakeNames.literal(namespace) }
        if let role = row.text("default_role") { sql += "\n  DEFAULT_ROLE = " + SnowflakeNames.quoted(role) }
        if let type = row.text("type"), type.uppercased() != "PERSON", type.uppercased() != "NULL" { sql += "\n  TYPE = " + type.uppercased() }
        if row.flag("disabled") { sql += "\n  DISABLED = TRUE" }
        if let text = row.text("comment") { sql += "\n  COMMENT = " + SnowflakeNames.literal(text) }
        return statement(sql)
    }

    /// A hybrid table's index: `CREATE INDEX name ON table (keys) [INCLUDE (…)]`.
    static func index(_ name: String, on table: RelationalObjectRef, on connection: any RelationalConnection) async throws -> String {
        let rows = try await SnowflakeShowCommands.rows("SHOW INDEXES IN TABLE " + SnowflakeNames.qualified(table), on: connection)
        guard let index = SnowflakeCatalogRows.indexes(rows).first(where: { SnowflakeNames.same($0.name, name) }) else { throw SnowflakeCatalogError.missing(name) }
        var sql = "CREATE INDEX " + SnowflakeNames.quoted(name) + " ON " + SnowflakeNames.qualified(table) + " ("
            + index.keys.map { SnowflakeNames.quoted($0.column) }.joined(separator: ", ") + ")"
        if !index.includedColumns.isEmpty { sql += " INCLUDE (" + index.includedColumns.map(SnowflakeNames.quoted).joined(separator: ", ") + ")" }
        return statement(sql)
    }

    private static func retention(_ row: SnowflakeShowRow) -> String {
        guard let days = row.text("retention_time"), days != "1", Int(days) != nil else { return "" }
        return " DATA_RETENTION_TIME_IN_DAYS = " + days
    }

    private static func comment(_ row: SnowflakeShowRow) -> String {
        row.text("comment").map { " COMMENT = " + SnowflakeNames.literal($0) } ?? ""
    }

    // MARK: Rewriting

    /// The words between CREATE and an object's name.
    private static let objectWords: Set<String> = [
        "transient", "temporary", "temp", "local", "global", "volatile", "secure", "recursive", "materialized", "dynamic", "external", "iceberg", "hybrid",
        "event", "table", "view", "function", "procedure", "aggregate", "file", "format", "stream", "task", "pipe", "sequence", "alert", "stage", "schema",
        "database", "warehouse", "role", "user", "tag", "index",
    ]

    /// A definition as a CREATE that never replaces what's there: `create or replace` becomes `create`, and with
    /// `ifNotExists` the statement runs only when the object isn't there (`CREATE TABLE IF NOT EXISTS …`). A comment
    /// before the statement is kept.
    static func creating(_ sql: String, ifNotExists: Bool) -> String {
        let source = SnowflakeSource(sql)
        let tokens = source.codeTokens
        guard let start = tokens.firstIndex(where: { $0.kind == .word }), source.isWord(tokens[start], "create") else { return sql }
        var units = source.units
        var index = start + 1
        var removal: NSRange?
        if index + 1 < tokens.count, source.isWord(tokens[index], "or"), source.isWord(tokens[index + 1], "replace") {
            removal = NSRange(location: tokens[start].end, length: tokens[index + 1].end - tokens[start].end)
            index += 2
        }
        var insertion: Int?
        if ifNotExists {
            var last: Int?
            while index < tokens.count, let word = source.word(tokens[index]), objectWords.contains(word) {
                last = index
                index += 1
            }
            let already = index < tokens.count && source.isWord(tokens[index], "if")
            if let last, !already { insertion = tokens[last].end }
        }
        if let insertion { units.insert(contentsOf: Array(" IF NOT EXISTS".utf16), at: insertion) }
        if let removal { units.removeSubrange(removal.location..<(removal.location + removal.length)) }
        return String(decoding: units, as: UTF16.self)
    }
}

/// The objects SQL text names, for the order scripts make objects in and for dependencies.
enum SnowflakeReferences {
    /// Every dotted name in SQL (`DB.S.T`, `S.T`, `T`), each part as Snowflake resolves it, and every named stage
    /// (`@DB.S.STAGE/path`); keywords come along too, which match no object.
    static func names(in sql: String) -> [[String]] {
        let source = SnowflakeSource(sql)
        let tokens = source.codeTokens
        var names: [[String]] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if token.kind == .stage {
                let path = source.text(of: token).dropFirst().prefix { $0 != "/" }
                if !path.hasPrefix("~"), !path.hasPrefix("%") { names.append(dottedParts(String(path))) }
                index += 1
                continue
            }
            guard let first = source.name(token) else {
                index += 1
                continue
            }
            var parts = [first]
            var next = index + 1
            while next + 1 < tokens.count, source.isMark(tokens[next], "."), let part = source.name(tokens[next + 1]) {
                parts.append(part)
                next += 2
            }
            names.append(parts)
            index = next
        }
        return names
    }

    /// `A."b c".D` as its parts, each resolved.
    static func dottedParts(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if character == ".", !quoted {
                parts.append(SnowflakeNames.resolved(current))
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(SnowflakeNames.resolved(current))
        return parts.filter { !$0.isEmpty }
    }

    /// A name as SQL written in `database`.`schema` means it: a bare name is in that schema, a two-part one in that
    /// database. A longer name (a column's) is taken as its first three parts.
    static func resolve(_ parts: [String], database: String, schema: String) -> RelationalObjectRef? {
        switch parts.count {
        case 0: nil
        case 1: RelationalObjectRef(database: database, schema: schema, name: parts[0])
        case 2: RelationalObjectRef(database: database, schema: parts[0], name: parts[1])
        default: RelationalObjectRef(database: parts[0], schema: parts[1], name: parts[2])
        }
    }

    /// The objects SQL written in `database`.`schema` may name, each once.
    static func objects(in sql: String, database: String, schema: String) -> [RelationalObjectRef] {
        var seen: Set<RelationalObjectRef> = []
        return names(in: sql).compactMap { resolve($0, database: database, schema: schema) }.filter { seen.insert($0).inserted }
    }
}
