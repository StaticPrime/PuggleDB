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

    /// One kind of script for one target. Kinds that don’t apply (ALTER for a table) throw a sentence. Definitions are
    /// read as Generate Scripts reads them (`MySQLScriptReading`: names in backticks, TIMESTAMPs in UTC), and each
    /// CREATE or ALTER comes after the settings it needs (`settingLines`), the session’s own put back at the end.
    static func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions, server: MySQLServerInfo?,
                       session: any RelationalSession) async throws -> String {
        guard let subject = MySQLScriptSubject(target, defaultDatabase: session.defaultDatabase) else {
            throw MySQLCatalogError("PuggleDB can’t script this on \(mySQLOrMariaDB(server)).")
        }
        guard scriptKinds(for: target).contains(kind) else {
            throw MySQLCatalogError("A \(kind.displayName) script doesn’t apply to “\(subject.displayName)”.")
        }
        let reading = MySQLScriptReading(session)
        do {
            let script = try await script(kind, for: subject, options: options, server: server, session: session, reading: reading)
            await reading.close()
            return script
        } catch {
            await reading.close()
            throw error
        }
    }

    private static func script(_ kind: RelationalScriptKind, for subject: MySQLScriptSubject, options: RelationalScriptOptions, server: MySQLServerInfo?,
                               session: any RelationalSession, reading: MySQLScriptReading) async throws -> String {
        let reader = MySQLCatalogReader(server: server)
        var parts: [String] = []
        var settings = MySQLScriptSettings()
        if options.includeUse, let database = subject.database { parts.append("USE \(Text.quote(database));") }
        switch kind {
        case .create:
            parts += try await createScripts(subject, options: options, server: server, reader: reader, session: session, reading: reading, settings: &settings)
        case .drop:
            parts.append(try await mariaDBColumnCheckDrop(subject, server: server, reader: reader, session: session)
                         ?? dropScript(subject, ifExists: options.checkExistence, server: server))
        case .dropAndCreate:
            parts.append(try await mariaDBColumnCheckDrop(subject, server: server, reader: reader, session: session) ?? dropScript(subject, ifExists: true, server: server))
            var createOptions = options
            createOptions.checkExistence = false
            if case .trigger(let database, let name, let table) = subject {
                let statement = try await placedTrigger(name, on: table, in: database, reader: reader, session: reading)
                parts.append((settingLines(for: statement, subject: subject, settings: &settings)
                              + [createText(statement, subject: subject, options: createOptions, server: server)]).joined(separator: "\n"))
            } else {
                parts += try await createScripts(subject, options: createOptions, server: server, reader: reader, session: session, reading: reading,
                                                 settings: &settings)
            }
        case .alter, .createOrAlter:
            let statement = try await reader.createStatement(for: subject.target, session: reading)
            let text = options.includeOwner ? statement.text : statement.withoutDefiner
            let edited = MySQLCreateStatement(text: text)
            parts.append((settingLines(for: statement, subject: subject, settings: &settings)
                          + [MySQLCreateStatement.scripted(kind == .alter ? edited.asAlter : edited.orReplace)]).joined(separator: "\n"))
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
        let restoring = [settings.restore(.sqlMode), settings.restore(.timeZone)].compactMap { $0 }
        if !restoring.isEmpty { parts.append(restoring.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// The statements that set what a definition needs, as Generate Scripts sets it: the `sql_mode` a routine, trigger
    /// or event was made with (its body runs in it), or the neutral one for a definition that another would read
    /// otherwise (a backslash in a literal); UTC for a TIMESTAMP default read in UTC, and an event’s own time zone (its
    /// schedule is in it). None for what `settings` has set already.
    static func settingLines(for statement: MySQLCreateStatement, subject: MySQLScriptSubject, settings: inout MySQLScriptSettings) -> [String] {
        var lines: [String] = []
        let mode = subject.keepsSQLMode ? statement.sqlMode : statement.dependsOnSQLMode ? MySQLScriptingGenerator.neutralMode : nil
        if let mode, let set = settings.set(.sqlMode, mode) { lines.append(set) }
        let zone = MySQLScriptingGenerator.isEvent(subject) ? statement.timeZone : statement.hasTimestampDefault ? MySQLScriptingGenerator.utc : nil
        if let zone, let set = settings.set(.timeZone, zone) { lines.append(set) }
        return lines
    }

    // MARK: CREATE and DROP

    /// The CREATE statements for a subject, each ready for a script (DELIMITER around compound bodies) after the
    /// settings it needs (`settingLines`), with a table’s triggers after it when the options ask. Definitions are read
    /// through `reading` (the session itself when it’s nil, without settings).
    static func createScripts(_ subject: MySQLScriptSubject, options: RelationalScriptOptions, server: MySQLServerInfo?, reader: MySQLCatalogReader,
                              session: any RelationalSession) async throws -> [String] {
        var settings = MySQLScriptSettings()
        return try await createScripts(subject, options: options, server: server, reader: reader, session: session, reading: nil, settings: &settings)
    }

    static func createScripts(_ subject: MySQLScriptSubject, options: RelationalScriptOptions, server: MySQLServerInfo?, reader: MySQLCatalogReader,
                              session: any RelationalSession, reading: MySQLScriptReading?, settings: inout MySQLScriptSettings) async throws -> [String] {
        if case .account(let name, _) = subject {
            var statements = try await reader.accountStatements(name, session: session)
            if options.checkExistence, let first = statements.first { statements[0] = MySQLScriptingAccounts.ifNotExists(first) }
            return [statements.map { $0 + ";" }.joined(separator: "\n")]
        }
        let source: any RelationalSession = reading ?? session
        func script(_ statement: MySQLCreateStatement, _ subject: MySQLScriptSubject, note: String? = nil, settings: inout MySQLScriptSettings) -> String {
            let lines = reading == nil ? [] : settingLines(for: statement, subject: subject, settings: &settings)
            return (lines + [note, createText(statement, subject: subject, options: options, server: server)].compactMap { $0 }).joined(separator: "\n")
        }
        let statement = try await reader.createStatement(for: subject.target, session: source)
        let note = await lostTextNote(statement, subject: subject, server: server, session: source)
        var scripts = [script(statement, subject, note: note, settings: &settings)]
        if case .table(let ref) = subject, options.includeTriggers {
            for trigger in try await reader.triggers(in: ref.database, table: ref.name, session: source) {
                let triggerSubject = MySQLScriptSubject.trigger(database: ref.database, name: trigger.name, table: ref)
                let triggerStatement = try await reader.createStatement(for: triggerSubject.target, session: source)
                scripts.append(script(triggerStatement, triggerSubject, settings: &settings))
            }
        }
        return scripts
    }

    /// The comment that goes above a CREATE when MySQL gave back the emoji in its statement as question marks, saying where:
    /// in a table’s, as its statement has them (`MySQLLostText.find`); in an index’s or check’s, as the reader wrote it
    /// (`MySQLCreateStatement.lostText`). Nil when it didn’t, or when that can’t be read.
    static func lostTextNote(_ statement: MySQLCreateStatement, subject: MySQLScriptSubject, server: MySQLServerInfo?,
                             session: any RelationalSession) async -> String? {
        var parts = statement.lostText
        if case .table(let table) = subject {
            parts = (try? await MySQLLostText.find(in: statement, table: table, server: server,
                                                   query: { try await session.query($0, in: table.database).mySQLCatalogRows })) ?? []
        }
        return MySQLLostText.note(parts, before: "running it", server: server)
    }

    /// A trigger’s statement with its place among the table’s triggers of its timing and event (FOLLOWS the one before it, or
    /// PRECEDES the one after it), which `SHOW CREATE TRIGGER` leaves out: made again without it, it would fire last.
    static func placedTrigger(_ name: String, on table: RelationalObjectRef?, in database: String, reader: MySQLCatalogReader,
                              session: any RelationalSession) async throws -> MySQLCreateStatement {
        var statement = try await reader.createStatement(for: .trigger(table ?? RelationalObjectRef(database: database, schema: "", name: ""), name), session: session)
        let triggers = try await reader.triggers(in: database, session: session)
        guard let trigger = triggers.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else { return statement }
        let beside = triggers.filter { $0.table.utf8.elementsEqual(trigger.table.utf8) && $0.timing == trigger.timing && $0.event == trigger.event }
            .sorted { $0.order < $1.order }
        guard beside.count > 1, let place = beside.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }),
              let text = MySQLStoredProgramText.trigger(statement.text, sqlMode: statement.sqlMode ?? trigger.sqlMode) else { return statement }
        let clause = place > 0 ? " FOLLOWS " + Text.quote(beside[place - 1].name) : " PRECEDES " + Text.quote(beside[1].name)
        statement.text = text.header + clause + " " + text.body
        return statement
    }

    /// A CREATE statement as the options want it: its DEFINER kept only with `includeOwner`, IF NOT EXISTS (or OR
    /// REPLACE for a view) with `checkExistence`, a table’s secondary indexes left out without `includeIndexes`, and
    /// DELIMITER lines around a compound body.
    static func createText(_ statement: MySQLCreateStatement, subject: MySQLScriptSubject, options: RelationalScriptOptions,
                           server: MySQLServerInfo?) -> String {
        var text = options.includeOwner ? statement.text : statement.withoutDefiner
        if case .table(let table) = subject, isMariaDBServer(server) { text = MariaDBDDL.sequencesUnqualified(in: text, database: table.database) }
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

    /// On MariaDB, the script that drops a CHECK it keeps in a column’s definition: the column written again without it.
    private static func mariaDBColumnCheckDrop(_ subject: MySQLScriptSubject, server: MySQLServerInfo?, reader: MySQLCatalogReader,
                                               session: any RelationalSession) async throws -> String? {
        guard isMariaDBServer(server), case .constraint(let table, let name) = subject else { return nil }
        let details = try await reader.mysqlDetails(of: table, session: session).details
        return MariaDBDDL.columnCheckDrop(name, details: details, server: server, unqualified: true)?.map { $0 + ";" }.joined(separator: "\n")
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
            let arguments = templateParameters(info.parameters.map { ($0.name ?? "value", $0.type) }).joined(separator: ", ")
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
        let names = writable.map { Text.quote($0.column.name) }
        let values = templateParameters(writable.map { ($0.column.name, $0.column.type.name) })
        switch kind {
        case .insert:
            guard !writable.isEmpty else { return "INSERT INTO \(name) () VALUES ();" }
            return "INSERT INTO \(name) (\n  " + names.joined(separator: ",\n  ") + "\n)\nVALUES (\n  " + values.joined(separator: ",\n  ") + "\n);"
        case .update:
            let assignments = zip(names, values).map { $0 + " = " + $1 }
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
        let names = info.parameters.map { $0.name ?? "p\($0.position)" }
        let templates = templateParameters(zip(names, info.parameters).map { ($0, $1.type) })
        for ((parameter, name), template) in zip(zip(info.parameters, names), templates) {
            let variable = "@" + variableName(name)
            switch parameter.mode {
            case "OUT"?:
                arguments.append(variable)
                outputs.append(variable + " AS " + Text.quote(name))
            case "INOUT"?:
                lines.append("SET \(variable) = " + template + ";")
                arguments.append(variable)
                outputs.append(variable + " AS " + Text.quote(name))
            default:
                arguments.append(template)
            }
        }
        lines.append("CALL \(Text.quote(info.routine.name))(" + arguments.joined(separator: ", ") + ");")
        if !outputs.isEmpty { lines.append("SELECT " + outputs.joined(separator: ", ") + ";") }
        return lines.joined(separator: "\n")
    }

    /// A user variable’s name for a parameter: ASCII letters, digits, underscores and dollar signs, and anything outside
    /// ASCII (which the server takes for letters), kept; anything else an underscore.
    static func variableName(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars { scalars.append(scalar == "$" || scalar.value >= 0x80 || isLabelScalar(scalar) ? scalar : "_") }
        return String(scalars)
    }

    /// `<name, type, default>`, the template parameter Specify Values fills in: its name with letters, digits, `_`, `-` and
    /// `.` only, which are all Specify Values looks for (anything else a space, so no quote, comment or semicolon of a name
    /// is a script’s), and its type without a size or labels that hold anything but digits.
    static func templateParameter(_ name: String, type: String, defaultValue: String = "") -> String {
        templateParameter(label: templateLabel(name), type: type, defaultValue: defaultValue)
    }

    /// The template parameters of several values, each with a name of its own.
    static func templateParameters(_ values: [(name: String, type: String)]) -> [String] {
        var used: Set<String> = []
        return values.map { value in
            let label = templateLabel(value.name)
            var unique = label
            var number = 2
            while !used.insert(unique.lowercased()).inserted {
                unique = label + " \(number)"
                number += 1
            }
            return templateParameter(label: unique, type: value.type)
        }
    }

    private static func templateParameter(label: String, type: String, defaultValue: String = "") -> String {
        var cleanType = type.unicodeScalars[...]
        if !cleanType.allSatisfy({ $0 == " " || $0 == "(" || $0 == ")" || isLabelScalar($0) }) { cleanType = cleanType.prefix { $0 != "(" && $0 != "," && $0 != ">" } }
        return "<\(label), \(String(cleanType)),\(defaultValue.isEmpty ? "" : " " + defaultValue)>"
    }

    /// A name as a template parameter’s.
    private static func templateLabel(_ name: String) -> String {
        var label = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            let isKept = scalar == "." || isLabelScalar(scalar) || isLetter(scalar) || (scalar == "-" && label.last != "-")
            label.append(isKept ? scalar : " ")
        }
        let cleaned = String(label).trimmingCharacters(in: .whitespaces)
        return cleaned.unicodeScalars.contains(where: isLetter) ? cleaned : ("value " + cleaned).trimmingCharacters(in: .whitespaces)
    }

    /// Whether a scalar is an ASCII letter or digit, or an underscore.
    private static func isLabelScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    /// Whether a scalar is a letter in any script, on its own (a mark joined to one isn’t).
    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }
}

/// Account statements in scripts: password hashes left out, IF NOT EXISTS.
enum MySQLScriptingAccounts {
    /// The plugins whose `AS '…'` is a password’s hash (an IAM user’s `AWSAuthenticationPlugin AS 'RDS'` isn’t one).
    static let passwordPlugins: Set<String> = ["mysql_native_password", "caching_sha2_password", "sha256_password"]

    /// `SHOW CREATE USER`’s statement with a password’s hash replaced by a template parameter for Specify Values:
    /// `IDENTIFIED WITH 'caching_sha2_password' BY '<password, text,>'`.
    static func withoutPasswordHash(_ statement: String) -> String {
        // Past the account, whose name may hold any words.
        guard let identified = MySQLCreateStatement.range(of: "IDENTIFIED WITH ", outsideQuotesIn: statement) else { return statement }
        let scalars = statement.unicodeScalars
        var index = identified.upperBound
        guard index < scalars.endIndex, scalars[index] == "'" || scalars[index] == "`" else { return statement }
        let pluginEnd = MySQLCreateStatement.skipQuoted(statement, from: index)
        guard passwordPlugins.contains(MySQLQuoting.unquoted(String(scalars[index..<pluginEnd])).lowercased()) else { return statement }
        index = pluginEnd
        guard String(scalars[index...]).uppercased().hasPrefix(" AS ") else { return statement }
        var valueStart = scalars.index(index, offsetBy: 4)
        while valueStart < scalars.endIndex, scalars[valueStart] == " " { valueStart = scalars.index(after: valueStart) }
        guard valueStart < scalars.endIndex else { return statement }
        let valueEnd = scalars[valueStart] == "'" ? MySQLCreateStatement.skipQuoted(statement, from: valueStart)
            : scalars[valueStart...].firstIndex(of: " ") ?? scalars.endIndex
        return String(scalars[..<index]) + " BY '<password, text,>'" + String(scalars[valueEnd...])
    }

    /// `CREATE USER IF NOT EXISTS …` (or `CREATE ROLE IF NOT EXISTS …`).
    static func ifNotExists(_ statement: String) -> String {
        for words in ["CREATE USER ", "CREATE ROLE "] where statement.uppercased().hasPrefix(words) && !statement.uppercased().hasPrefix(words + "IF NOT EXISTS") {
            return statement.prefix(words.count) + "IF NOT EXISTS " + statement.dropFirst(words.count)
        }
        return statement
    }
}
