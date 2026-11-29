import Foundation

/// SQL Server’s bulk load for the shared transfers (imports and table copies): rows streamed into a table with
/// `SQLServerConnection.bulkLoad`, far faster than INSERTs, the same on SQL Server, Azure SQL Database and Managed
/// Instance. Every SQL Server session has it through its dialect.
public struct SQLServerBulkLoader: RelationalBulkLoading, Sendable {
    /// How it loads. `keepIdentity` is decided for each load: identity columns among the columns keep the rows' values.
    public var options: SQLServerBulkLoadOptions

    /// The options the transfers use, so a bulk load does what INSERTs would: constraints checked (they stay trusted),
    /// insert triggers fired, NULL kept as NULL rather than a column’s default, and each load sent as one batch, all or
    /// nothing.
    public static let transferOptions = SQLServerBulkLoadOptions(tableLock: false, checkConstraints: true, fireTriggers: true, keepNulls: true, keepIdentity: false,
                                                                 batchSize: nil)

    public init(options: SQLServerBulkLoadOptions = SQLServerBulkLoader.transferOptions) {
        self.options = options
    }

    /// Loads rows (canonical text in `columns`' order) into a table on a SQL Server connection, and returns how many went
    /// in. Identity columns among `columns` keep the rows' values (KEEPIDENTITY). Throws, before anything is sent, for a
    /// connection that isn’t SQL Server’s or columns it can’t load (`refusal(for:)`); then the server’s error for a row
    /// it refuses, and the load’s batch isn’t kept.
    public func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        guard let connection = connection as? any SQLServerConnection else {
            throw TransferError("A SQL Server bulk load needs a SQL Server or Azure SQL Database connection.")
        }
        if let refusal = refusal(for: columns) { throw TransferError(refusal) }
        var options = options
        options.keepIdentity = columns.contains { $0.identity != .none }
        return try await connection.bulkLoad(into: table, columns: Self.bulkColumns(columns), rows: rows, options: options)
    }

    /// The columns as the bulk load declares them: each name, its type as T-SQL writes it, whether it takes NULL, and a
    /// character column’s collation.
    public static func bulkColumns(_ columns: [RelationalColumnInfo]) -> [SQLServerBulkColumn] {
        columns.map { column in
            SQLServerBulkColumn(name: column.name, typeName: column.type.name, isNullable: column.isNullable,
                                collation: column.collation.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// Why rows of these columns can’t be bulk-loaded, in a sentence; nil when they can. Computed, row version and
    /// generated-always columns take no values; geometry, geography, hierarchyid and sql_variant values are written with
    /// INSERT statements instead, which the transfers then do.
    public func refusal(for columns: [RelationalColumnInfo]) -> String? {
        if let column = columns.first(where: { !$0.acceptsTransferValues }) {
            return "\(TransferText.quoted(column.name)) is \(column.unwritableKind), which a bulk load can’t write."
        }
        if let column = columns.first(where: Self.needsInserts) {
            return "\(TransferText.quoted(column.name)) holds \(Self.baseTypeName(column.type.name)) values, which PuggleDB writes with INSERT statements rather than a bulk load."
        }
        return nil
    }

    /// Types whose values a bulk load would have to send in the server’s own binary form.
    private static func needsInserts(_ column: RelationalColumnInfo) -> Bool {
        column.type.category == .spatial || column.type.category == .hierarchy
            || ["geometry", "geography", "hierarchyid", "sql_variant"].contains(baseTypeName(column.type.name))
    }

    /// "nvarchar(40)" as "nvarchar", "sys.geography" as "geography", in lower case.
    static func baseTypeName(_ name: String) -> String {
        let bare = name.prefix { $0 != "(" }.trimmingCharacters(in: .whitespaces).lowercased()
        let last = bare.split(separator: ".").last.map(String.init) ?? bare
        return last.trimmingCharacters(in: CharacterSet(charactersIn: "[]\""))
    }
}

extension SQLServerBulkLoader: RelationalBulkLoadChecking {
    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String? {
        refusal(for: columns)
    }
}

/// Every SQL Server session bulk-loads through its dialect, with the transfers' options.
extension SQLServerDialect: RelationalBulkLoading, RelationalBulkLoadChecking {
    public func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        try await SQLServerBulkLoader().load(rows, into: table, columns: columns, on: connection)
    }

    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String? {
        SQLServerBulkLoader().refusal(for: columns)
    }
}
