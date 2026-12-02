import Foundation

/// What a script target is, in MySQL’s terms: the kinds `RelationalDefinitionTarget` names, with `.other`’s words
/// (`MySQLExplorerKind`) read.
enum MySQLScriptSubject: Hashable, Sendable {
    case table(RelationalObjectRef)
    case view(RelationalObjectRef)
    case procedure(database: String, name: String)
    case function(database: String, name: String)
    case trigger(database: String, name: String, table: RelationalObjectRef?)
    case event(database: String, name: String)
    case index(RelationalObjectRef, String)
    case constraint(RelationalObjectRef, String)
    case database(String)
    case account(String, isRole: Bool)

    /// The subject a target names; nil for what MySQL doesn’t have (schemas) or PuggleDB can’t script.
    init?(_ target: RelationalDefinitionTarget, defaultDatabase: String) {
        switch target {
        case .object(let ref, let kind):
            switch kind {
            case .table, .partitionedTable: self = .table(ref)
            case .view, .materializedView: self = .view(ref)
            default: return nil
            }
        case .routine(let routine):
            self = routine.kind == .procedure ? .procedure(database: routine.database, name: routine.name)
                : .function(database: routine.database, name: routine.name)
        case .trigger(let table, let name):
            self = .trigger(database: table.database, name: name, table: table)
        case .index(let table, let name):
            self = .index(table, name)
        case .schema:
            return nil
        case .other(let word, let database, _, let name, let parent):
            let place = database ?? parent?.database ?? defaultDatabase
            switch MySQLExplorerKind(rawValue: word) {
            case .table?: self = .table(RelationalObjectRef(database: place, schema: "", name: name))
            case .view?: self = .view(RelationalObjectRef(database: place, schema: "", name: name))
            case .storedProcedure?: self = .procedure(database: place, name: name)
            case .function?: self = .function(database: place, name: name)
            case .trigger?: self = .trigger(database: place, name: name, table: parent)
            case .event?: self = .event(database: place, name: name)
            case .database?: self = .database(name)
            case .user?: self = .account(name, isRole: false)
            case .role?: self = .account(name, isRole: true)
            case .index?:
                guard let parent else { return nil }
                self = .index(parent, name)
            case .foreignKey?, .checkConstraint?:
                guard let parent else { return nil }
                self = .constraint(parent, name)
            default:
                return nil
            }
        }
    }

    /// The database it’s in; nil for databases and accounts, which are the server’s.
    var database: String? {
        switch self {
        case .table(let ref), .view(let ref), .index(let ref, _), .constraint(let ref, _): ref.database
        case .procedure(let database, _), .function(let database, _), .trigger(let database, _, _), .event(let database, _): database
        case .database, .account: nil
        }
    }

    /// Its name, for progress and notes: "orders", "orders.idx_customer".
    var displayName: String {
        switch self {
        case .table(let ref), .view(let ref): ref.name
        case .procedure(_, let name), .function(_, let name), .trigger(_, let name, _), .event(_, let name), .database(let name): name
        case .index(let ref, let name), .constraint(let ref, let name): ref.name + "." + name
        case .account(let name, _): name
        }
    }

    /// The target that names it, for `RelationalDefinitionTarget`-based reads.
    var target: RelationalDefinitionTarget {
        switch self {
        case .table(let ref): .object(ref, .table)
        case .view(let ref): .object(ref, .view)
        case .procedure(let database, let name):
            .routine(RelationalRoutine(database: database, schema: "", name: name, routineID: "PROCEDURE", kind: .procedure))
        case .function(let database, let name):
            .routine(RelationalRoutine(database: database, schema: "", name: name, routineID: "FUNCTION", kind: .function))
        case .trigger(let database, let name, let table): .trigger(table ?? RelationalObjectRef(database: database, schema: "", name: ""), name)
        case .event(let database, let name): .other(kind: MySQLExplorerKind.event.rawValue, database: database, schema: nil, name: name, parent: nil)
        case .index(let ref, let name): .index(ref, name)
        case .constraint(let ref, let name):
            .other(kind: MySQLExplorerKind.foreignKey.rawValue, database: ref.database, schema: nil, name: name, parent: ref)
        case .database(let name): .other(kind: MySQLExplorerKind.database.rawValue, database: name, schema: nil, name: name, parent: nil)
        case .account(let name, let isRole):
            .other(kind: (isRole ? MySQLExplorerKind.role : .user).rawValue, database: nil, schema: nil, name: name, parent: nil)
        }
    }

    /// Whether its body is compound code that runs with the `sql_mode` it was made under.
    var keepsSQLMode: Bool {
        switch self {
        case .procedure, .function, .trigger, .event: true
        default: false
        }
    }
}

