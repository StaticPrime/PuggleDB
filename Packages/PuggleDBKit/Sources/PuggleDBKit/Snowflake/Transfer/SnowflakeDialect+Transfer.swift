import Foundation

/// What Snowflake adds for the shared transfers: no switch for writing an AUTOINCREMENT column's values (Snowflake takes
/// them as given), Snowflake's types for what an import finds, no batch lines, the identity that tells one account's table
/// reached through two connections, and a lock Snowflake gave up waiting for. Dumps are the scripter's (GET_DDL's
/// statements and the rows as INSERTs) and restores run through the shared script runner.
extension SnowflakeDialect: RelationalTransferDialect {
    func transferIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        ([], [])
    }

    func transferTypeName(for guess: RelationalImportGuess) -> String {
        SnowflakeTransferTypes.name(for: guess)
    }

    /// Snowflake keeps a time to the nanosecond.
    var transferFractionDigits: Int { 9 }

    var transferBatchSeparator: String? { nil }

    func transferIdentitySQL(for object: RelationalObjectRef) -> String? {
        SnowflakeTransferTypes.identitySQL(for: object)
    }

    func transferIsLockWait(_ error: any Error) -> Bool {
        SnowflakeTransferTypes.isLockWait(error)
    }
}

/// Every Snowflake session bulk-loads through its dialect, with array binding (`SnowflakeConnection.executeMany`).
extension SnowflakeDialect: RelationalBulkLoading {
    public func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        try await SnowflakeBulkLoader.load(rows, into: table, columns: columns, on: connection)
    }
}

extension SnowflakeDialect: RelationalBulkLoadChecking {
    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String? {
        SnowflakeBulkLoader.refusal(for: columns)
    }
}

/// Copies between tables of one account go inside it: one INSERT … SELECT across databases on the target's connection.
extension SnowflakeDialect: RelationalInServerCopying {
    func copiesInServer(from source: any RelationalSession, to target: any RelationalSession) async -> Bool {
        await SnowflakeInServerCopy.reachesSame(source, target)
    }

    func copyRowsInServer(from source: RelationalObjectRef, to target: RelationalObjectRef, columns: [RelationalColumnInfo],
                          on connection: any RelationalConnection, stop: TransferStopSignal) async throws -> (rows: Int, wasStopped: Bool) {
        try await SnowflakeInServerCopy.copy(from: source, to: target, columns: columns, on: connection, stop: stop)
    }
}

/// Snowflake's types for what an import finds, the query that tells tables apart, and its lock waits.
enum SnowflakeTransferTypes {
    /// NUMBER for whole numbers and decimals (VARCHAR when a decimal needs more than NUMBER's 38 digits, so none is lost),
    /// FLOAT, BOOLEAN, DATE, TIMESTAMP_NTZ and TIMESTAMP_TZ with the fraction digits found, VARIANT for JSON, and VARCHAR
    /// (36 characters for a UUID, which Snowflake has no type for).
    static func name(for guess: RelationalImportGuess) -> String {
        switch guess {
        case .boolean: "BOOLEAN"
        case .integer, .bigInteger: "NUMBER(38,0)"
        case .decimal(let precision, let scale):
            precision > 38 ? "VARCHAR" : "NUMBER(\(max(precision, 1)),\(min(max(scale, 0), min(max(precision, 1), 37))))"
        case .floatingPoint: "FLOAT"
        case .date: "DATE"
        case .timestamp(let digits): "TIMESTAMP_NTZ(\(min(max(digits, 0), 9)))"
        case .timestampWithTimeZone(let digits): "TIMESTAMP_TZ(\(min(max(digits, 0), 9)))"
        case .uuid: "VARCHAR(36)"
        case .json: "VARIANT"
        case .text: "VARCHAR"
        }
    }

    /// One row that two connections to one account give alike: the account's region and locator, and the object's names
    /// as Snowflake keeps them (a reference holds them so). Context functions need no warehouse.
    static func identitySQL(for object: RelationalObjectRef) -> String {
        "SELECT CURRENT_REGION(), CURRENT_ACCOUNT(), " + [object.database, object.schema, object.name].map(SnowflakeNames.literal).joined(separator: ", ")
    }

    /// 000625: the statement waited for a lock another transaction holds longer than LOCK_TIMEOUT allows, or behind too
    /// many other waiters.
    static func isLockWait(_ error: any Error) -> Bool {
        guard let message = RelationalTransferErrors.serverMessage(error) else { return false }
        return message.number == 625 || message.message.contains("this lock has not yet been released")
    }
}

