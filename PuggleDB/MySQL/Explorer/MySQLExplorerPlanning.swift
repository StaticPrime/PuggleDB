import Foundation
import PuggleDBKit

/// MySQL's own plans for the explorer (`RelationalExplorerPlanning`), from its catalog and scripting layers: renames as
/// MySQL makes them (RENAME TABLE, RENAME COLUMN, RENAME INDEX, ALTER EVENT … RENAME TO) and a sentence for what it
/// can't rename; drops in a safe order, with what uses what's dropped and the foreign keys in other tables that would
/// stop a table's drop; Select Top Rows with every column named.
///
/// MySQL commits around every structure change by itself, so changes never run in a transaction of PuggleDB's (rows
/// changed together do): each statement runs in turn on a connection of its own (so `SET FOREIGN_KEY_CHECKS` pairs work),
/// stopping at the first that fails, and the review says what was applied before it. Statements about the whole server
/// run with no default database.
nonisolated extension MySQLDialect: RelationalExplorerPlanning {
    var explorerServerDatabase: String { "" }

    /// The server's name for the sentences: "MariaDB" on MariaDB, else "MySQL".
    var serverName: String { server?.isMariaDB == true ? "MariaDB" : "MySQL" }

    func explorerRenamePlan(_ target: RelationalDefinitionTarget, to name: String, session: any RelationalSession) async throws -> RelationalChangePlan {
        if let problem = server?.isMariaDB == true ? MySQLQuoting.nameProblem(name, server: server) : MySQLQuoting.nameProblem(name) {
            throw MySQLExplorerProblem(problem)
        }
        let laterUses = "Views, procedures, functions, triggers and events that name it by its old name stop working until they’re changed."
        switch target {
        case .object(let ref, let kind) where kind == .table || kind == .view || kind == .partitionedTable:
            var notes = [laterUses]
            if kind != .view { notes.insert("Its rows, indexes, triggers and foreign keys move with it, at once.", at: 0) }
            return RelationalChangePlan(statements: rename(ref, kind: kind, to: name), notes: notes, runsInTransaction: false)
        case .index(let table, let index):
            guard index != "PRIMARY" else { throw MySQLExplorerProblem("A primary key is always named PRIMARY in \(serverName), so it can’t be renamed.") }
            return RelationalChangePlan(statements: ["ALTER TABLE \(MySQLNames.qualified(table)) RENAME INDEX \(MySQLNames.quote(index)) TO \(MySQLNames.quote(name))"],
                                        notes: ["Index hints that name it by its old name stop working until they’re changed."], runsInTransaction: false)
        case .other(let kind, let database, _, let old, let parent):
            switch MySQLExplorerKind(rawValue: kind) {
            case .column?:
                guard let parent else { break }
                return RelationalChangePlan(statements: ["ALTER TABLE \(MySQLNames.qualified(parent)) RENAME COLUMN \(MySQLNames.quote(old)) TO \(MySQLNames.quote(name))"],
                                            notes: ["Its indexes and foreign keys follow the new name. " + laterUses], runsInTransaction: false)
            case .event?:
                let place = database ?? parent?.database ?? ""
                let from = MySQLNames.qualified(RelationalObjectRef(database: place, schema: "", name: old))
                let to = MySQLNames.qualified(RelationalObjectRef(database: place, schema: "", name: name))
                return RelationalChangePlan(statements: ["ALTER EVENT \(from) RENAME TO \(to)"], runsInTransaction: false)
            case .database?:
                throw MySQLExplorerProblem("\(serverName) can’t rename a database. Make a database with the new name and move each table into it with Rename "
                    + "(RENAME TABLE takes a table to another database), or dump the database and run the dump in the new one.")
            case .user?, .role?:
                throw MySQLExplorerProblem("Rename accounts and roles in Accounts and Roles, which keeps their host and privileges as they are.")
            case .foreignKey?, .checkConstraint?:
                throw MySQLExplorerProblem("\(serverName) can’t rename a constraint: drop it and add it again under the new name in the table’s structure.")
            case .partition?, .subpartition?:
                throw MySQLExplorerProblem("\(serverName) can’t rename a partition by itself: reorganize the table’s partitions in a console instead.")
            default:
                break
            }
        case .routine(let routine):
            let what = routine.kind == .procedure ? "procedure" : "function"
            throw MySQLExplorerProblem("\(serverName) can’t rename a \(what). Change its name with Edit \(what.capitalized)…, which makes it under the new name and then "
                + "drops the old one, or script it with Script As ▸ Drop and Create.")
        case .trigger:
            throw MySQLExplorerProblem("\(serverName) can’t rename a trigger. Change its name with Edit Trigger…, which drops it and makes it again under the new name, "
                + "or script it with Script As ▸ Drop and Create.")
        default:
            break
        }
        throw MySQLExplorerProblem("PuggleDB can’t rename that on \(serverName).")
    }

    func explorerDropPlan(_ targets: [RelationalDefinitionTarget], options: RelationalExplorerDropOptions, session: any RelationalSession) async throws
        -> RelationalExplorerDropPlan {
        // Tables that others depend on go after them: the order things would be made in, backwards.
        var dropping = targets
        if targets.count > 1, let ordered = try? await MySQLScripting.order(targets, session: session).targets, ordered.count == targets.count {
            dropping = ordered.reversed()
        }
        var plan = RelationalExplorerDropPlan(statements: [], runsInTransaction: false)
        let tables = Set(dropping.compactMap(\.objectRef))
        // Foreign keys in other tables that point at a table being dropped.
        var references: [RelationalConstraintReference] = []
        for table in tables.sorted(by: { $0.displayName < $1.displayName }) {
            references += try await MySQLExplorerReading.foreignKeys(referencing: table, session: session).filter { !tables.contains($0.table) }
        }
        plan.referencingForeignKeys = references
        if options.dropsReferencingForeignKeys {
            plan.statements += references.map { "ALTER TABLE \(MySQLNames.qualified($0.table)) DROP FOREIGN KEY \(MySQLNames.quote($0.constraint))" }
        } else if !references.isEmpty {
            plan.notes.append("Foreign keys in other tables point at it, so \(serverName) won’t drop it until they’re dropped too: choose to drop them with it.")
        }
        let accounts = await Self.accountNames(dropping, session: session)
        for target in dropping {
            if server?.isMariaDB == true {
                // MariaDB keeps a CHECK written on a column in the column's definition: it's dropped by writing the column again
                // without it, read from the table.
                plan.statements += try await dropStatements(for: Self.mySQLDropTarget(target), cascade: false, session: session)
            } else {
                plan.statements += drop(Self.mySQLDropTarget(target), cascade: false)
            }
            // What DROP USER or DROP ROLE leaves in mysql.procs_priv of a name that isn't ASCII, as Accounts and Roles removes it.
            if let accounts, let account = Self.droppedAccount(target),
               let cleanup = MySQLAccounts.routinePrivilegesCleanup(afterDropping: account.name, isRole: account.isRole, accounts: accounts,
                                                                    server: server?.isMariaDB == true ? server : nil) {
                plan.statements.append(cleanup.statement)
                plan.notes.append(cleanup.note)
            }
        }
        // What else uses them (views, and tables' foreign keys), for the review.
        var dependents: [RelationalDefinitionTarget] = []
        for target in dropping where target.objectRef != nil {
            let found = (try? await dependencies(of: target, session: session).usedBy) ?? []
            dependents += found.filter { candidate in !dropping.contains(candidate) && !dependents.contains(candidate) }
        }
        plan.dependents = dependents
        if dropping.contains(where: { if case .other(let kind, _, _, _, _) = $0 { kind == "database" } else { false } }) {
            plan.notes.append("Everything in it goes too: its tables and their rows, views, procedures, functions, triggers and events.")
        } else if !tables.isEmpty {
            // A view has nothing of its own to lose.
            let losesRows = dropping.contains { if case .object(_, let kind) = $0 { kind != .view } else { false } }
            plan.notes.append((losesRows ? (dropping.count == 1 ? "Its" : "A table’s") + " rows, indexes and triggers go with it. " : "")
                + "\(serverName) commits a drop at once: it can’t be rolled back.")
        }
        if dropping.contains(where: { if case .other(let kind, _, _, _, _) = $0 { kind == "partition" } else { false } }) {
            plan.notes.append("Dropping a partition deletes the rows in it.")
        }
        return plan
    }

    /// The drop target MySQL writes exactly: a foreign key's or check's own clause (DROP FOREIGN KEY, DROP CHECK) rather
    /// than the generic DROP CONSTRAINT.
    private static func mySQLDropTarget(_ target: RelationalDefinitionTarget) -> RelationalDropTarget {
        if case .other(let kind, let database, let schema, let name, let parent) = target, kind == "foreignKey" || kind == "checkConstraint" {
            return .other(kind: kind, database: database, schema: schema, name: name, parent: parent)
        }
        return target.dropTarget
    }

    /// A user or role being dropped whose name MySQL writes otherwise in mysql.procs_priv
    /// (`MySQLAccounts.leavesRoutinePrivilegesBehind`).
    private static func droppedAccount(_ target: RelationalDefinitionTarget) -> (name: MySQLAccountName, isRole: Bool)? {
        guard case .other(let kind, _, _, let name, _) = target, kind == MySQLExplorerKind.user.rawValue || kind == MySQLExplorerKind.role.rawValue,
              let account = MySQLAccountName(parsing: name), MySQLAccounts.leavesRoutinePrivilegesBehind(account) else { return nil }
        return (account, kind == MySQLExplorerKind.role.rawValue)
    }

    /// The server's accounts, read only when a user or role being dropped is one `droppedAccount` takes: nil otherwise, and
    /// when they can't be read, so nothing is dropped under the other spelling without knowing that no account has it.
    private static func accountNames(_ targets: [RelationalDefinitionTarget], session: any RelationalSession) async -> [MySQLAccountName]? {
        guard targets.contains(where: { droppedAccount($0) != nil }), let mySQL = session as? any MySQLSession else { return nil }
        return try? await MySQLAccounts.accounts(session: mySQL).map(\.name)
    }

    /// The explorer doesn't check MySQL's databases for changes made elsewhere: it reads them again when asked.
    func explorerStamps(of databases: [String], session: any RelationalSession) async throws -> [ScalarName: String] { [:] }

    /// MySQL takes rows with their AUTO_INCREMENT values as they are.
    func explorerIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) { ([], []) }

    func explorerSelectTopSQL(_ object: RelationalObjectRef, isView: Bool, rows: Int?, session: any RelationalSession) async throws -> String {
        try await MySQLScripting.selectTopSQL(object, rows: rows, session: session)
    }

    /// Runs a change's statements in turn on a connection of its own, stopping at the first that fails. Rows changed
    /// together (INSERT, UPDATE, DELETE and REPLACE alone) run in one transaction; anything else MySQL would commit at
    /// once, so it runs as it comes.
    func explorerRun(_ change: RelationalChange, session: any RelationalSession) async throws {
        try await MySQLChangeRunning.run(change, session: session)
    }
}

