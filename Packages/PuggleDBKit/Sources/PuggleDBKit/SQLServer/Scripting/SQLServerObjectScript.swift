import Foundation

// MARK: Batches

/// The `ANSI_NULLS` and `QUOTED_IDENTIFIER` a table or module is created under: the server keeps them with it, and a
/// module re-created under other settings behaves differently.
struct SQLServerScriptSettings: Hashable, Sendable {
    var ansiNulls: Bool
    var quotedIdentifier: Bool

    /// Both on: what PuggleDB’s consoles and SQL Server’s own tools run with.
    static let standard = SQLServerScriptSettings(ansiNulls: true, quotedIdentifier: true)

    /// The SET statements that move from `current` (nil when unknown) to these settings.
    func statements(from current: SQLServerScriptSettings?) -> String {
        var lines: [String] = []
        if current?.ansiNulls != ansiNulls { lines.append("SET ANSI_NULLS \(ansiNulls ? "ON" : "OFF");") }
        if current?.quotedIdentifier != quotedIdentifier { lines.append("SET QUOTED_IDENTIFIER \(quotedIdentifier ? "ON" : "OFF");") }
        return lines.joined(separator: "\n")
    }
}

/// One batch of a script, and the settings it must run under (nil when they don’t matter).
struct SQLServerScriptBatch: Hashable, Sendable {
    var sql: String
    var settings: SQLServerScriptSettings?

    init(_ sql: String, settings: SQLServerScriptSettings? = nil) {
        self.sql = sql
        self.settings = settings
    }
}

/// Puts batches in a script, adding SET statements only where a batch needs settings other than those in force, and
/// putting the standard settings back at the end.
struct SQLServerScriptAssembler {
    private(set) var batches: [String] = []
    private(set) var current: SQLServerScriptSettings?

    /// A script that starts with the settings unknown (Script As), or already set (`current`).
    init(current: SQLServerScriptSettings? = nil) {
        self.current = current
    }

    mutating func add(_ batch: SQLServerScriptBatch) {
        if let needed = batch.settings, needed != current {
            batches.append(needed.statements(from: current))
            current = needed
        }
        batches.append(batch.sql)
    }

    mutating func add(_ batches: [SQLServerScriptBatch]) {
        batches.forEach { add($0) }
    }

    /// A batch that needs no settings.
    mutating func add(_ sql: String) {
        batches.append(sql)
    }

    mutating func add(_ sqls: [String]) {
        batches.append(contentsOf: sqls)
    }

    /// The batches so far, handed over and forgotten (the settings in force are kept), for a script written a piece at
    /// a time.
    mutating func takeBatches() -> [String] {
        defer { batches.removeAll() }
        return batches
    }

    /// The batches, with the standard settings put back when a batch changed them.
    mutating func finish() -> [String] {
        if let current, current != .standard {
            batches.append(SQLServerScriptSettings.standard.statements(from: current))
            self.current = .standard
        }
        return batches
    }
}

// MARK: One object’s script

/// One object’s script, in the parts Generate Scripts places apart: creates first, then rows, then indexes, checks and
/// foreign keys, then triggers (so loading rows doesn’t fire them), then extended properties and permissions.
struct SQLServerObjectScript: Sendable {
    /// What makes the object: CREATE TABLE with its keys and defaults and its clustered index, a module’s text…
    var create: [SQLServerScriptBatch] = []
    /// Role memberships, which wait until every principal exists.
    var memberships: [String] = []
    /// Nonclustered, XML, spatial and columnstore indexes, and statistics.
    var indexes: [String] = []
    /// Checks and foreign keys (and edge constraints).
    var constraints: [String] = []
    /// Triggers, each in batches of its own.
    var triggers: [SQLServerScriptBatch] = []
    /// Owner, extended properties and permissions.
    var properties: [String] = []
    var permissions: [String] = []

