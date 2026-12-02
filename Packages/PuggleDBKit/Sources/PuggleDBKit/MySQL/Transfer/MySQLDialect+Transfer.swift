import Foundation

/// What MySQL adds for the shared transfers: `NO_AUTO_VALUE_ON_ZERO` around INSERTs that keep AUTO_INCREMENT values (so a
/// 0 stays 0), MySQL’s types for an import’s guesses, no batch lines, and the identities that tell a table reached
/// through two connections (an Aurora writer and a reader of one cluster share their tables). Every MySQL session also
/// bulk-loads through its dialect (`MySQLBulkLoader`), and its dumps and table copies are MySQL’s own
/// (`MySQLDumpJob`, and a copy that makes each table from `SHOW CREATE TABLE`).
extension MySQLDialect: RelationalTransferDialect {
    func transferIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        MySQLTransferSQL.keepingZeroIdentity(variable: "puggledb_identity_sql_mode")
    }

    func transferTypeName(for guess: RelationalImportGuess) -> String {
        MySQLTransferTypes.name(for: guess)
    }

    /// DATETIME, TIMESTAMP and TIME keep six digits of a second.
    var transferFractionDigits: Int { 6 }

    var transferBatchSeparator: String? { nil }

    func transferIdentitySQL(for object: RelationalObjectRef) -> String? {
        MySQLTransferTypes.identitySQL(for: object, server: server)
    }
}

/// Every MySQL session bulk-loads through its dialect: `LOAD DATA LOCAL INFILE` when the server and the profile allow
/// local files, multi-row INSERTs otherwise.
extension MySQLDialect: RelationalBulkLoading, RelationalBulkLoadChecking {
    public func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        try await MySQLBulkLoader(dialect: self).load(rows, into: table, columns: columns, on: connection)
    }

    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String? {
        MySQLBulkLoader.refusal(for: columns)
    }
}

/// A script file read a piece at a time keeps the `DELIMITER` in force where it’s cut, so a routine’s body that a read
/// ends in the middle of still splits whole.
extension MySQLDialect: RelationalBatchContinuing {
    func continuation(before index: Int, of batches: [RelationalBatch], in script: String) -> String {
        MySQLDelimiters.continuation(before: index, of: batches, in: script)
    }
}

/// MySQL’s client-side `DELIMITER` command, as it stands between a script’s statements.
enum MySQLDelimiters {
    /// `DELIMITER x` and a line break for the delimiter in force where `batches[index]` starts, or "" for `;`: the last
    /// `DELIMITER` line in the text between the statements before it (a splitter leaves those lines out of statements).
    static func continuation(before index: Int, of batches: [RelationalBatch], in script: String) -> String {
        let text = script as NSString
        var delimiter = ";"
        var position = 0
        for batch in batches.prefix(index + 1) {
            let end = min(max(batch.range.location, position), text.length)
            if end > position {
                for line in text.substring(with: NSRange(location: position, length: end - position)).components(separatedBy: .newlines) {
                    if let found = command(line) { delimiter = found }
                }
            }
            position = min(max(NSMaxRange(batch.range), position), text.length)
        }
        return delimiter == ";" ? "" : "DELIMITER " + delimiter + "\n"
    }

    /// The delimiter a `DELIMITER x` line sets (the word after it, in any case); nil for any other line.
    static func command(_ line: String) -> String? {
        let words = line.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        guard words.count >= 2, words[0].uppercased() == "DELIMITER" else { return nil }
        return String(words[1])
    }
}

/// MySQL’s own dump and table copy, which the shared jobs hand MySQL sessions to.
extension MySQLDialect: RelationalKindDumping, RelationalKindCopying {
    func dump(_ job: RelationalDumpJob, session: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport {
        try await MySQLDumpJob(job).run(session: session, stop: stop, progress: progress)
    }

    func copy(_ copy: RelationalTableCopy, from source: any RelationalSession, to target: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport {
        var runner = MySQLTableCopyRunner(copy: copy, source: source, target: target, stop: stop, progress: progress)
        return try await runner.run()
    }
}

/// MySQL’s types for what an import finds, and the query that tells tables apart.
enum MySQLTransferTypes {
    /// `tinyint(1)`, `int`, `bigint`, `decimal(p,s)`, `double`, `date`, `datetime(n)`, `char(36)` for UUIDs, `json`,
    /// and `varchar` long enough for the longest value (rounded up to 50, 100 or 255 characters), `text`,
    /// `mediumtext` or `longtext` past that. Values with a time zone offset stay text (`varchar(40)`): MySQL has no type
    /// that keeps the offset, and it refuses the `Z` such values often end with.
    static func name(for guess: RelationalImportGuess) -> String {
        switch guess {
        case .boolean: return "tinyint(1)"
        case .integer: return "int"
        case .bigInteger: return "bigint"
        case .decimal(let precision, let scale):
            let scale = min(max(scale, 0), 30)
            let precision = min(max(precision, scale, 1), 65)
            return "decimal(\(precision),\(min(scale, precision)))"
        case .floatingPoint: return "double"
        case .date: return "date"
        case .timestamp(let digits):
            let digits = min(max(digits, 0), 6)
            return digits == 0 ? "datetime" : "datetime(\(digits))"
        case .timestampWithTimeZone: return "varchar(40)"
        case .uuid: return "char(36)"
        case .json: return "json"
        case .text(let length):
            // Lengths count UTF-16 units; a TEXT holds 65,535 bytes, at most three of them for each unit.
            if let size = [50, 100, 255].first(where: { length <= $0 }) { return "varchar(\(size))" }
            if length <= 16_383 { return "text" }
            if length <= 4_194_303 { return "mediumtext" }
            return "longtext"
        }
    }

    /// One row that two connections reaching one table give alike and two tables never do: the cluster’s writer on
    /// Aurora (every instance of a cluster names the same one, and a clone names its own), else the server’s UUID,
    /// with InnoDB’s ID for the table and when it was made. No row (or a NULL) when the table isn’t there, isn’t
    /// InnoDB’s, or the account may not read InnoDB’s tables (PROCESS).
    static func identitySQL(for object: RelationalObjectRef, server: MySQLServerInfo?) -> String {
        let instance = server?.isAurora == true
            ? "(SELECT SERVER_ID FROM information_schema.REPLICA_HOST_STATUS WHERE SESSION_ID = 'MASTER_SESSION_ID' LIMIT 1)"
            : "@@server_uuid"
        return """
            SELECT \(instance), CONVERT(i.TABLE_ID, CHAR), CONVERT(t.CREATE_TIME, CHAR) \
            FROM information_schema.TABLES t JOIN information_schema.INNODB_TABLES i ON i.NAME = CONCAT(t.TABLE_SCHEMA, '/', t.TABLE_NAME) \
            WHERE t.TABLE_SCHEMA = \(MySQLTransferSQL.literal(object.database)) AND t.TABLE_NAME = \(MySQLTransferSQL.literal(object.name))
            """
    }
}