/// Loading rows with one INSERT sent with Snowflake's array binding: a request carries at most 10,000 rows and about 8 MB,
/// each column's values bound by its type (text Snowflake converts when one doesn't read as the type).
///
/// A load goes in whole or not at all, so the shared transfers can send its rows again in parts to find the ones refused:
/// one request is one statement. Rows that need several go in a transaction of their own outside one; inside the
/// transfer's, a failure after the first request ends the transfer, as Snowflake can't take back only those rows.
enum SnowflakeBulkLoader {
    static func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        guard let snowflake = connection as? any SnowflakeConnection else { throw TransferError("A Snowflake load needs a Snowflake connection.") }
        if let refusal = refusal(for: columns) { throw TransferError(refusal) }
        let sql = insertStatement(into: table, columns: columns)
        let types = columns.map(\.type)
        var count = 0
        for try await batch in rows {
            try Task.checkCancellation()
            count += try await load(batch, sql: sql, types: types, on: snowflake)
        }
        return count
    }

    /// One batch, in as many requests as it needs.
    private static func load(_ rows: [RelationalRow], sql: String, types: [RelationalColumnType], on connection: any SnowflakeConnection) async throws -> Int {
        let pieces = requests(rows)
        guard pieces.count > 1 else { return rows.isEmpty ? 0 : try await connection.executeMany(sql, types: types, rows: rows) }
        let ownTransaction = await connection.transactionStatus == .idle
        if ownTransaction { _ = try await connection.execute("BEGIN") }
        var count = 0
        var sent = 0
        do {
            for piece in pieces {
                try Task.checkCancellation()
                count += try await connection.executeMany(sql, types: types, rows: Array(rows[piece]))
                sent += 1
            }
            if ownTransaction { _ = try await connection.execute("COMMIT") }
            return count
        } catch {
            if ownTransaction {
                _ = try? await connection.execute("ROLLBACK")
            } else if sent > 0 {
                throw TransferError("Snowflake took part of a batch of rows before refusing the rest, and can’t take back only that part: "
                                    + RelationalTransferErrors.message(error))
            }
            throw error
        }
    }

    /// The rows each request carries: up to 10,000, and about 8 MB (as `executeMany` measures it, so it sends each in one).
    static func requests(_ rows: [RelationalRow]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        while start < rows.count {
            var end = start
            var bytes = 0
            while end < rows.count, end - start < SnowflakeClientConnection.rowsPerArrayBinding, bytes < SnowflakeClientConnection.bytesPerArrayBinding {
                bytes += rows[end].reduce(8) { $0 + ($1?.utf8.count ?? 4) + 4 }
                end += 1
            }
            ranges.append(start..<end)
            start = end
        }
        return ranges
    }

    /// `INSERT INTO SHOP.PUBLIC.ORDERS (ID, "note") VALUES (?, ?)`.
    static func insertStatement(into table: RelationalObjectRef, columns: [RelationalColumnInfo]) -> String {
        "INSERT INTO " + SnowflakeNames.qualified(table) + " (" + columns.map { SnowflakeNames.quoted($0.name) }.joined(separator: ", ") + ") VALUES ("
            + Array(repeating: "?", count: columns.count).joined(separator: ", ") + ")"
    }

    /// Values bound as text land in a VARIANT, OBJECT, ARRAY, GEOGRAPHY, GEOMETRY or VECTOR column as a string (or not
    /// at all), so tables with one go in as INSERT statements that convert them.
    static func refusal(for columns: [RelationalColumnInfo]) -> String? {
        guard !columns.isEmpty else { return "A Snowflake load needs at least one column." }
        guard let column = columns.first(where: { SnowflakeLiterals.needsConversion($0.type) && SnowflakeValues.category(of: $0.type) != .binary }) else {
            return nil
        }
        return "Snowflake’s array binding can’t send \(column.type.name) values (\(column.name)), so the rows go in as INSERT statements."
    }
}

/// Rows copied between tables one account holds, inside it.
enum SnowflakeInServerCopy {
    /// Who a session works as: the account (by region and locator), the user and the role. Two sessions alike in these
    /// read and write the same tables.
    static let whoSQL = "SELECT CURRENT_REGION(), CURRENT_ACCOUNT(), CURRENT_USER(), CURRENT_ROLE()"

    /// Whether the target's connection reads the source's tables as the source does: one session, or two that work as
    /// one user and role in one account.
    static func reachesSame(_ source: any RelationalSession, _ target: any RelationalSession) async -> Bool {
        if source === target { return true }
        guard source is any SnowflakeSession, target is any SnowflakeSession else { return false }
        guard let sourceWho = try? await source.query(whoSQL, in: "").rows.first, let targetWho = try? await target.query(whoSQL, in: "").rows.first else { return false }
        return !sourceWho.contains(nil) && sourceWho == targetWho
    }

    /// `INSERT INTO DB2.S.T (A, B) SELECT A, B FROM DB1.S.T`.
    static func statement(from source: RelationalObjectRef, to target: RelationalObjectRef, columns: [RelationalColumnInfo]) -> String {
        let names = columns.map { SnowflakeNames.quoted($0.name) }.joined(separator: ", ")
        return "INSERT INTO " + SnowflakeNames.qualified(target) + " (" + names + ") SELECT " + names + " FROM " + SnowflakeNames.qualified(source)
    }

    /// Runs the copy, cancelling it when the transfer is stopped (Snowflake then keeps none of its rows).
    static func copy(from source: RelationalObjectRef, to target: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection, stop: TransferStopSignal) async throws -> (rows: Int, wasStopped: Bool) {
        let sql = statement(from: source, to: target, columns: columns)
        let stopped = LockedValue(false)
        let rows: Int = try await withThrowingTaskGroup(of: Int?.self) { group in
            group.addTask {
                do {
                    return try await connection.execute(sql).reduce(0) { $0 + ($1.rowsAffected ?? 0) }
                } catch {
                    if stopped.value { return 0 }
                    throw error
                }
            }
            group.addTask {
                while !stop.isStopped { try await Task.sleep(for: .milliseconds(250)) }
                stopped.set(true)
                await connection.cancel()
                return nil
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let result { return result }
            }
            return 0
        }
        return (rows, stopped.value)
    }
}