/// Script As: one kind of script for one target, read from the server as it is now. Scripts name objects without their
/// database, as `SHOW CREATE` does, so they run in the database they’re run in (`includeUse` puts `USE` first).
enum MySQLScriptingBuilder {
    typealias Text = MySQLCatalogText

    /// The kinds of script a target offers, in menu order.
    static func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        guard let subject = MySQLScriptSubject(target, defaultDatabase: "") else { return [] }
        switch subject {
        case .table: return [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete]
        case .view: return [.create, .alter, .createOrAlter, .drop, .dropAndCreate, .select]
        case .procedure: return [.create, .drop, .dropAndCreate, .execute]
        case .function: return [.create, .drop, .dropAndCreate, .select]
        case .event: return [.create, .alter, .drop, .dropAndCreate]
        case .trigger, .index, .constraint, .account: return [.create, .drop, .dropAndCreate]
        case .database: return [.create, .drop]
        }
    }

    /// One kind of script for one target. Kinds that don’t apply (ALTER for a table) throw a sentence.
    static func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions, server: MySQLServerInfo?,
                       session: any RelationalSession) async throws -> String {
        guard let subject = MySQLScriptSubject(target, defaultDatabase: session.defaultDatabase) else {
            throw MySQLCatalogError("PuggleDB can’t script this on MySQL.")
        }
        guard scriptKinds(for: target).contains(kind) else {
            throw MySQLCatalogError("A \(kind.displayName) script doesn’t apply to “\(subject.displayName)”.")
        }
        let reader = MySQLCatalogReader(server: server)
        var parts: [String] = []
        if options.includeUse, let database = subject.database { parts.append("USE \(Text.quote(database));") }
        switch kind {
        case .create:
            parts += try await createScripts(subject, options: options, server: server, reader: reader, session: session)
        case .drop:
            parts.append(dropScript(subject, ifExists: options.checkExistence, server: server))
        case .dropAndCreate:
            parts.append(dropScript(subject, ifExists: true, server: server))
            var createOptions = options
            createOptions.checkExistence = false
            parts += try await createScripts(subject, options: createOptions, server: server, reader: reader, session: session)
        case .alter, .createOrAlter:
            let statement = try await reader.createStatement(for: subject.target, session: session)
            let text = options.includeOwner ? statement.text : statement.withoutDefiner
            let edited = MySQLCreateStatement(text: text)
            parts.append(MySQLCreateStatement.scripted(kind == .alter ? edited.asAlter : edited.orReplace))
        case .select:
            parts.append(try await selectScript(subject, server: server, reader: reader, session: session))
        case .insert, .update, .delete:
            guard case .table(let ref) = subject else { throw MySQLCatalogError("Only tables take \(kind.displayName) scripts.") }
            let columns = try await reader.columnsWithFacts(of: ref, session: session)
            parts.append(dmlScript(kind, table: ref, columns: columns))
        case .execute:
            guard case .procedure(let database, let name) = subject else { throw MySQLCatalogError("Only procedures can be called.") }
            let routine = RelationalRoutine(database: database, schema: "", name: name, routineID: "PROCEDURE", kind: .procedure)
            parts.append(callScript(try await reader.routineInfo(routine, session: session)))
        }
        return parts.joined(separator: "\n\n") + "\n"
    }

    // MARK: CREATE and DROP

    /// The CREATE statements for a subject, each ready for a script (DELIMITER around compound bodies), with a table’s
    /// triggers after it when the options ask.
    static func createScripts(_ subject: MySQLScriptSubject, options: RelationalScriptOptions, server: MySQLServerInfo?, reader: MySQLCatalogReader,
                              session: any RelationalSession) async throws -> [String] {
        if case .account(let name, _) = subject {
            var statements = try await reader.accountStatements(name, session: session)
            if options.checkExistence, let first = statements.first { statements[0] = MySQLScriptingAccounts.ifNotExists(first) }
            return [statements.map { $0 + ";" }.joined(separator: "\n")]
        }
        let statement = try await reader.createStatement(for: subject.target, session: session)
        var scripts = [createText(statement, subject: subject, options: options, server: server)]
        if case .table(let ref) = subject, options.includeTriggers {
            for trigger in try await reader.triggers(in: ref.database, table: ref.name, session: session) {
                let triggerSubject = MySQLScriptSubject.trigger(database: ref.database, name: trigger.name, table: ref)
                let triggerStatement = try await reader.createStatement(for: triggerSubject.target, session: session)
                scripts.append(createText(triggerStatement, subject: triggerSubject, options: options, server: server))
            }
        }
        return scripts
    }

    /// A CREATE statement as the options want it: its DEFINER kept only with `includeOwner`, IF NOT EXISTS (or OR
    /// REPLACE for a view) with `checkExistence`, a table’s secondary indexes left out without `includeIndexes`, and
    /// DELIMITER lines around a compound body.
    static func createText(_ statement: MySQLCreateStatement, subject: MySQLScriptSubject, options: RelationalScriptOptions,
                           server: MySQLServerInfo?) -> String {
        var text = options.includeOwner ? statement.text : statement.withoutDefiner
        if case .table = subject, !options.includeIndexes, var parts = MySQLCreateStatement(text: text).tableParts {
            parts.definitions.removeAll(where: MySQLCreateStatement.isSecondaryIndex)
            text = MySQLCreateStatement.table(parts)
        }
        if options.checkExistence {
            let edited = MySQLCreateStatement(text: text)
            if case .view = subject {
                text = edited.orReplace
            } else if let guarded = edited.ifNotExists(server: server) {
                text = guarded
            }
        }
        return MySQLCreateStatement.scripted(text)
    }

    /// The DROP statement for a subject, with IF EXISTS where MySQL takes it (not for indexes and constraints). Like
    /// `SHOW CREATE`’s statements, it names the object without its database, so a script runs in the database it’s run
    /// in.
    static func dropScript(_ subject: MySQLScriptSubject, ifExists: Bool, server: MySQLServerInfo?) -> String {
        let guardWords = ifExists ? "IF EXISTS " : ""
        switch subject {
        case .table(let ref): return "DROP TABLE \(guardWords)\(Text.quote(ref.name));"
        case .view(let ref): return "DROP VIEW \(guardWords)\(Text.quote(ref.name));"
        case .procedure(_, let name): return "DROP PROCEDURE \(guardWords)\(Text.quote(name));"
        case .function(_, let name): return "DROP FUNCTION \(guardWords)\(Text.quote(name));"
        case .trigger(_, let name, _): return "DROP TRIGGER \(guardWords)\(Text.quote(name));"
        case .event(_, let name): return "DROP EVENT \(guardWords)\(Text.quote(name));"
        case .database(let name): return "DROP DATABASE \(guardWords)\(Text.quote(name));"
        case .account(let name, let isRole): return (isRole ? "DROP ROLE " : "DROP USER ") + guardWords + name + ";"
        case .index(let ref, let name):
            return name == "PRIMARY" ? "ALTER TABLE \(Text.quote(ref.name)) DROP PRIMARY KEY;" : "DROP INDEX \(Text.quote(name)) ON \(Text.quote(ref.name));"
        case .constraint(let ref, let name):
            return "ALTER TABLE \(Text.quote(ref.name)) " + MySQLDDLStatements.dropConstraintClause(name, kind: nil, server: server) + ";"
        }
    }

    // MARK: SELECT, INSERT, UPDATE, DELETE and CALL

    /// SELECT of a table’s or view’s columns (the invisible ones left out, as `SELECT *` does), or of a function’s value
    /// with a template parameter for each argument.
    static func selectScript(_ subject: MySQLScriptSubject, server: MySQLServerInfo?, reader: MySQLCatalogReader,
                             session: any RelationalSession) async throws -> String {
        switch subject {
        case .table(let ref), .view(let ref):
            let columns = try await reader.columnsWithFacts(of: ref, session: session).filter { !$0.facts.isInvisible }
            let list = columns.isEmpty ? " *" : "\n  " + columns.map { Text.quote($0.column.name) }.joined(separator: ",\n  ")
            return "SELECT\(list)\nFROM \(Text.quote(ref.name));"
        case .function(let database, let name):
            let routine = RelationalRoutine(database: database, schema: "", name: name, routineID: "FUNCTION", kind: .function)
            let info = try await reader.routineInfo(routine, session: session)
            let arguments = info.parameters.map { templateParameter($0.name ?? "value", type: $0.type) }.joined(separator: ", ")
            return "SELECT \(Text.quote(name))(\(arguments));"
        default:
            throw MySQLCatalogError("Only tables, views and functions take SELECT scripts.")
        }
    }

    /// INSERT, UPDATE or DELETE templates: the columns an INSERT writes (not generated or AUTO_INCREMENT ones), each
    /// value a `<name, type,>` parameter for Specify Values, and a `<Search Conditions,,>` WHERE.
    static func dmlScript(_ kind: RelationalScriptKind, table: RelationalObjectRef, columns: [(column: RelationalColumnInfo, facts: MySQLColumnFacts)]) -> String {
        let writable = columns.filter { $0.facts.generation == nil && !$0.facts.isAutoIncrement }
        let name = Text.quote(table.name)
        switch kind {
        case .insert:
            guard !writable.isEmpty else { return "INSERT INTO \(name) () VALUES ();" }
            let names = writable.map { Text.quote($0.column.name) }
            let values = writable.map { templateParameter($0.column.name, type: $0.column.type.name) }
            return "INSERT INTO \(name) (\n  " + names.joined(separator: ",\n  ") + "\n)\nVALUES (\n  " + values.joined(separator: ",\n  ") + "\n);"
        case .update:
            let assignments = writable.map { Text.quote($0.column.name) + " = " + templateParameter($0.column.name, type: $0.column.type.name) }
            return "UPDATE \(name)\nSET\n  " + assignments.joined(separator: ",\n  ") + "\nWHERE " + searchConditions + ";"
        default:
            return "DELETE FROM \(name)\nWHERE " + searchConditions + ";"
        }
    }

    static let searchConditions = templateParameter("Search Conditions", type: "")

    /// A procedure’s CALL: IN arguments as template parameters, OUT and INOUT ones through user variables (an INOUT
    /// one set first), and a SELECT of the outputs afterwards.
    static func callScript(_ info: MySQLRoutineInfo) -> String {
        var lines: [String] = []
        var arguments: [String] = []
        var outputs: [String] = []
        for parameter in info.parameters {
            let name = parameter.name ?? "p\(parameter.position)"
            let variable = "@" + variableName(name)
            switch parameter.mode {
            case "OUT"?:
                arguments.append(variable)
                outputs.append(variable + " AS " + Text.quote(name))
            case "INOUT"?:
                lines.append("SET \(variable) = " + templateParameter(name, type: parameter.type) + ";")
                arguments.append(variable)
                outputs.append(variable + " AS " + Text.quote(name))
            default:
                arguments.append(templateParameter(name, type: parameter.type))
            }
        }
        lines.append("CALL \(Text.quote(info.routine.name))(" + arguments.joined(separator: ", ") + ");")
        if !outputs.isEmpty { lines.append("SELECT " + outputs.joined(separator: ", ") + ";") }
        return lines.joined(separator: "\n")
    }

    /// A user variable’s name for a parameter: letters, digits, underscores and dollar signs kept, anything else an
    /// underscore.
    static func variableName(_ name: String) -> String {
        String(name.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" ? $0 : "_" })
    }

    /// `<name, type, default>`, the template parameter Specify Values fills in (commas and `>` in the name made spaces,
    /// a type’s size dropped when it holds a comma).
    static func templateParameter(_ name: String, type: String, defaultValue: String = "") -> String {
        let cleanName = name.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: ">", with: " ")
        let cleanType = type.contains(",") ? String(type.prefix { $0 != "(" }) : type
        return "<\(cleanName), \(cleanType.replacingOccurrences(of: ">", with: " ")),\(defaultValue.isEmpty ? "" : " " + defaultValue)>"
    }
}