/// Changes wait only so long for another session's locks. MySQL has one wait for every open transaction that has read
/// the table (its metadata lock), a year unless told otherwise, and holds up everyone else on the table meanwhile.
nonisolated extension MySQLDialect: RelationalChangeLocking {
    var changeLockSetup: [String] { ["SET SESSION lock_wait_timeout = \(MySQLChangeRunning.lockWaitSeconds)"] }

    func changeLockAdvice(_ error: any Error) -> String? {
        guard (error as? any RelationalServerError)?.serverMessage.number == MySQLChangeRunning.lockWaitTimeout else { return nil }
        return "Another session holds a lock the change needs: most often a transaction someone left open in a console after reading the table. "
            + "Connection ▸ Locks shows which session it is. End its transaction, or stop it there, then run the change again."
    }
}

/// TRUNCATE refuses a table a foreign key points at, even from a table emptied with it, while the session checks foreign
/// keys. Several tables foreign keys point at only from others among them are emptied with the checks off, on the
/// change's own connection (`MySQLChangeRunning.run`), which closes after it; with keys pointing at them from tables
/// left alone, the checks stay on and the server refuses.
nonisolated extension MySQLDialect: RelationalLinkedTruncating {
    func truncateLinked(_ tables: [RelationalObjectRef], options: Set<String>, pointedAtFromElsewhere: Bool) -> (statements: [String], note: String?)? {
        guard !pointedAtFromElsewhere else { return nil }
        return (["SET FOREIGN_KEY_CHECKS = 0"] + truncate(tables, options: options) + ["SET FOREIGN_KEY_CHECKS = 1"],
                "Foreign keys point at some of them only from others among them, so \(serverName)’s foreign key checks are off while they’re emptied, "
                    + "on this change’s own connection.")
    }
}

