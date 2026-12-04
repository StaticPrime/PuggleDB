import Foundation

/// MySQL’s part in the shared imports, the same on Amazon Aurora MySQL and MySQL. Every import’s rows go through
/// `MySQLBulkLoader`, a batch at a time: with `LOAD DATA LOCAL INFILE` when the import asks for the bulk load and the
/// server and the connection allow local files, else as INSERT statements sized under the server’s
/// `max_allowed_packet`. Either way a batch goes in whole or not at all, and a row whose value the server would change is
/// reported as one it refuses, whatever the session’s `sql_mode`: the import’s session is strict, and a warning of LOAD
/// DATA’s fails its batch. A table whose storage engine has no transactions (MyISAM) can’t undo a batch: its rows go in
/// one INSERT statement each, so none goes in twice.
enum MySQLTableImports {
    /// How many times an import is run while deadlocks end its transaction.
    static let maxAttempts = 4

    /// Runs an import and notes how its rows went in, in its report and to whoever listens (`MySQLBulkLoader.recorder`,
    /// as an import of several files does). An import that fails notes nothing: none of its rows went in. One whose
    /// transaction the server ended to break a deadlock (with another file’s import into the table, say), which keeps
    /// nothing of it, starts over.
    static func importing(_ job: RelationalImportJob, session: any RelationalSession, run: () async throws -> TransferReport) async throws -> TransferReport {
        var attempt = 1
        while true {
            let loads = MySQLBulkLoader.Recorder()
            do {
                var report = try await MySQLBulkLoader.$recorder.withValue(loads) { try await run() }
                var rows = rows(of: report, loads: loads, session: session)
                rows.restarts = attempt - 1
                report.notes += MySQLLoadNotes.sentences([rows])
                if let listener = MySQLBulkLoader.recorder {
                    for result in loads.results { listener.record(result) }
                    listener.record(rows)
                }
                return report
            } catch where loads.sawDeadlock && attempt < maxAttempts && !Task.isCancelled {
                attempt += 1
                // Let the one it deadlocked with get on.
                try await Task.sleep(for: .milliseconds(Int.random(in: 50...250)))
            }
        }
    }

    /// For each table, the others among them its foreign keys refer to.
    static func precedents(of targets: [RelationalObjectRef], session: any RelationalSession) async -> [RelationalObjectRef: Set<RelationalObjectRef>] {
        let targets = Set(targets)
        guard targets.count > 1 else { return [:] }
        let sql = "SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE "
            + "WHERE TABLE_SCHEMA IN (\(literals(targets.map(\.database)))) AND REFERENCED_TABLE_NAME IS NOT NULL"
        guard let rows = try? await session.query(sql, in: "").rows else { return [:] }
        // Names differ by case only on a server that tells them apart so, and always in how an accent is written: keys are
        // compared scalar by scalar.
        let ignoresCase = (session as? any MySQLSession)?.server.lowerCaseTableNames ?? 0 != 0
        func key(_ database: String, _ table: String) -> ScalarName {
            let key = database + "\u{0}" + table
            return ScalarName(ignoresCase ? key.lowercased() : key)
        }
        let byKey = Dictionary(grouping: targets) { key($0.database, $0.name) }
        var result: [RelationalObjectRef: Set<RelationalObjectRef>] = [:]
        for row in rows {
            guard row.count == 4, let database = row[0], let table = row[1], let otherDatabase = row[2], let other = row[3] else { continue }
            let referenced = byKey[key(otherDatabase, other)] ?? []
            for target in byKey[key(database, table)] ?? [] {
                result[target, default: []].formUnion(referenced.filter { $0 != target })
            }
        }
        return result.filter { !$0.value.isEmpty }
    }

