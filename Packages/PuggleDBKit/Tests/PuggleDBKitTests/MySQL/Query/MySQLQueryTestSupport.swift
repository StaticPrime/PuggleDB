import Foundation
@testable import PuggleDBKit

// Shared by the MySQL query suites (writing, plans, Query Code); add to it rather than writing another.

/// Column types as MySQL’s catalog names them, for the query writers’ tests.
enum MySQLQueryTypes {
    static let int = RelationalColumnType(name: "int", category: .integer)
    static let intUnsigned = RelationalColumnType(name: "int unsigned", category: .integer)
    static let bigint = RelationalColumnType(name: "bigint", category: .integer)
    static let bigintUnsigned = RelationalColumnType(name: "bigint unsigned", category: .integer)
    static let tinyint1 = RelationalColumnType(name: "tinyint(1)", category: .integer)
    static let varchar = RelationalColumnType(name: "varchar(40)", category: .text)
    static let text = RelationalColumnType(name: "text", category: .text)
    static let char = RelationalColumnType(name: "char(3)", category: .text)
    static let decimal = RelationalColumnType(name: "decimal(10,2)", category: .decimal)
    static let float = RelationalColumnType(name: "float", category: .floatingPoint)
    static let double = RelationalColumnType(name: "double", category: .floatingPoint)
    static let bit = RelationalColumnType(name: "bit(8)", category: .bitString)
    static let datetime = RelationalColumnType(name: "datetime(6)", category: .timestamp)
    static let timestamp = RelationalColumnType(name: "timestamp", category: .timestamp)
    static let date = RelationalColumnType(name: "date", category: .date)
    static let time = RelationalColumnType(name: "time", category: .time)
    static let year = RelationalColumnType(name: "year", category: .integer)
    static let varbinary = RelationalColumnType(name: "varbinary(16)", category: .binary)
    static let blob = RelationalColumnType(name: "blob", category: .binary)
    static let json = RelationalColumnType(name: "json", category: .json)
    static let geometry = RelationalColumnType(name: "geometry", category: .spatial)
    static let point = RelationalColumnType(name: "point", category: .spatial)
    static let enumeration = RelationalColumnType(name: "enum('new','paid','shipped')", category: .enumeration, enumLabels: ["new", "paid", "shipped"])
}

/// Tables for the row-change tests.
enum MySQLQueryTables {
    static let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")

    /// `shop.orders`: an AUTO_INCREMENT primary key, text, numbers, dates, bytes, bits, JSON, an ENUM, a point and a
    /// generated column.
    static func ordersDetails(primaryKey: Bool = true, autoIncrement: Bool = true) -> RelationalTableDetails {
        let columns = [
            RelationalColumnInfo(name: "id", position: 1, type: MySQLQueryTypes.intUnsigned, isNullable: false, identity: autoIncrement ? .byDefault : .none,
                                 isPrimaryKey: primaryKey),
            RelationalColumnInfo(name: "name", position: 2, type: MySQLQueryTypes.varchar),
            RelationalColumnInfo(name: "total", position: 3, type: MySQLQueryTypes.decimal, isNullable: false, defaultExpression: "0.00"),
            RelationalColumnInfo(name: "weight", position: 4, type: MySQLQueryTypes.float),
            RelationalColumnInfo(name: "created", position: 5, type: MySQLQueryTypes.datetime, defaultExpression: "CURRENT_TIMESTAMP(6)"),
            RelationalColumnInfo(name: "data", position: 6, type: MySQLQueryTypes.varbinary),
            RelationalColumnInfo(name: "flags", position: 7, type: MySQLQueryTypes.bit),
            RelationalColumnInfo(name: "doc", position: 8, type: MySQLQueryTypes.json),
            RelationalColumnInfo(name: "status", position: 9, type: MySQLQueryTypes.enumeration),
            RelationalColumnInfo(name: "place", position: 10, type: MySQLQueryTypes.point),
            RelationalColumnInfo(name: "doubled", position: 11, type: MySQLQueryTypes.decimal, computedExpression: "(`total` * 2)"),
            RelationalColumnInfo(name: "big", position: 12, type: MySQLQueryTypes.bigintUnsigned),
            RelationalColumnInfo(name: "active", position: 13, type: MySQLQueryTypes.tinyint1),
        ]
        let constraints = primaryKey ? [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["id"])] : []
        return RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table), columns: columns, constraints: constraints)
    }
}

/// Servers for the dialect’s version gates.
enum MySQLQueryServers {
    static let mysql80 = MySQLServerInfo(versionString: "8.0.42", sqlMode: "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE")
    static let mysql84 = MySQLServerInfo(versionString: "8.4.7")
    static let aurora3 = MySQLServerInfo(versionString: "8.0.39", flavor: .auroraMySQL(auroraVersion: "3.10.2"))
    static let old = MySQLServerInfo(versionString: "8.0.16")
    static let noBackslashes = MySQLServerInfo(versionString: "8.0.42", sqlMode: "STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES")
    static let ansiQuotes = MySQLServerInfo(versionString: "8.0.42", sqlMode: "ANSI_QUOTES,STRICT_TRANS_TABLES")
}

/// What scripted servers answer with in the plan tests.
enum MySQLQueryTestSupport {
    /// The events of an EXPLAIN result: one column named EXPLAIN holding the plan.
    static func explainEvents(_ text: String) -> [RelationalEvent] {
        [.columns([RelationalColumn(name: "EXPLAIN", type: RelationalTestTypes.nvarchar)]), .rows(RelationalRowBatch(rows: [[text]])),
         .resultEnded(rowCount: 1, summary: "")]
    }

    /// The events of SHOW WARNINGS’ result.
    static func warningsEvents(_ rows: [RelationalRow]) -> [RelationalEvent] {
        [.columns(["Level", "Code", "Message"].map { RelationalColumn(name: $0, type: RelationalTestTypes.nvarchar) }), .rows(RelationalRowBatch(rows: rows)),
         .resultEnded(rowCount: rows.count, summary: "")]
    }

    /// The events of a statement that returns nothing.
    static let ok: [RelationalEvent] = [.rowsAffected(0, summary: "")]

    /// A MySQL error, as the client reports one.
    static func error(_ text: String, number: Int, sqlState: String = "HY000") -> RelationalMessage {
        RelationalMessage(severity: .error, code: sqlState, number: number, message: text)
    }
}

/// A connection that answers each statement from a responder and records what it was sent, with a transaction status
/// set by the test.
final class MySQLQueryTestConnection: RelationalConnection, @unchecked Sendable {
    // Unchecked: `sent` and `status` are only touched under `lock`.
    let database: String
    private let lock = NSLock()
    private var sentSQL: [String] = []
    private var status: RelationalTransactionStatus
    private let respond: @Sendable (String) -> [RelationalEvent]

    init(database: String = "shop", status: RelationalTransactionStatus = .idle, respond: @escaping @Sendable (String) -> [RelationalEvent]) {
        self.database = database
        self.status = status
        self.respond = respond
    }

    /// Every statement it was sent, in order.
    var sent: [String] { lock.withLock { sentSQL } }

    var transactionStatus: RelationalTransactionStatus {
        get async { lock.withLock { status } }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        lock.withLock { sentSQL.append(sql) }
        let events = respond(sql)
        return AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }

    func cancel() async {}

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}

    func close() async {}
}