/// MySQL and MariaDB commit a statement that isn't a row change (TRUNCATE, DROP, ALTER, SET…) as it runs, so only
/// rows changed together share a transaction (`MySQLChangeRunning.run`): a change of several statements with anything
/// else among them runs each on its own, and its review says so instead of promising one transaction.
nonisolated extension MySQLDialect: RelationalStatementIsolation {
    func oneAtATimeNote(for statements: [String]) -> String? {
        guard !statements.allSatisfy(MySQLChangeRunning.changesRowsOnly) else { return nil }
        return "\(serverName) commits each of these statements as it runs, so each runs on its own: if one fails, the ones before it stay done."
    }
}

/// Runs MySQL changes the way MySQL takes them (the explorer's and the structure area's).
nonisolated enum MySQLChangeRunning {
    /// How long a change waits for a lock, in seconds (`lock_wait_timeout`): as long as a busy table's statements take to
    /// give theirs up, also at the end of a long rebuild, which needs the table to itself for a moment.
    static let lockWaitSeconds = 30

    /// ER_LOCK_WAIT_TIMEOUT: a lock wasn't given up in time.
    static let lockWaitTimeout = 1205

    /// Whether a statement only changes rows, so it can run in a transaction that's rolled back when another fails.
    static func changesRowsOnly(_ statement: String) -> Bool {
        let word = statement.trimmingCharacters(in: .whitespacesAndNewlines).prefix { $0.isLetter }.uppercased()
        return ["INSERT", "UPDATE", "DELETE", "REPLACE"].contains(word)
    }

    static func run(_ change: RelationalChange, session: any RelationalSession) async throws {
        let connection = try await session.openConnection(to: change.database)
        let count = change.statements.count
        let together = change.mode == .together && count > 1 && change.statements.allSatisfy(changesRowsOnly)
        do {
            for statement in change.setup { _ = try await connection.execute(statement) }
            if together { _ = try await connection.execute("START TRANSACTION") }
            for (index, statement) in change.statements.enumerated() {
                do {
                    _ = try await connection.execute(statement)
                } catch {
                    if together { try? await RelationalChange.finish("ROLLBACK", on: connection) }
                    throw RelationalExplorerChangeFailure(error, statement: index, of: count, together: together)
                }
            }
            if together { try await RelationalChange.finish("COMMIT", on: connection) }
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }
}

/// What the explorer reads from MySQL's catalog for its plans.
nonisolated enum MySQLExplorerReading {
    /// The foreign keys (in any database) that point at a table, with their columns in order.
    static func foreignKeys(referencing table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalConstraintReference] {
        let dialect = MySQLDialect(server: (session as? any MySQLSession)?.server)
        let sql = """
            SELECT k.TABLE_SCHEMA AS db, k.TABLE_NAME AS tbl, k.CONSTRAINT_NAME AS name, k.COLUMN_NAME AS col, k.REFERENCED_COLUMN_NAME AS ref
            FROM information_schema.KEY_COLUMN_USAGE AS k
            WHERE k.REFERENCED_TABLE_SCHEMA = \(dialect.stringLiteral(table.database)) AND k.REFERENCED_TABLE_NAME = \(dialect.stringLiteral(table.name))
            ORDER BY k.TABLE_SCHEMA, k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """
        let result = try await session.query(sql, in: "")
        var found: [RelationalConstraintReference] = []
        for row in result.rows {
            guard row.count >= 5, let database = row[0], let name = row[1], let constraint = row[2], let column = row[3] else { continue }
            let ref = RelationalObjectRef(database: database, schema: "", name: name)
            if let last = found.last, last.table == ref, last.constraint == constraint {
                found[found.count - 1].columns.append(column)
                found[found.count - 1].referencedColumns.append(row[4] ?? "")
            } else {
                found.append(RelationalConstraintReference(table: ref, constraint: constraint, columns: [column], referencedColumns: [row[4] ?? ""]))
            }
        }
        return found
    }
}

/// Names as MySQL's structure statements write them (the catalog's DDL does the same): always in backticks, a backtick
/// inside doubled, so every review reads alike.
nonisolated enum MySQLNames {
    static func quote(_ name: String) -> String {
        MySQLQuoting.name(name)
    }

    /// `` `database`.`name` ``, or the name alone when there's no database.
    static func qualified(_ ref: RelationalObjectRef) -> String {
        MySQLQuoting.name(ref.name, in: ref.database)
    }
}

/// Why the explorer can't do something on MySQL, in a sentence that says what to do instead.
nonisolated struct MySQLExplorerProblem: LocalizedError, Hashable, Sendable {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