    /// Empties tables in the import’s transaction, in order, with the foreign keys checked. A table refused for another’s
    /// rows is tried again once others have gone. What’s still refused then (rows that refer to themselves, or tables
    /// whose rows refer to one another in a circle, which MySQL deletes only with the keys unchecked) goes with them
    /// unchecked when every key that refers to the tables is one of theirs (`emptyUnchecked`); else the import stops,
    /// naming the key that stops it. `ignoresCase`: the server’s table names differ by case only for it
    /// (`lower_case_table_names`).
    static func empty(_ tables: [RelationalObjectRef], dialect: any RelationalDialect, ignoresCase: Bool = false,
                      on connection: any RelationalConnection) async throws {
        var left = tables
        while !left.isEmpty {
            var refused: [(table: RelationalObjectRef, error: any Error)] = []
            for table in left {
                do {
                    try await empty(table, dialect: dialect, on: connection)
                } catch let error where isReferredTo(error) {
                    refused.append((table, error))
                }
            }
            if refused.count == left.count, let first = refused.first {
                try await emptyUnchecked(left, of: tables, refused: first.error, dialect: dialect, ignoresCase: ignoresCase, on: connection)
                return
            }
            left = refused.map(\.table)
        }
    }

    /// Empties `left`, tables MySQL won’t empty with the foreign keys checked (`refused` is its error), with them unchecked
    /// around just their DELETEs, when every key that refers to one of `tables` (the import’s) belongs to one of them:
    /// all of their rows go, so none is left pointing at nothing (with the keys unchecked, MySQL neither checks nor
    /// cascades). Only `INNODB_FOREIGN` lists every key, to an account with PROCESS; an account without it sees only the
    /// keys of tables it has privileges on, so the import stops, naming a key from another table when it sees one.
    /// The keys are checked again after, also when a DELETE fails, so the import’s own rows are checked.
    private static func emptyUnchecked(_ left: [RelationalObjectRef], of tables: [RelationalObjectRef], refused: any Error, dialect: any RelationalDialect,
                                       ignoresCase: Bool, on connection: any RelationalConnection) async throws {
        // `INNODB_FOREIGN` names tables "database/table", and keys "database/key", as they are (utf8mb3_bin): compared
        // scalar by scalar, so a table the import doesn’t empty, whose name differs from one of its tables’ only in how an
        // accent is written, isn’t taken for it.
        func name(_ database: String, _ table: String) -> ScalarName { normalized(database + "/" + table) }
        func normalized(_ name: String) -> ScalarName { ScalarName(ignoresCase ? name.lowercased() : name) }
        let ours = Set(tables.map { name($0.database, $0.name) })
        let names = literals(ours.map(\.text))
        let keys: [[String?]]
        do {
            keys = try await connection.query("SELECT ID, FOR_NAME, REF_NAME FROM information_schema.INNODB_FOREIGN WHERE "
                + (ignoresCase ? "LOWER(REF_NAME)" : "REF_NAME") + " IN (\(names))").rows
        } catch where RelationalTransferErrors.serverMessage(error)?.number == 1227 {
            if let key = try await visibleKeyFromOutside(of: tables, ignoresCase: ignoresCase, on: connection) { throw key }
            throw TransferError("\(RelationalTransferNames.display(left[0])) can’t be emptied first: its rows can only go with the foreign keys unchecked, "
                + "and only an account with the PROCESS privilege can see that no other table refers to it.")
        }
        var referred = Set<ScalarName>()
        var mayBeAnother = false
        for row in keys {
            guard row.count == 3, let id = row[0], let from = row[1], let to = row[2], ours.contains(normalized(to)) else { continue }
            referred.insert(normalized(to))
            if !ours.contains(normalized(from)), let table = tables.first(where: { name($0.database, $0.name) == normalized(to) }) {
                let other = foreignKeyNames(table: from, key: id)
                throw outsideKey(table, from: other.table, key: other.key)
            }
            // A name with a slash besides the database’s could be another table’s too ("a/b/c": a.`b/c` or `a/b`.c).
            mayBeAnother = mayBeAnother || from.filter { $0 == "/" }.count > 1
        }
        // Every table refused has a key that refers to it; else the names didn’t match, and nothing is sure.
        guard !mayBeAnother, left.allSatisfy({ referred.contains(name($0.database, $0.name)) }) else { throw refused }
        _ = try await connection.execute("SET foreign_key_checks = 0")
        do {
            for table in left {
                try Task.checkCancellation()
                _ = try await connection.execute("DELETE FROM " + dialect.qualifiedName(table))
            }
        } catch {
            _ = try? await connection.execute("SET foreign_key_checks = 1")
            throw error
        }
        _ = try await connection.execute("SET foreign_key_checks = 1")
    }

