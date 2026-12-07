import Foundation

/// Amazon Redshift's multi-row INSERT statements, sized by their bytes rather than a count of rows: a statement takes
/// rows until the next would carry it past `budget` (4 MB of SQL), and one row that's bigger gets a statement of its own,
/// up to Redshift's limit of 16 MB a statement. Each value is written by `RedshiftLiterals.typed` with its column's type:
/// SUPER through JSON_PARSE, VARBYTE from its hex, GEOMETRY and GEOGRAPHY from their hex or text, every quote and
/// backslash doubled. Values are literals, never parameters, so Redshift's limit of 32,767 parameters a statement
/// doesn't come into it.
///
/// Imports, dumps and Generate Scripts write rows with it. Rows go in one at a time, so a table read as a stream is
/// never held whole:
///
///     var writer = RedshiftInsertWriter(into: table, columns: columns, dialect: dialect)
///     for row in rows {
///         if let statement = try writer.add(row) { try await send(statement) }
///     }
///     if let statement = writer.finish() { try await send(statement) }
///
/// Statements end without a semicolon; a script adds its own.
public struct RedshiftInsertWriter: Sendable {
    /// The most bytes Redshift takes in one statement: 16 MB.
    public static let maxStatementBytes = 16 << 20
    /// The bytes of SQL a statement holds before the next row starts another: well under the limit, so the leader node
    /// parses each quickly and a statement the server refuses costs little.
    public static let defaultBudget = 4 << 20

    public let table: RelationalObjectRef
    public let columns: [RelationalColumn]
    /// `INSERT INTO "public"."orders" ("id", "note") VALUES `.
    private let head: String
    private let budget: Int
    private let maxRows: Int
    /// The rows not handed out yet, each as its tuple.
    private var tuples: [String] = []
    /// Bytes of the statement `tuples` make.
    private var bytes = 0

    /// A writer of rows into `table`'s `columns`, named and quoted as `dialect` writes them. `budget` is the bytes a
    /// statement holds before the next row starts another (at most `maxStatementBytes`), and `maxRows` the most rows a
    /// statement holds whatever its size.
    public init(into table: RelationalObjectRef, columns: [RelationalColumn], dialect: RedshiftDialect, budget: Int = defaultBudget, maxRows: Int = .max) {
        self.table = table
        self.columns = columns
        head = "INSERT INTO " + dialect.qualifiedName(table) + " (" + columns.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ") + ") VALUES "
        self.budget = min(max(budget, 1), Self.maxStatementBytes)
        self.maxRows = max(maxRows, 1)
    }

    /// Whether rows are waiting for `finish`.
    public var isEmpty: Bool { tuples.isEmpty }

    /// Takes a row. Returns the statement of the rows before it when it doesn't fit with them (it starts the next one);
    /// nil while the statement is still filling. Throws a `TransferError` when the row alone would make a statement of
    /// 16 MB or more, which Redshift refuses; the writer is as it was then.
    public mutating func add(_ row: RelationalRow) throws -> String? {
        let tuple = tuple(row)
        let size = tuple.utf8.count
        let alone = head.utf8.count + size
        guard alone < Self.maxStatementBytes else {
            throw TransferError("This row makes an INSERT statement of \(TransferText.megabytes(alone)), and Amazon Redshift takes at most 16 MB in one statement.")
        }
        var finished: String?
        if !tuples.isEmpty, bytes + 2 + size > budget || tuples.count >= maxRows {
            finished = finish()
        }
        bytes = tuples.isEmpty ? alone : bytes + 2 + size
        tuples.append(tuple)
        return finished
    }

    /// The statement of the rows not handed out yet; nil when there are none. The writer is empty after.
    public mutating func finish() -> String? {
        guard !tuples.isEmpty else { return nil }
        let statement = head + tuples.joined(separator: ", ")
        tuples.removeAll(keepingCapacity: true)
        bytes = 0
        return statement
    }

    /// A row's values in parentheses, each written with its column's type: `(1, 'it''s', JSON_PARSE('{"a":1}'))`. A row
    /// shorter than the columns is NULL in the rest.
    public func tuple(_ row: RelationalRow) -> String {
        "(" + columns.indices.map { index in
            RedshiftLiterals.typed(row.indices.contains(index) ? row[index] : nil, type: columns[index].type)
        }.joined(separator: ", ") + ")"
    }

    /// The statements of `rows`, in order, as a writer with the same settings hands them out.
    public static func statements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], dialect: RedshiftDialect,
                                  budget: Int = defaultBudget, maxRows: Int = .max) throws -> [String] {
        var writer = RedshiftInsertWriter(into: table, columns: columns, dialect: dialect, budget: budget, maxRows: maxRows)
        var statements: [String] = []
        for row in rows {
            if let statement = try writer.add(row) { statements.append(statement) }
        }
        if let statement = writer.finish() { statements.append(statement) }
        return statements
    }
}
