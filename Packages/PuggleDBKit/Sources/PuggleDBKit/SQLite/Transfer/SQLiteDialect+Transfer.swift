import Foundation

/// What SQLite adds for the shared transfers: no switch for writing a rowid or AUTOINCREMENT column's values (SQLite
/// takes them as given), types by the affinity an import's values need, no batch lines, the identity that tells one file's
/// table reached through two connections, and a busy file as a lock wait. Every SQLite session bulk-loads through its
/// dialect (`SQLiteBulkLoader`).
extension SQLiteDialect: RelationalTransferDialect {
    func transferIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        ([], [])
    }

    func transferTypeName(for guess: RelationalImportGuess) -> String {
        SQLiteTransferTypes.name(for: guess)
    }

    /// SQLite keeps a time as the text it's given, every digit of a second with it.
    var transferFractionDigits: Int { 9 }

    var transferBatchSeparator: String? { nil }

    func transferIdentitySQL(for object: RelationalObjectRef) -> String? {
        SQLiteTransferTypes.identitySQL(for: object)
    }

    /// SQLITE_BUSY and SQLITE_LOCKED: another connection held the file (or the table) for longer than the busy timeout.
    func transferIsLockWait(_ error: any Error) -> Bool {
        guard let code = RelationalTransferErrors.serverMessage(error)?.code else { return false }
        return code.hasPrefix("SQLITE_BUSY") || code.hasPrefix("SQLITE_LOCKED")
    }
}

/// Every SQLite session bulk-loads through its dialect: one INSERT prepared once and run for each row.
extension SQLiteDialect: RelationalBulkLoading {
    public func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        try await SQLiteBulkLoader.load(rows, into: table, columns: columns, on: connection)
    }
}

/// SQLite's types for what an import finds, and the query that tells tables apart.
enum SQLiteTransferTypes {
    /// Declared types whose affinity keeps each kind of value as it should be stored, and whose names say what the
    /// column holds: `INTEGER` for whole numbers, `REAL`, `DECIMAL(p,s)` and `BOOLEAN` (numeric affinity), `DATE` and
    /// `DATETIME` (kept as the text given), `UUID` and `JSON` (text that isn't a number stays text), `TEXT`.
    static func name(for guess: RelationalImportGuess) -> String {
        switch guess {
        case .boolean: "BOOLEAN"
        case .integer, .bigInteger: "INTEGER"
        case .decimal(let precision, let scale): "DECIMAL(\(max(precision, 1)),\(max(scale, 0)))"
        case .floatingPoint: "REAL"
        case .date: "DATE"
        case .timestamp, .timestampWithTimeZone: "DATETIME"
        case .uuid: "UUID"
        case .json: "JSON"
        case .text: "TEXT"
        }
    }

    /// One row that two connections to one file give alike: the file's path as SQLite resolved it (links followed), and
    /// the table's name as SQLite keeps it (names match in any case of their letters). NULL for a table that isn't
    /// there, and for `temp` and a database without a file, which no other connection reaches.
    static func identitySQL(for object: RelationalObjectRef) -> String {
        let schema = object.database.isEmpty ? "main" : object.database
        return "SELECT (SELECT nullif(file, '') FROM pragma_database_list WHERE name = " + SQLiteNames.literal(schema) + "), (SELECT name FROM "
            + SQLiteNames.alwaysQuoted(schema) + ".sqlite_schema WHERE type IN ('table', 'view') AND name = " + SQLiteNames.literal(object.name)
            + " COLLATE NOCASE)"
    }
}

/// Loading rows with one INSERT prepared once and run for each row (`SQLiteConnection.executeMany`), each value bound
/// by its column's type: whole numbers, real numbers and blobs as such, true and false as 1 and 0, the rest as text.
///
/// A load goes in whole or not at all: it runs behind a savepoint, rolled back to when a row fails, so the shared
/// transfers can send its rows again in parts to find the ones refused. Inside the transfer's transaction the savepoint
/// is part of it; without one, it's a transaction of its own.
enum SQLiteBulkLoader {
    static let savepoint = "puggledb_load"

    static func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        guard let sqlite = connection as? any SQLiteConnection else { throw TransferError("A SQLite load needs a SQLite connection.") }
        let sql = insertStatement(into: table, columns: columns)
        _ = try await connection.execute("SAVEPOINT " + savepoint)
        do {
            var count = 0
            for try await batch in rows {
                try Task.checkCancellation()
                count += try await sqlite.executeMany(sql, parameterRows: batch.map { parameters($0, columns: columns) })
            }
            _ = try await connection.execute("RELEASE " + savepoint)
            return count
        } catch {
            // A failure that ended the transaction took the savepoint with it.
            if await !sqlite.isAutocommit {
                _ = try? await connection.execute("ROLLBACK TO " + savepoint)
                _ = try? await connection.execute("RELEASE " + savepoint)
            }
            throw error
        }
    }

    /// `INSERT INTO "main"."orders" ("id", "note") VALUES (?1, ?2)`; `DEFAULT VALUES` without columns.
    static func insertStatement(into table: RelationalObjectRef, columns: [RelationalColumnInfo]) -> String {
        let target = "INSERT INTO " + SQLiteNames.qualified(table.database, table.name)
        guard !columns.isEmpty else { return target + " DEFAULT VALUES" }
        return target + " (" + columns.map { SQLiteNames.quoted($0.name) }.joined(separator: ", ") + ") VALUES ("
            + columns.indices.map { "?\($0 + 1)" }.joined(separator: ", ") + ")"
    }

    /// A row's values as parameters typed by their columns; true and false (another kind's booleans) as 1 and 0.
    static func parameters(_ row: RelationalRow, columns: [RelationalColumnInfo]) -> [RelationalParameter] {
        columns.indices.map { index in
            let type = columns[index].type
            var value = index < row.count ? row[index] : nil
            if type.category == .boolean, let text = value {
                switch text.lowercased() {
                case "true": value = "1"
                case "false": value = "0"
                default: break
                }
            }
            return RelationalParameter(value: value, type: type)
        }
    }
}
