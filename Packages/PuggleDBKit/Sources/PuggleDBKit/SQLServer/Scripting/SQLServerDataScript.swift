import Foundation

/// Scripts a table’s rows as INSERTs: up to 1,000 rows per statement (T-SQL’s limit for a VALUES list), one statement per
/// batch, rows in the order of the clustered key (else the primary key), `IDENTITY_INSERT` around tables with an
/// identity column, and the columns the server writes left out (computed, row version, `GENERATED ALWAYS`, a graph
/// table’s own). Each value is turned into text by the server itself (`CONVERT` with a lossless style), so the
/// literals are exact whatever the client’s value decoding does.
enum SQLServerDataScript {
    typealias Table = SQLServerTableDefinition

    /// A column the script inserts: how the SELECT reads it, and how its literal is written.
    struct InsertColumn: Sendable {
        /// The name in the INSERT’s column list.
        var name: String
        /// The SELECT’s expressions: the value as text, then, for `sql_variant`, its base type, precision, scale and
        /// length.
        var expressions: [String]
        /// The system type its literal is written for.
        var baseType: String
        var isVariant: Bool
    }

    /// Why a table’s rows aren’t scripted, as a comment; nil when they are.
    static func skipReason(_ table: Table) -> String? {
        if table.temporalType == 1 { return "The rows of \(table.qualifiedName.sql) aren’t scripted: it’s a history table, which SQL Server writes." }
        if table.ledgerType == 1 { return "The rows of \(table.qualifiedName.sql) aren’t scripted: it’s a ledger’s history table, which SQL Server writes." }
        if table.isDroppedLedgerTable { return "The rows of \(table.qualifiedName.sql) aren’t scripted: it’s a dropped ledger table." }
        if table.isExternal { return "The rows of \(table.qualifiedName.sql) aren’t scripted: they live outside the database." }
        if table.isFileTable { return "The rows of \(table.qualifiedName.sql) aren’t scripted: they’re a FileTable’s files." }
        return nil
    }

    /// The columns an INSERT writes, and how each is read.
    static func insertColumns(_ table: Table) -> [InsertColumn] {
        table.columns.compactMap { column -> InsertColumn? in
            if column.isGraphColumn {
                guard table.isEdge, column.graphType == 5 || column.graphType == 8 else { return nil }
                let name = column.graphType == 5 ? "$from_id" : "$to_id"
                return InsertColumn(name: name, expressions: ["CONVERT(nvarchar(max), \(name))"], baseType: "nvarchar", isVariant: false)
            }
            if column.isComputed || column.isRowVersion || column.generatedAlwaysType != 0 || column.isColumnSet || column.isDroppedLedgerColumn {
                return nil
            }
            let quoted = SQLServerScriptText.quote(column.name)
            let type = (column.isAssemblyType ? column.typeName : column.systemTypeName ?? column.typeName).lowercased()
            if column.isAssemblyType {
                return InsertColumn(name: quoted, expressions: ["CONVERT(varchar(max), CAST(\(quoted) AS varbinary(max)), 1)"], baseType: "varbinary", isVariant: false)
            }
            if type == "sql_variant" {
                let base = "CAST(SQL_VARIANT_PROPERTY(\(quoted), 'BaseType') AS sysname)"
                let text = """
                    CASE \(base) WHEN N'datetime' THEN CONVERT(nvarchar(40), CAST(\(quoted) AS datetime), 126) \
                    WHEN N'smalldatetime' THEN CONVERT(nvarchar(40), CAST(\(quoted) AS smalldatetime), 126) \
                    WHEN N'float' THEN CONVERT(nvarchar(40), CAST(\(quoted) AS float), 3) \
                    WHEN N'real' THEN CONVERT(nvarchar(40), CAST(\(quoted) AS real), 3) \
                    WHEN N'binary' THEN CONVERT(nvarchar(max), CAST(\(quoted) AS varbinary(8000)), 1) \
                    WHEN N'varbinary' THEN CONVERT(nvarchar(max), CAST(\(quoted) AS varbinary(8000)), 1) \
                    ELSE CONVERT(nvarchar(4000), \(quoted)) END
                    """
                return InsertColumn(name: quoted, expressions: [text, base, "CAST(SQL_VARIANT_PROPERTY(\(quoted), 'Precision') AS int)",
                                                                "CAST(SQL_VARIANT_PROPERTY(\(quoted), 'Scale') AS int)",
                                                                "CAST(SQL_VARIANT_PROPERTY(\(quoted), 'MaxLength') AS int)"],
                                    baseType: "sql_variant", isVariant: true)
            }
            return InsertColumn(name: quoted, expressions: [readExpression(quoted, type: type)], baseType: type, isVariant: false)
        }
    }

    /// How the SELECT turns a value of `type` into exact text.
    static func readExpression(_ column: String, type: String) -> String {
        switch type {
        case "binary", "varbinary", "image": return "CONVERT(varchar(max), CAST(\(column) AS varbinary(max)), 1)"
        case "datetime", "smalldatetime": return "CONVERT(nvarchar(40), \(column), 126)"
        case "float", "real": return "CONVERT(nvarchar(40), \(column), 3)"
        case "char", "varchar", "text": return "CAST(\(column) AS nvarchar(max))"
        case "ntext", "xml", "json", "vector": return "CONVERT(nvarchar(max), \(column))"
        case "money", "smallmoney": return "CONVERT(nvarchar(100), \(column), 2)"
        case "date", "time", "datetime2", "datetimeoffset", "uniqueidentifier", "decimal", "numeric":
            return "CONVERT(nvarchar(100), \(column))"
        default: return column
        }
    }

