import Foundation
@testable import PuggleDBKit

// Shared by the SQL Server query suites (writing, plans, live statistics); add to it rather than writing another.

/// Column types as SQL Server’s catalog names them, for the query writers' tests.
enum SQLServerQueryTypes {
    static let int = RelationalColumnType(name: "int", category: .integer)
    static let bigint = RelationalColumnType(name: "bigint", category: .integer)
    static let nvarchar = RelationalColumnType(name: "nvarchar(40)", category: .text)
    static let nvarcharMax = RelationalColumnType(name: "nvarchar(max)", category: .text)
    static let varchar = RelationalColumnType(name: "varchar(10)", category: .text)
    static let ntext = RelationalColumnType(name: "ntext", category: .text)
    static let decimal = RelationalColumnType(name: "decimal(10,2)", category: .decimal)
    static let money = RelationalColumnType(name: "money", category: .money)
    static let float = RelationalColumnType(name: "float", category: .floatingPoint)
    static let bit = RelationalColumnType(name: "bit", category: .boolean)
    static let datetime = RelationalColumnType(name: "datetime", category: .timestamp)
    static let datetime2 = RelationalColumnType(name: "datetime2(7)", category: .timestamp)
    static let date = RelationalColumnType(name: "date", category: .date)
    static let varbinary = RelationalColumnType(name: "varbinary(max)", category: .binary)
    static let rowversion = RelationalColumnType(name: "timestamp", category: .binary)
    static let uniqueidentifier = RelationalColumnType(name: "uniqueidentifier", category: .uuid)
    static let xml = RelationalColumnType(name: "xml", category: .xml)
    static let geography = RelationalColumnType(name: "geography", category: .spatial)
}

/// Tables for the row-change tests.
enum SQLServerQueryTables {
    static let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "Orders")

    /// `dbo.Orders`: an identity primary key, text of both kinds, numbers, dates, bytes, a row version and a computed
    /// column.
    static func ordersDetails(triggers: [RelationalTrigger] = [], primaryKey: Bool = true) -> RelationalTableDetails {
        var columns = [
            RelationalColumnInfo(name: "id", position: 1, type: SQLServerQueryTypes.int, isNullable: false, identity: .always, identitySeed: "1",
                                 identityIncrement: "1", isPrimaryKey: primaryKey),
            RelationalColumnInfo(name: "name", position: 2, type: SQLServerQueryTypes.nvarchar),
            RelationalColumnInfo(name: "code", position: 3, type: SQLServerQueryTypes.varchar),
            RelationalColumnInfo(name: "total", position: 4, type: SQLServerQueryTypes.decimal, isNullable: false, defaultExpression: "((0))"),
            RelationalColumnInfo(name: "created", position: 5, type: SQLServerQueryTypes.datetime, defaultExpression: "(getdate())"),
            RelationalColumnInfo(name: "data", position: 6, type: SQLServerQueryTypes.varbinary),
            RelationalColumnInfo(name: "rv", position: 7, type: SQLServerQueryTypes.rowversion, isNullable: false, isRowVersion: true),
            RelationalColumnInfo(name: "doubled", position: 8, type: SQLServerQueryTypes.decimal, computedExpression: "([total]*(2))"),
            RelationalColumnInfo(name: "notes", position: 9, type: SQLServerQueryTypes.ntext),
            RelationalColumnInfo(name: "spec", position: 10, type: SQLServerQueryTypes.xml),
        ]
        if !primaryKey { columns[0].identity = .none }
        let constraints = primaryKey ? [RelationalConstraint(name: "PK_Orders", kind: .primaryKey, columns: ["id"])] : []
        return RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table), columns: columns, constraints: constraints, triggers: triggers)
    }
}
