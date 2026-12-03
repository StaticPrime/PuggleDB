import Foundation

/// A table’s rows as multi-row INSERT statements, read as they’re written: binary, spatial, vector and BIT values come
/// from the server as hexadecimal or numbers (`HEX()`, `+ 0`), so they’re written exactly whatever the client’s own text
/// for them is (a vector takes its own bytes back, but not text); FLOATs are read with every digit; text is quoted for the
/// `sql_mode` the script sets before them, with backslash escapes, whatever the server’s own; generated columns are left out;
/// invisible columns are named; rows come in primary key order when there is one. The INSERTs name the table without its
/// database, so the script loads into the database it’s run in.
enum MySQLScriptingData {
    typealias Text = MySQLCatalogText

    /// The most text one INSERT holds before the next one starts, well under MySQL’s 64 MB `max_allowed_packet`.
    static let maximumStatementLength = 1 << 20

    /// How a column’s values are read and written.
    enum Form {
        /// A number, written bare.
        case number
        /// Bytes, read as `HEX(col)` and written as `0x…`.
        case hex
        /// A BIT value, read as `col + 0` and written as a number.
        case bits
        /// Anything else, written as a quoted string.
        case text
    }

    /// Writes a table’s rows to `write`, an INSERT at a time. `session` reads them with the settings the script loads them in
    /// (`MySQLScriptReading`).
    static func write(_ table: RelationalObjectRef, columns: [(column: RelationalColumnInfo, facts: MySQLColumnFacts)], rowsPerInsert: Int,
                      server: MySQLServerInfo?, session: any RelationalSession, write: @escaping @Sendable (String) async throws -> Void) async throws {
        let columns = columns.filter { $0.facts.generation == nil }
        guard !columns.isEmpty else { return }
        let forms = columns.map { form(for: $0.column.type.category, dataType: $0.facts.dataType) }
        let key = columns.filter(\.column.isPrimaryKey).map { Text.quote($0.column.name) }
        let select = "SELECT " + zip(columns, forms).map { column, form in selectItem(column.column.name, form: form) }.joined(separator: ", ")
            + " FROM " + Text.qualified(table) + (key.isEmpty ? "" : " ORDER BY " + key.joined(separator: ", "))
        let head = "INSERT INTO \(Text.quote(table.name)) (" + columns.map { Text.quote($0.column.name) }.joined(separator: ", ") + ") VALUES\n"
        let batch = MySQLInsertBatch(head: head, rowsPerInsert: max(rowsPerInsert, 1))
        let options = RelationalExecuteOptions(exactNumbers: MySQLDialect(server: server).roundsNumbers(of: columns.map(\.column.type)))
        _ = try await session.withConnection(to: table.database) { connection in
            try await connection.stream(select, parameters: [], options: options, batchSize: 500, columns: { _ in }) { rows in
                for row in rows {
                    let values = zip(row, forms).map { value, form in literal(value, form: form) }
                    if let statement = batch.add("(" + values.joined(separator: ", ") + ")") { try await write(statement) }
                }
            }
        }
        if let statement = batch.finish() { try await write(statement) }
    }

    /// How a column’s values are read and written, from its category and data type.
    static func form(for category: RelationalValueCategory, dataType: String) -> Form {
        switch category {
        case .integer, .decimal, .floatingPoint: return .number
        case .binary, .spatial, .vector: return .hex
        case .bitString: return .bits
        default: return dataType == "year" ? .number : .text
        }
    }

    /// A column as the SELECT reads it.
    static func selectItem(_ name: String, form: Form) -> String {
        switch form {
        case .hex: "HEX(\(Text.quote(name)))"
        case .bits: "\(Text.quote(name)) + 0"
        case .number, .text: Text.quote(name)
        }
    }

    /// A value as the INSERT writes it.
    static func literal(_ value: String?, form: Form) -> String {
        guard let value else { return "NULL" }
        switch form {
        case .hex: return value.isEmpty ? "X''" : "0x" + value
        case .number, .bits: return MySQLCatalogColumns.isNumber(value) ? value : Text.scriptLiteral(value)
        case .text: return Text.scriptLiteral(value)
        }
    }
}

/// Rows gathered into multi-row INSERTs: a statement is handed back when it holds `rowsPerInsert` rows or about a
/// megabyte of text.
final class MySQLInsertBatch: @unchecked Sendable {
    // Unchecked: `rows` and `length` are only touched under `lock`.
    private let lock = NSLock()
    private let head: String
    private let rowsPerInsert: Int
    private var rows: [String] = []
    private var length = 0

    init(head: String, rowsPerInsert: Int) {
        self.head = head
        self.rowsPerInsert = rowsPerInsert
    }

    /// Adds a row’s `(…)`; returns a finished statement when the batch is full.
    func add(_ row: String) -> String? {
        lock.withLock {
            rows.append(row)
            length += row.utf8.count + 2
            guard rows.count >= rowsPerInsert || length >= MySQLScriptingData.maximumStatementLength else { return nil }
            return takeStatement()
        }
    }

    /// The last statement, if rows are left.
    func finish() -> String? {
        lock.withLock { rows.isEmpty ? nil : takeStatement() }
    }

    private func takeStatement() -> String {
        let statement = head + rows.joined(separator: ",\n") + ";"
        rows = []
        length = 0
        return statement
    }
}