    /// Every part in the order one object’s own script has them.
    var batches: [SQLServerScriptBatch] {
        create + memberships.map { SQLServerScriptBatch($0) } + indexes.map { SQLServerScriptBatch($0) } + constraints.map { SQLServerScriptBatch($0) }
            + triggers + properties.map { SQLServerScriptBatch($0) } + permissions.map { SQLServerScriptBatch($0) }
    }
}

// MARK: Shared statements

/// Statements every kind of object’s script uses: existence checks, extended properties, permissions and owners.
enum SQLServerScriptStatements {
    /// A statement indented under a guard: `IF …` then the statement, each of its lines indented.
    static func guarded(_ condition: String, _ statement: String) -> String {
        let indented = statement.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n")
        return "IF \(condition)\n" + indented
    }

    /// A statement in `IF … BEGIN … END`, for statements of several lines.
    static func guardedBlock(_ condition: String, _ statement: String) -> String {
        let indented = statement.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "    " + $0 }.joined(separator: "\n")
        return "IF \(condition)\nBEGIN\n" + indented + "\nEND;"
    }

    /// `OBJECT_ID(N'[s].[n]', N'U') IS NULL`: the object of that type isn’t there.
    static func objectMissing(_ name: SQLServerQualifiedName, type: String) -> String {
        "OBJECT_ID(\(SQLServerScriptText.literal(name.sql)), \(SQLServerScriptText.literal(type))) IS NULL"
    }

    /// `OBJECT_ID(N'[s].[n]', N'U') IS NOT NULL`.
    static func objectExists(_ name: SQLServerQualifiedName, type: String) -> String {
        "OBJECT_ID(\(SQLServerScriptText.literal(name.sql)), \(SQLServerScriptText.literal(type))) IS NOT NULL"
    }

    /// `DROP <keyword> [IF EXISTS] <name>;`: IF EXISTS when the script must run again and the target has it, else a
    /// guard written out, else the plain DROP.
    static func drop(_ keyword: String, _ name: String, checkExistence: Bool, target: SQLServerScriptTarget, exists: String) -> String {
        guard checkExistence else { return "DROP \(keyword) \(name);" }
        if target.hasDropIfExists { return "DROP \(keyword) IF EXISTS \(name);" }
        return guarded(exists, "DROP \(keyword) \(name);")
    }

    // MARK: Extended properties

    /// Where an extended property sits: up to three levels, each a type and a name.
    struct PropertyLevels: Hashable, Sendable {
        var levels: [(type: String, name: String)]

        static func == (lhs: PropertyLevels, rhs: PropertyLevels) -> Bool {
            lhs.levels.map(\.type) == rhs.levels.map(\.type) && lhs.levels.map(\.name) == rhs.levels.map(\.name)
        }

        func hash(into hasher: inout Hasher) {
            for level in levels {
                hasher.combine(level.type)
                hasher.combine(level.name)
            }
        }

        init(_ levels: [(type: String, name: String)]) {
            self.levels = levels
        }

        /// The levels of an object in a schema: SCHEMA, then TABLE, VIEW, PROCEDURE… and optionally a part of it.
        static func object(schema: String, type: String, name: String, part: (type: String, name: String)? = nil) -> PropertyLevels {
            PropertyLevels([("SCHEMA", schema), (type, name)] + (part.map { [$0] } ?? []))
        }

        /// The levels as a batch writes them: each type a literal, or the variable it names when it starts with `@`
        /// (one the batch declares); each name a literal, or one of `variables` when a procedure’s argument couldn’t
        /// take its literal.
        func written(_ variables: inout TSQLVariables) -> Written {
            Written(levels: levels.map { (Self.type($0.type), variables.text($0.name)) })
        }

        private static func type(_ type: String) -> String {
            type.hasPrefix("@") ? type : SQLServerScriptText.literal(type)
        }

        /// Levels written out, ready for the procedures’ arguments and the listing function’s.
        struct Written {
            var levels: [(type: String, name: String)]

            /// `@level0type = N'SCHEMA', @level0name = N'dbo', …`.
            var arguments: String {
                levels.enumerated().map { index, level in "@level\(index)type = \(level.type), @level\(index)name = \(level.name)" }.joined(separator: ", ")
            }

            /// The arguments `sys.fn_listextendedproperty` takes after the property’s name: three type and name pairs,
            /// NULL where there’s no level.
            var listArguments: String {
                (0..<3).map { index in index < levels.count ? levels[index].type + ", " + levels[index].name : "NULL, NULL" }.joined(separator: ", ")
            }
        }
    }

    /// `EXEC sys.sp_addextendedproperty …`; a script that must run again updates the property when it’s there. Text a
    /// procedure’s argument can’t take as a literal goes in variables declared first.
    static func addProperty(_ name: String, value: String?, levels: PropertyLevels, checkExistence: Bool) -> String {
        var variables = SQLServerScriptText.variables()
        let property = variables.text(name)
        let valueArgument = value.map { variables.text($0) } ?? "NULL"
        let written = levels.written(&variables)
        let arguments = "@name = \(property), @value = \(valueArgument)" + (levels.levels.isEmpty ? "" : ", " + written.arguments)
        let add = "EXEC sys.sp_addextendedproperty \(arguments);"
        guard checkExistence else { return variables.statement(add) }
        let exists = "NOT EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(\(property), \(written.listArguments)))"
        return variables.statement("IF \(exists)\n    \(add)\nELSE\n    EXEC sys.sp_updateextendedproperty \(arguments);")
    }

    /// Sets a property to `value`, adding or updating it as needed; an empty value drops it when it’s there. For
    /// statements that run whatever is there already (the structure tab’s comments). Text a procedure’s argument can’t
    /// take as a literal goes in variables declared first.
    static func setProperty(_ name: String, value: String, levels: PropertyLevels) -> String {
        var variables = SQLServerScriptText.variables()
        let property = variables.text(name)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let valueArgument = trimmed.isEmpty ? "" : ", @value = " + variables.text(trimmed)
        let written = levels.written(&variables)
        let levelArguments = levels.levels.isEmpty ? "" : ", " + written.arguments
        let exists = "EXISTS (SELECT 1 FROM sys.fn_listextendedproperty(\(property), \(written.listArguments)))"
        if trimmed.isEmpty {
            return variables.statement("IF \(exists)\n    EXEC sys.sp_dropextendedproperty @name = \(property)\(levelArguments);")
        }
        let arguments = "@name = \(property)\(valueArgument)\(levelArguments)"
        return variables.statement("IF \(exists)\n    EXEC sys.sp_updateextendedproperty \(arguments);\nELSE\n    EXEC sys.sp_addextendedproperty \(arguments);")
    }

    // MARK: Permissions and owners

    /// `GRANT SELECT ON [s].[t] ([c]) TO [user] WITH GRANT OPTION;`, or `DENY …`. `state` is G, W or D.
    static func permission(state: String, permission: String, on securable: String?, column: String? = nil, grantee: String) -> String {
        let verb = state == "D" ? "DENY" : "GRANT"
        let on = securable.map { " ON " + $0 } ?? ""
        let columnList = column.map { " (" + SQLServerScriptText.quote($0) + ")" } ?? ""
        let option = state == "W" ? " WITH GRANT OPTION" : ""
        return "\(verb) \(permission)\(on)\(columnList) TO \(SQLServerScriptText.quote(grantee))\(option);"
    }

    /// `ALTER AUTHORIZATION ON <class>::<name> TO [owner];`.
    static func owner(_ securable: String, owner: String) -> String {
        "ALTER AUTHORIZATION ON \(securable) TO \(SQLServerScriptText.quote(owner));"
    }

    /// Permissions read with the object-permission query (`state`, `permission_name`, `column_name`, `grantee`).
    static func permissions(_ rows: [SQLServerScriptRow], on securable: String?) -> [String] {
        rows.compactMap { row in
            guard let grantee = row.optional("grantee") else { return nil }
            return permission(state: row.text("state"), permission: row.text("permission_name"), on: securable, column: row.optional("column_name"),
                              grantee: grantee)
        }
    }
}
