import Foundation

/// A table’s rows as a dump writes them: read in its primary key’s order, each value turned into text by the server
/// itself (bytes, spatial values and vectors as hex, BIT values as binary digits, FLOAT values with every digit they
/// hold, the rest as `CAST(… AS CHAR)`), so the literals are exact whatever the client’s value decoding does; written as
/// multi-row INSERT statements, each up to a number of rows and bytes.
struct MySQLDatabaseDumpData: Sendable {
    /// How a column’s value is read and written.
    enum Literal: Hashable, Sendable {
        /// A number, without quotes (quoted if the server wrote something else).
        case number
        /// Hex digits, written as `0x…`.
        case hex
        /// Binary digits, written as `b'…'`.
        case bits
        /// A quoted string.
        case string
    }

    let table: MySQLDatabaseDumpTable
    let database: String
    /// The columns the INSERTs write, with how each is read and written.
    let columns: [(column: MySQLDatabaseDumpColumn, literal: Literal)]

    init(table: MySQLDatabaseDumpTable, database: String) {
        self.table = table
        self.database = database
        columns = table.columns.filter { !$0.isGenerated }.map { ($0, Self.literal(for: $0.dataType)) }
    }

    static let binaryTypes: Set<String> = ["binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob"]
    static let spatialTypes: Set<String> = ["geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon",
                                            "geometrycollection", "geomcollection"]
    /// MySQL 9’s VECTOR, which can’t be cast to text but takes its own bytes back (`0x…`), every digit kept.
    static let vectorTypes: Set<String> = ["vector"]
    static let numberTypes: Set<String> = ["tinyint", "smallint", "mediumint", "int", "integer", "bigint", "decimal", "numeric", "float", "double",
                                           "real", "year"]

    /// Whether values of a type travel as their own bytes, read with HEX and written as `0x…`: bytes, spatial values
    /// (SRID and geometry) and vectors.
    static func travelsAsBytes(_ dataType: String) -> Bool {
        binaryTypes.contains(dataType) || spatialTypes.contains(dataType) || vectorTypes.contains(dataType)
    }

    static func literal(for dataType: String) -> Literal {
        if travelsAsBytes(dataType) { return .hex }
        if dataType == "bit" { return .bits }
        if numberTypes.contains(dataType) { return .number }
        return .string
    }

    /// Whether the table has columns that take values.
    var hasColumns: Bool { !columns.isEmpty }

    /// The SELECT that reads the rows on the dump’s connection.
    var selectSQL: String {
        let list = columns.map { entry -> String in
            let name = MySQLTransferSQL.quote(entry.column.name)
            switch entry.literal {
            case .hex: return "HEX(\(name))"
            case .bits: return "BIN(CAST(\(name) AS UNSIGNED))"
            case .number where entry.column.dataType == "float": return "CAST(\(name) + 0e0 AS CHAR)"
            case .number, .string: return "CAST(\(name) AS CHAR)"
            }
        }
        var sql = "SELECT " + list.joined(separator: ", ") + " FROM " + MySQLTransferSQL.qualifiedName(RelationalObjectRef(database: database, schema: "", name: table.name))
        if !table.primaryKey.isEmpty { sql += " ORDER BY " + table.primaryKey.map(MySQLTransferSQL.quote).joined(separator: ", ") }
        return sql
    }

    /// `INSERT INTO `table` (`a`,`b`) VALUES `, the start of every statement (the table unqualified, so a dump restores
    /// into whichever database it’s run in).
    var insertPrefix: String {
        "INSERT INTO " + MySQLTransferSQL.quote(table.name) + " (" + columns.map { MySQLTransferSQL.quote($0.column.name) }.joined(separator: ",") + ") VALUES "
    }

    /// One row’s values: `(1,'Ann',0x0A,NULL)`.
    func values(_ row: RelationalRow) -> String {
        var text = "("
        for (index, entry) in columns.enumerated() {
            if index > 0 { text += "," }
            guard index < row.count, let value = row[index] else {
                text += "NULL"
                continue
            }
            switch entry.literal {
            case .number: text += MySQLTransferSQL.isNumber(value) ? value : MySQLTransferSQL.dataLiteral(value)
            case .hex: text += MySQLTransferSQL.hexLiteral(value)
            case .bits: text += MySQLTransferSQL.bitLiteral(value)
            case .string: text += MySQLTransferSQL.dataLiteral(value)
            }
        }
        return text + ")"
    }
}

/// INSERT statements gathered a row at a time and handed over whole: at most `rowsPerStatement` rows and about
/// `maxBytes` each (a bigger row gets a statement of its own).
struct MySQLInsertBatcher {
    let prefix: String
    let rowsPerStatement: Int
    let maxBytes: Int
    private var statement = ""
    private var rows = 0

    init(prefix: String, rowsPerStatement: Int, maxBytes: Int) {
        self.prefix = prefix
        self.rowsPerStatement = max(rowsPerStatement, 1)
        self.maxBytes = max(maxBytes, 1)
    }

    /// Adds a row’s values, and returns the statement it finished, if any.
    mutating func add(_ values: String) -> String? {
        var finished: String?
        if rows > 0, rows >= rowsPerStatement || statement.utf8.count + values.utf8.count + 2 > maxBytes {
            finished = flush()
        }
        if rows == 0 { statement = prefix + values } else { statement += "," + values }
        rows += 1
        return finished
    }

    /// The statement being gathered, ending with `;` and a line break; nil when it has no rows.
    mutating func flush() -> String? {
        guard rows > 0 else { return nil }
        defer {
            statement = ""
            rows = 0
        }
        return statement + ";\n"
    }
}
