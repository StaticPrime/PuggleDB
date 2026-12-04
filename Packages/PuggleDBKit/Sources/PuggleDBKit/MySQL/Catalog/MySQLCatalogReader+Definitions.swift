import Foundation

extension MySQLCatalogReader {
    // MARK: Definitions

    /// The SQL that makes the target as it is now, from `SHOW CREATE …` as the server writes it (its DEFINER included),
    /// ending with a semicolon and a newline; a body that holds semicolons comes between DELIMITER lines. Indexes,
    /// foreign keys and checks are written as the statements that add them.
    public func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        if case .other(let kind, _, _, let name, _) = target, kind == MySQLExplorerKind.user.rawValue || kind == MySQLExplorerKind.role.rawValue {
            return try await accountStatements(name, session: session).map { $0 + ";" }.joined(separator: "\n") + "\n"
        }
        let statement = try await createStatement(for: target, session: session)
        return MySQLCreateStatement.scripted(statement.text) + "\n"
    }

    /// The `SHOW CREATE …` reply for a target (or the statement that adds an index or constraint), with the settings the
    /// object was made under.
    func createStatement(for target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> MySQLCreateStatement {
        switch target {
        case .object(let ref, let kind) where kind == .sequence:
            return try await show("SEQUENCE", database: ref.database, name: ref.name, what: "the sequence “\(ref.name)”", session: session)
        case .object(let ref, let kind):
            return try await objectStatement(ref, isView: kind == .view || kind == .materializedView, session: session)
        case .routine(let routine):
            return try await show(routine.kind == .procedure ? "PROCEDURE" : "FUNCTION", database: routine.database, name: routine.name,
                                  what: "the \(routine.kind == .procedure ? "procedure" : "function") “\(routine.name)”", session: session)
        case .trigger(let table, let name):
            return try await show("TRIGGER", database: table.database, name: name, what: "the trigger “\(name)”", session: session)
        case .index(let table, let name):
            return try await indexStatement(name, on: table, session: session)
        case .schema(_, let name):
            throw MySQLCatalogError("\(mySQLOrMariaDB(serverInfo(session))) has no schemas inside a database, so “\(name)” can’t be written out.")
        case .other(let kind, let database, _, let name, let parent):
            let place = database ?? parent?.database ?? session.defaultDatabase
            switch MySQLExplorerKind(rawValue: kind) {
            case .database?:
                let result = try await session.query(MySQLCatalogSQL.showCreateDatabase(name), in: "")
                return try MySQLCreateStatement(result: result, what: "the database “\(name)”")
            case .event?:
                return try await show("EVENT", database: place, name: name, what: "the event “\(name)”", session: session)
            case .sequence?:
                return try await show("SEQUENCE", database: place, name: name, what: "the sequence “\(name)”", session: session)
            case .table?, .view?:
                return try await objectStatement(RelationalObjectRef(database: place, schema: "", name: name), isView: kind == "view", session: session)
            case .storedProcedure?, .function?:
                return try await show(kind == "function" ? "FUNCTION" : "PROCEDURE", database: place, name: name, what: "the routine “\(name)”",
                                      session: session)
            case .trigger?:
                return try await show("TRIGGER", database: place, name: name, what: "the trigger “\(name)”", session: session)
            case .index?:
                guard let parent else { break }
                return try await indexStatement(name, on: parent, session: session)
            case .foreignKey?, .checkConstraint?:
                guard let parent else { break }
                return try await constraintStatement(name, on: parent, session: session)
            default:
                break
            }
            throw MySQLCatalogError("PuggleDB can’t write out a \(kind).")
        }
    }

    /// `SHOW CREATE TABLE` or `SHOW CREATE VIEW`, run in the object’s own database so a view’s names in it stay
    /// unqualified.
    func objectStatement(_ ref: RelationalObjectRef, isView: Bool, session: any RelationalSession) async throws -> MySQLCreateStatement {
        do {
            return try await show(isView ? "VIEW" : "TABLE", database: ref.database, name: ref.name,
                                  what: "the \(isView ? "view" : "table") “\(ref.name)”", session: session)
        } catch let error where MySQLCatalogErrors.number(error) == 1146 {
            throw MySQLCatalogErrors.missing(ref)
        }
    }

    /// A `SHOW CREATE <kind>` reply.
    func show(_ kind: String, database: String, name: String, what: String, session: any RelationalSession) async throws -> MySQLCreateStatement {
        let result = try await session.query(MySQLCatalogSQL.showCreate(kind, database: database, name: name), in: database)
        return try MySQLCreateStatement(result: result, what: what)
    }

    /// The statement that makes an index as it is now. An expression part MySQL gave back without its emoji has question
    /// marks there, as `SHOW CREATE TABLE` writes it, and the statement says so (`lostText`).
    func indexStatement(_ name: String, on table: RelationalObjectRef, session: any RelationalSession) async throws -> MySQLCreateStatement {
        let rows = try await session.query(MySQLCatalogSQL.indexes(table, server: serverInfo(session)), in: table.database).mySQLCatalogRows
        let own = rows.filter { $0.optional("index_name").map { MySQLQuoting.isSameName($0, name) } ?? false }
        let shown = await shownStatement(of: table, mayHaveLost: own.map { $0.optional("expression") }, session: session)
        guard let found = MySQLCatalogKeys.indexes(rows, table: table, isInnoDB: true, shown: shown?.indexParts ?? [:], server: serverInfo(session))
            .first(where: { MySQLQuoting.isSameName($0.index.name, name) })
        else {
            throw MySQLCatalogErrors.missing("The index “\(name)” on “\(table.name)”", number: 1176, code: "42000")
        }
        guard found.facts.parts.contains(where: { MySQLCatalogText.hasLostCharacters($0.expression) }) else {
            return MySQLCreateStatement(text: found.index.definition)
        }
        var facts = found.facts
        for position in facts.parts.indices { facts.parts[position].expression = facts.parts[position].expression.map(MySQLLostText.questionMarks) }
        var statement = MySQLCreateStatement(text: MySQLCatalogKeys.definition(facts, table: table, server: serverInfo(session)))
        statement.lostText = [.index(found.index.name)]
        return statement
    }

    /// The statement that adds a foreign key or CHECK constraint as it is now. A check’s condition MySQL gave back without
    /// its emoji has question marks there, as `SHOW CREATE TABLE` writes it, and the statement says so (`lostText`).
    func constraintStatement(_ name: String, on table: RelationalObjectRef, session: any RelationalSession) async throws -> MySQLCreateStatement {
        let keys = MySQLCatalogKeys.foreignKeys(try await session.query(MySQLCatalogSQL.foreignKeys(in: table.database, table: table.name),
                                                                        in: table.database).mySQLCatalogRows, table: table)
        var constraints = keys
        if serverInfo(session)?.enforcesChecks ?? true {
            let rows = try await session.query(MySQLCatalogSQL.checks(table, server: serverInfo(session)), in: table.database).mySQLCatalogRows
            let own = rows.filter { $0.optional("name").map { MySQLQuoting.isSameName($0, name) } ?? false }
            let shown = await shownStatement(of: table, mayHaveLost: own.map { $0.optional("check_clause") }, session: session)
            constraints += MySQLCatalogKeys.checks(rows, shown: shown?.checkConditions ?? [:])
        }
        guard var constraint = constraints.first(where: { MySQLQuoting.isSameName($0.name, name) }) else {
            throw MySQLCatalogErrors.missing("The constraint “\(name)” on “\(table.name)”", number: 3821)
        }
        var lost: [MySQLLostText.Part] = []
        if constraint.kind == .check, MySQLCatalogText.hasLostCharacters(constraint.definition) {
            constraint.definition = MySQLLostText.questionMarks(constraint.definition)
            lost = [.check(constraint.name)]
        }
        var statement = MySQLCreateStatement(text: MySQLDDLStatements.addConstraintClause(constraint, to: table))
        statement.lostText = lost
        return statement
    }

    /// The table’s `SHOW CREATE TABLE`, which tells where MySQL lost characters of an index’s or check’s text read from
    /// `information_schema` (`MySQLCatalogText.expression`): read only when one of `texts` may have lost some, holding a “?”
    /// or a character past ASCII, as an emoji MySQL garbles there does. Nil otherwise, or when it can’t be read.
    private func shownStatement(of table: RelationalObjectRef, mayHaveLost texts: [String?], session: any RelationalSession) async -> MySQLCreateStatement? {
        guard texts.contains(where: { text in text?.unicodeScalars.contains { !$0.isASCII || $0 == "?" } ?? false }) else { return nil }
        return try? await objectStatement(table, isView: false, session: session)
    }

    /// `CREATE USER` for an account named as `'user'@'host'` (a role is a locked account), then its grants, without
    /// semicolons. A password’s hash is left out: the statement asks for a password instead (`<password, text,>`, for
    /// Specify Values).
    func accountStatements(_ account: String, session: any RelationalSession) async throws -> [String] {
        // A dedicated connection, so the setting that prints hashes as hexadecimal (8.0.17) stays off the pool.
        let connection = try await session.openConnection(to: "")
        do {
            _ = try? await connection.execute("SET SESSION print_identified_with_as_hex = ON")
            var statements: [String] = []
            if let text = try await connection.query("SHOW CREATE USER " + account).rows.first?.first ?? nil {
                statements.append(MySQLScriptingAccounts.withoutPasswordHash(text))
            }
            for row in try await connection.query("SHOW GRANTS FOR " + account).rows {
                if let grant = row.first ?? nil { statements.append(grant) }
            }
            await connection.close()
            guard !statements.isEmpty else { throw MySQLCatalogError("PuggleDB couldn’t read the account \(account).") }
            return statements
        } catch {
            await connection.close()
            throw error
        }
    }
}