    /// A key the account sees, of a table not among `tables`, that refers to one of them, as the error that stops the
    /// import.
    private static func visibleKeyFromOutside(of tables: [RelationalObjectRef], ignoresCase: Bool,
                                              on connection: any RelationalConnection) async throws -> TransferError? {
        func name(_ database: String, _ table: String) -> ScalarName {
            ScalarName(ignoresCase ? (database + "\u{0}" + table).lowercased() : database + "\u{0}" + table)
        }
        let ours = Set(tables.map { name($0.database, $0.name) })
        let rows = try await connection.query("SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME "
            + "FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_SCHEMA IN (\(literals(tables.map(\.database)))) AND REFERENCED_TABLE_NAME IS NOT NULL").rows
        for row in rows {
            guard row.count == 5, let database = row[0], let table = row[1], let key = row[2], let referencedDatabase = row[3], let referenced = row[4],
                  !ours.contains(name(database, table)),
                  let target = tables.first(where: { name($0.database, $0.name) == name(referencedDatabase, referenced) }) else { continue }
            return outsideKey(target, from: database + "." + table, key: key)
        }
        return nil
    }

    /// Names as string literals for an `IN` list: each once, told apart scalar by scalar (two databases whose names differ
    /// only in how an accent is written are two), in the order of their bytes.
    private static func literals(_ names: [String]) -> String {
        names.uniqueByScalars().sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map(MySQLTransferSQL.literal).joined(separator: ", ")
    }

    /// Why `table` can’t be emptied: `from`’s key refers to it, and the import doesn’t empty `from`.
    private static func outsideKey(_ table: RelationalObjectRef, from: String, key: String) -> TransferError {
        TransferError("\(RelationalTransferNames.display(table)) can’t be emptied first: \(from) refers to it (key \(key)), and the import doesn’t empty \(from).")
    }

    /// "shop.bills" and "bills_owner" from `INNODB_FOREIGN`’s "shop/bills" and "shop/bills_owner": the database is what
    /// both begin with, up to a slash.
    static func foreignKeyNames(table: String, key: String) -> (table: String, key: String) {
        let common = zip(table.unicodeScalars, key.unicodeScalars).prefix { $0 == $1 }.count
        guard let slash = table.unicodeScalars.prefix(common).lastIndex(of: "/") else { return (table, key) }
        let database = String(table.unicodeScalars[..<slash])
        let tableName = String(table.unicodeScalars[table.unicodeScalars.index(after: slash)...])
        let keyName = String(key.unicodeScalars.dropFirst(database.unicodeScalars.count + 1))
        return (database + "." + tableName, keyName)
    }

    /// Empties a table. One whose rows refer to its own (a tree) can’t be emptied in one go, as MySQL checks row by row: its
    /// rows go a generation at a time, those nothing refers to first (the latest keys first, so a tree whose rows came
    /// after their parents goes at once).
    private static func empty(_ table: RelationalObjectRef, dialect: any RelationalDialect, on connection: any RelationalConnection) async throws {
        let name = dialect.qualifiedName(table)
        do {
            _ = try await connection.execute("DELETE FROM " + name)
        } catch let error where isReferredTo(error) {
            let place = "WHERE TABLE_SCHEMA = \(MySQLTransferSQL.literal(table.database)) AND TABLE_NAME = \(MySQLTransferSQL.literal(table.name))"
            let toItself = "SELECT 1 FROM information_schema.KEY_COLUMN_USAGE \(place) AND REFERENCED_TABLE_SCHEMA = TABLE_SCHEMA "
                + "AND REFERENCED_TABLE_NAME = TABLE_NAME LIMIT 1"
            guard try await !connection.query(toItself).rows.isEmpty else { throw error }
            let key = try await connection.query("SELECT COLUMN_NAME FROM information_schema.STATISTICS \(place) AND INDEX_NAME = 'PRIMARY' ORDER BY SEQ_IN_INDEX")
                .rows.compactMap { $0.first ?? nil }
            let order = key.isEmpty ? "" : " ORDER BY " + key.map { dialect.quoteIdentifier($0) + " DESC" }.joined(separator: ", ")
            var deleted = 1
            while deleted > 0 {
                try Task.checkCancellation()
                deleted = try await connection.execute("DELETE IGNORE FROM " + name + order).compactMap(\.rowsAffected).reduce(0, +)
            }
            _ = try await connection.execute("DELETE FROM " + name)
        }
    }