    /// The SELECT that reads the rows, in clustered-key order (else the primary key’s, else a unique index’s).
    static func selectSQL(_ table: Table, columns: [InsertColumn]) -> String {
        let list = columns.flatMap(\.expressions).joined(separator: ", ")
        let hint = table.isMemoryOptimized ? " WITH (SNAPSHOT)" : ""
        var sql = "SELECT \(list) FROM \(table.qualifiedName.sql)\(hint)"
        let orderIndex = table.clusteredIndex.flatMap { $0.isColumnstore ? nil : $0 } ?? table.primaryKey ?? table.indexes.first { $0.isUnique && $0.filter == nil && !$0.keys.isEmpty }
        if let orderIndex, !orderIndex.keys.isEmpty {
            sql += " ORDER BY " + orderIndex.keys.map { SQLServerScriptText.quote($0.name) + ($0.isDescending ? " DESC" : "") }.joined(separator: ", ")
        }
        return sql + ";"
    }

    /// One row’s literals, from the SELECT’s values.
    static func literals(_ row: RelationalRow, columns: [InsertColumn]) -> String {
        var values: [String] = []
        var index = 0
        for column in columns {
            let value = index < row.count ? row[index] : nil
            if column.isVariant {
                func int(_ offset: Int) -> Int? { index + offset < row.count ? row[index + offset].flatMap { Int($0) } : nil }
                let base = index + 1 < row.count ? row[index + 1] : nil
                values.append(SQLServerScriptLiterals.variant(value, baseType: base, precision: int(2), scale: int(3), maxLength: int(4)))
                index += 5
            } else {
                values.append(SQLServerScriptLiterals.value(value, baseType: column.baseType))
                index += 1
            }
        }
        return "(" + values.joined(separator: ", ") + ")"
    }

    /// The INSERT for a batch of rows.
    static func insert(_ rows: [RelationalRow], into table: Table, columns: [InsertColumn]) -> String {
        "INSERT INTO \(table.qualifiedName.sql) (" + columns.map(\.name).joined(separator: ", ") + ") VALUES\n    "
            + rows.map { literals($0, columns: columns) }.joined(separator: ",\n    ") + ";"
    }

    /// Hands over the batches that insert a table’s rows as the rows arrive, never holding them all: IDENTITY_INSERT on
    /// before the first INSERT, an INSERT per batch of rows, IDENTITY_INSERT off after the last; nothing for a table
    /// without rows. Stops with `CancellationError` when the task is cancelled.
    static func write(for table: Table, database: String, rowsPerInsert: Int, session: any RelationalSession,
                      emit: @escaping @Sendable ([String]) async throws -> Void) async throws {
        if let reason = skipReason(table) {
            try await emit([SQLServerScriptText.comment(reason)])
            return
        }
        let columns = insertColumns(table)
        guard !columns.isEmpty else { return }
        let size = min(max(rowsPerInsert, 1), 1000)
        let sql = selectSQL(table, columns: columns)
        let hasIdentity = table.columns.contains { $0.isIdentity }
        let name = table.qualifiedName.sql
        let started = SQLServerOnce()
        try await session.withConnection(to: database) { connection in
            _ = try await connection.stream(sql, parameters: [], batchSize: size, columns: { _ in }, rows: { rows in
                try Task.checkCancellation()
                var batches: [String] = []
                if started.first() {
                    if table.isEdge {
                        batches.append(SQLServerScriptText.comment("Edges name their nodes by ID: the node tables’ rows must keep the same IDs for these to connect."))
                    }
                    if hasIdentity { batches.append("SET IDENTITY_INSERT \(name) ON;") }
                }
                batches.append(insert(rows, into: table, columns: columns))
                try await emit(batches)
            })
        }
        try Task.checkCancellation()
        guard started.happened, hasIdentity else { return }
        var after = ["SET IDENTITY_INSERT \(name) OFF;"]
        // The copy goes on numbering where the table did, not after its largest row.
        if let current = table.identityCurrent, SQLServerScriptLiterals.isDecimal(current) {
            // DBCC takes no expression: a name one literal can’t hold is set in a variable first.
            var variables = SQLServerScriptText.variables()
            let target = variables.text(name)
            after.append(variables.statement("DBCC CHECKIDENT (\(target), RESEED, \(current)) WITH NO_INFOMSGS;"))
        }
        try await emit(after)
    }

    /// The same batches, gathered.
    static func batches(for table: Table, database: String, rowsPerInsert: Int, session: any RelationalSession) async throws -> [String] {
        let buffer = SQLServerScriptBuffer()
        try await write(for: table, database: database, rowsPerInsert: rowsPerInsert, session: session) { batches in
            batches.forEach(buffer.append)
        }
        return buffer.batches
    }
}

/// Says whether something has happened yet, once, from any task.
final class SQLServerOnce: @unchecked Sendable {
    // Unchecked: `done` is only touched under `lock`.
    private let lock = NSLock()
    private var done = false

    /// True the first time only.
    func first() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }

    var happened: Bool { lock.withLock { done } }
}

/// Batches gathered while rows stream in.
final class SQLServerScriptBuffer: @unchecked Sendable {
    // Unchecked: `items` is only touched under `lock`.
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ batch: String) {
        lock.withLock { items.append(batch) }
    }

    var batches: [String] { lock.withLock { items } }
}