/// Account statements in scripts: password hashes left out, IF NOT EXISTS.
enum MySQLScriptingAccounts {
    /// The plugins whose `AS '…'` is a password’s hash (an IAM user’s `AWSAuthenticationPlugin AS 'RDS'` isn’t one).
    static let passwordPlugins: Set<String> = ["mysql_native_password", "caching_sha2_password", "sha256_password"]

    /// `SHOW CREATE USER`’s statement with a password’s hash replaced by a template parameter for Specify Values:
    /// `IDENTIFIED WITH 'caching_sha2_password' BY '<password, text,>'`.
    static func withoutPasswordHash(_ statement: String) -> String {
        guard let identified = statement.range(of: "IDENTIFIED WITH ", options: .caseInsensitive) else { return statement }
        var index = identified.upperBound
        guard index < statement.endIndex, statement[index] == "'" || statement[index] == "`" else { return statement }
        let pluginEnd = MySQLCreateStatement.skipQuoted(statement, from: index)
        let plugin = statement[statement.index(after: index)..<statement.index(before: pluginEnd)].lowercased()
        guard passwordPlugins.contains(plugin) else { return statement }
        index = pluginEnd
        let rest = statement[index...]
        guard rest.uppercased().hasPrefix(" AS ") else { return statement }
        var valueStart = statement.index(index, offsetBy: 4)
        while valueStart < statement.endIndex, statement[valueStart].isWhitespace { valueStart = statement.index(after: valueStart) }
        guard valueStart < statement.endIndex else { return statement }
        let valueEnd: String.Index
        if statement[valueStart] == "'" {
            valueEnd = MySQLCreateStatement.skipQuoted(statement, from: valueStart)
        } else {
            valueEnd = statement[valueStart...].firstIndex(where: \.isWhitespace) ?? statement.endIndex
        }
        return String(statement[..<index]) + " BY '<password, text,>'" + String(statement[valueEnd...])
    }

    /// `CREATE USER IF NOT EXISTS …` (or `CREATE ROLE IF NOT EXISTS …`).
    static func ifNotExists(_ statement: String) -> String {
        for words in ["CREATE USER ", "CREATE ROLE "] where statement.uppercased().hasPrefix(words) && !statement.uppercased().hasPrefix(words + "IF NOT EXISTS") {
            return statement.prefix(words.count) + "IF NOT EXISTS " + statement.dropFirst(words.count)
        }
        return statement
    }
}