    /// Whether the server refused to delete a row other rows refer to (1451; 1217 when the account may not see which).
    private static func isReferredTo(_ error: any Error) -> Bool {
        [1217, 1451].contains(RelationalTransferErrors.serverMessage(error)?.number)
    }

    /// Why rows that go into a table stay when its import fails after them, in a clause; nil when its transaction undoes them.
    static func rowsStay(in table: RelationalObjectRef, session: any RelationalSession) async -> String? {
        let engine = try? await session.withConnection(to: table.database) { try await engineWithoutTransactions(of: table, on: $0) }
        return (engine ?? nil).map(rowsStayBecause)
    }

    /// Runs an import of several files and notes how all of their rows went in, in their report.
    static func importingSeveral(run: () async throws -> TransferReport) async throws -> TransferReport {
        let listener = MySQLBulkLoader.Recorder()
        var report = try await MySQLBulkLoader.$recorder.withValue(listener) { try await run() }
        report.notes = MySQLLoadNotes.sentences(listener.imports)
        return report
    }

    /// How an import’s rows went in, from what its loads did.
    static func rows(of report: TransferReport, loads: MySQLBulkLoader.Recorder, session: any RelationalSession) -> MySQLBulkLoader.ImportedRows {
        let results = loads.results
        let loaded = min(results.filter { $0.method == .loadData }.reduce(0) { $0 + $1.rows }, report.documents)
        let inserted = report.documents - loaded
        var reasons: [MySQLBulkLoader.InsertsReason] = []
        if inserted > 0 {
            let sendsLocalFiles = (session as? any MySQLSession)?.profile.allowsLocalFiles ?? true
            for reason in [loads.plannedReason] + results.map(\.reason) {
                guard var reason else { continue }
                if reason == .localFilesNotAllowed, sendsLocalFiles { reason = .localFilesRefused }
                if !reasons.contains(reason) { reasons.append(reason) }
            }
        }
        return MySQLBulkLoader.ImportedRows(loaded: loaded, inserted: inserted, reasons: reasons, notes: results.flatMap(\.notes),
                                            isManagedByAWS: (session as? any MySQLSession).map { $0.server.isAurora || $0.server.isAmazonRDS } ?? false)
    }

    /// How an import’s rows go in, decided on its connection once its table is there.
    static func sending(_ job: RelationalImportJob, columns: [RelationalColumnInfo], dialect: any RelationalDialect,
                        on connection: any RelationalConnection) async throws -> RelationalImportSending {
        var sending = RelationalImportSending(message: MySQLLoadStatements.withoutRowNumber)
        if let engine = try await engineWithoutTransactions(of: job.target, on: connection) {
            try await RelationalConnections.run([MySQLTransferSQL.refusingChangedValues], on: connection)
            MySQLBulkLoader.recorder?.plan(.engine(engine))
            sending.rowsPerStatement = 1
            sending.rowsStayBecause = rowsStayBecause(engine)
            return sending
        }
        var facts = try await MySQLLoadFacts.read(on: connection)
        let rollsBackOnTimeout = facts.rollsBackOnTimeout
        sending.endsTransaction = { MySQLTransferSQL.endsTransaction(RelationalTransferErrors.serverMessage($0)?.number, rollsBackOnTimeout: rollsBackOnTimeout) }
        // The connection is the import’s own, closed when it ends, so its modes needn’t be put back.
        if !MySQLTransferSQL.isStrict(facts.sqlMode) {
            try await RelationalConnections.run([MySQLTransferSQL.refusingChangedValues], on: connection)
            facts.sqlMode = MySQLTransferSQL.sqlMode(facts.sqlMode, adding: "STRICT_ALL_TABLES")
        }
        if columns.contains(where: \.isIdentity), !MySQLTransferSQL.sqlMode(facts.sqlMode, has: "NO_AUTO_VALUE_ON_ZERO") {
            try await RelationalConnections.run([MySQLTransferSQL.keepingZeroIdentityForGood], on: connection)
            facts.sqlMode = MySQLTransferSQL.sqlMode(facts.sqlMode, adding: "NO_AUTO_VALUE_ON_ZERO")
        }
        let refusal = MySQLBulkLoader.refusal(for: columns)
        let loads = job.method == .bulkLoad && refusal == nil
        var loader = MySQLBulkLoader(anyDialect: dialect, options: MySQLBulkLoader.Options(method: loads ? .automatic : .inserts,
                                                                                           rowsPerInsert: min(max(job.batchSize, 1), 1000)))
        loader.facts = facts
        loader.insertsAreStrict = true
        if job.method == .bulkLoad, let refusal {
            loader.insertsReason = .column(refusal)
        } else if !facts.localInfile {
            loader.insertsReason = .localFilesOff
        }
        sending.loader = loader
        return sending
    }

    /// Why rows stay in a table of an engine without transactions, in a clause.
    static func rowsStayBecause(_ engine: String) -> String { "the table’s storage engine, \(engine), has no transactions" }

    /// The table’s storage engine when it has no transactions (MyISAM, MEMORY…); nil when it has them, or can’t be told.
    static func engineWithoutTransactions(of table: RelationalObjectRef, on connection: any RelationalConnection) async throws -> String? {
        let sql = "SELECT t.ENGINE FROM information_schema.TABLES t JOIN information_schema.ENGINES e ON e.ENGINE = t.ENGINE "
            + "WHERE t.TABLE_SCHEMA = \(MySQLTransferSQL.literal(table.database)) AND t.TABLE_NAME = \(MySQLTransferSQL.literal(table.name)) AND e.TRANSACTIONS = 'NO'"
        do {
            return try await connection.query(sql).rows.first?.first ?? nil
        } catch let error where RelationalTransferErrors.isServerRefusal(error) {
            return nil
        }
    }
}

extension MySQLDialect: RelationalKindImporting {
    func importing(_ job: RelationalImportJob, session: any RelationalSession, run: () async throws -> TransferReport) async throws -> TransferReport {
        try await MySQLTableImports.importing(job, session: session, run: run)
    }

    func importingSeveral(session: any RelationalSession, run: () async throws -> TransferReport) async throws -> TransferReport {
        try await MySQLTableImports.importingSeveral(run: run)
    }

    func importPrecedents(of targets: [RelationalObjectRef], session: any RelationalSession) async -> [RelationalObjectRef: Set<RelationalObjectRef>] {
        await MySQLTableImports.precedents(of: targets, session: session)
    }

    func importRowsStay(in table: RelationalObjectRef, session: any RelationalSession) async -> String? {
        await MySQLTableImports.rowsStay(in: table, session: session)
    }

    func importEmptying(_ tables: [RelationalObjectRef], on connection: any RelationalConnection) async throws {
        try await MySQLTableImports.empty(tables, dialect: self, ignoresCase: server.map { $0.lowerCaseTableNames != 0 } ?? false, on: connection)
    }

    func importSending(_ job: RelationalImportJob, columns: [RelationalColumnInfo], session: any RelationalSession,
                       on connection: any RelationalConnection) async throws -> RelationalImportSending {
        try await MySQLTableImports.sending(job, columns: columns, dialect: self, on: connection)
    }
}
