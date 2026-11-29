#if DEBUG
import Foundation
import PuggleDBKit

/// The sample SQL Server's own data: the pet shop's databases (`pugshop`, `analytics`, `archive` offline, and the
/// system's), `pugshop`'s schemas, tables (one temporal), a view, routines, a sequence and a synonym, a few tables'
/// rows, their scripts, and the runs every console needs (`SELECT @@VERSION`, `USE`, transactions, PRINT, errors and a
/// slow WAITFOR).
nonisolated extension SampleSQLServerData {
    static var base: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.databases = [
            RelationalDatabase(name: "master", owner: "sa", isSystem: true, state: "ONLINE", sizeBytes: 7_340_032),
            RelationalDatabase(name: "model", owner: "sa", isSystem: true, state: "ONLINE", sizeBytes: 16_777_216),
            RelationalDatabase(name: "msdb", owner: "sa", isSystem: true, state: "ONLINE", sizeBytes: 21_233_664),
            RelationalDatabase(name: "tempdb", owner: "sa", isSystem: true, state: "ONLINE", sizeBytes: 16_777_216),
            RelationalDatabase(name: "pugshop", owner: "pug", state: "ONLINE", sizeBytes: 67_108_864),
            RelationalDatabase(name: "analytics", owner: "pug", state: "ONLINE", sizeBytes: 12_582_912),
            RelationalDatabase(name: "archive", owner: "pug", allowsConnections: false, state: "OFFLINE"),
        ]
        canned.schemas = [
            "pugshop": [
                RelationalSchema(name: "audit", owner: "dbo"), RelationalSchema(name: "dbo", owner: "dbo"),
                RelationalSchema(name: "guest", owner: "guest", isSystem: true), RelationalSchema(name: "INFORMATION_SCHEMA", owner: "INFORMATION_SCHEMA", isSystem: true),
                RelationalSchema(name: "sales", owner: "dbo", comment: "Invoices and what was paid"), RelationalSchema(name: "sys", owner: "sys", isSystem: true),
            ],
            "analytics": [RelationalSchema(name: "dbo", owner: "dbo"), RelationalSchema(name: "sys", owner: "sys", isSystem: true)],
        ]
        canned.details = [customers, orders, orderLines, products, activeCustomers, invoices, invoicesHistory, changes, pageViews]
        canned.objects = [
            RelationalObject(ref: ref("dbo", "OrderNumbers"), kind: .sequence, objectID: "1269579561", owner: "dbo"),
            RelationalObject(ref: ref("dbo", "Pets"), kind: .synonym, objectID: "1285579618", owner: "dbo", comment: "Points to dbo.Products"),
        ]
        canned.routines = [
            RelationalRoutine(database: "pugshop", schema: "dbo", name: "usp_PlaceOrder", routineID: "1301579675", kind: .procedure,
                              arguments: "@CustomerID int, @ProductID int, @Quantity int = 1", language: "SQL"),
            RelationalRoutine(database: "pugshop", schema: "dbo", name: "fn_OrderTotal", routineID: "1317579732", kind: .function, arguments: "@OrderID int",
                              result: "decimal(10,2)", language: "SQL", comment: "The order’s lines, added up"),
            RelationalRoutine(database: "pugshop", schema: "dbo", name: "fn_CustomerOrders", routineID: "1333579789", kind: .tableFunction,
                              arguments: "@CustomerID int", result: "TABLE", language: "SQL"),
        ]
        canned.rows = [
            ref("dbo", "Customers"): [
                ["1", "Ann Lee", "ann@pugshop.example", "Portland", "2026-01-04 09:12:00.0000000", "0x00000000000007D1"],
                ["2", "Sam Ortiz", "sam@pugshop.example", "Austin", "2026-01-09 16:40:12.5000000", "0x00000000000007D2"],
                ["3", "Mei Chen", nil, "Seattle", "2026-02-14 11:03:45.0000000", "0x00000000000007D3"],
                ["4", "Biscuit Fan Club", "club@pugshop.example", "Denver", "2026-03-01 08:00:00.0000000", "0x00000000000007D4"],
                ["5", "Noodle’s Owner", "noodle@pugshop.example", nil, "2026-03-22 19:27:31.2500000", "0x00000000000007D5"],
            ],
            ref("dbo", "Orders"): [
                ["1", "1", "2026-02-01 10:00:00.0000000", "shipped", "54.97", nil],
                ["2", "2", "2026-02-03 12:30:00.0000000", "shipped", "19.99", "Leave it with the neighbor."],
                ["3", "1", "2026-03-11 09:45:00.0000000", "new", "129.00", nil],
                ["4", "4", "2026-03-12 14:05:00.0000000", "paid", "8.50", nil],
                ["5", "3", "2026-03-30 17:20:00.0000000", "new", "42.00", "A gift: please wrap it."],
            ],
            ref("dbo", "Products"): [
                ["1", "Pug Harness", "24.9900", "1"], ["2", "Squeaky Bone", "8.5000", "1"], ["3", "Pug Bed", "89.0000", "0"],
                ["4", "Treat Jar", "19.9900", "1"], ["5", "Raincoat", "40.0000", "1"],
            ],
        ]
        canned.scripts = scripts
        canned.runs = runs
        canned.delays = ["WAITFOR DELAY '00:00:05'": .seconds(5), "WAITFOR DELAY '00:00:30'": .seconds(30)]
        canned.respond = respond
        return canned
    }

    // MARK: Tables and views

    private static func ref(_ schema: String, _ name: String, database: String = "pugshop") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: schema, name: name)
    }

    private static func type(_ name: String, _ category: RelationalValueCategory) -> RelationalColumnType {
        RelationalColumnType(name: name, category: category)
    }

    private static let int = type("int", .integer)
    private static let bigint = type("bigint", .integer)
    private static let bit = type("bit", .boolean)
    private static let money = type("money", .money)
    private static let amount = type("decimal(10,2)", .decimal)
    private static let moment = type("datetime2(7)", .timestamp)
    private static let rowversion = type("rowversion", .binary)
    private static let sysname = type("sysname", .text)

    private static func text(_ length: Int?) -> RelationalColumnType {
        type("nvarchar(" + (length.map(String.init) ?? "max") + ")", .text)
    }

    private static var customers: RelationalTableDetails {
        let table = ref("dbo", "Customers")
        return RelationalTableDetails(
            object: RelationalObject(ref: table, kind: .table, objectID: "901578250", owner: "dbo", estimatedRows: 1_204, totalSize: 360_448,
                                     comment: "Everyone who has bought something"),
            columns: [
                RelationalColumnInfo(name: "CustomerID", position: 1, type: int, isNullable: false, identity: .always, identitySeed: "1",
                                     identityIncrement: "1", isPrimaryKey: true),
                RelationalColumnInfo(name: "Name", position: 2, type: text(100), isNullable: false),
                RelationalColumnInfo(name: "Email", position: 3, type: text(254)),
                RelationalColumnInfo(name: "City", position: 4, type: text(60)),
                RelationalColumnInfo(name: "CreatedAt", position: 5, type: moment, isNullable: false, defaultExpression: "(sysutcdatetime())",
                                     defaultConstraintName: "DF_Customers_CreatedAt"),
                RelationalColumnInfo(name: "RowVersion", position: 6, type: rowversion, isNullable: false, isRowVersion: true),
            ],
            constraints: [
                RelationalConstraint(name: "PK_Customers", kind: .primaryKey, columns: ["CustomerID"], definition: "PRIMARY KEY CLUSTERED (CustomerID)",
                                     index: "PK_Customers"),
                RelationalConstraint(name: "UQ_Customers_Email", kind: .unique, columns: ["Email"], definition: "UNIQUE NONCLUSTERED (Email)",
                                     index: "UQ_Customers_Email"),
                RelationalConstraint(name: "DF_Customers_CreatedAt", kind: .default, columns: ["CreatedAt"], definition: "(sysutcdatetime())"),
            ],
            indexes: [
                RelationalIndex(name: "PK_Customers", keys: [RelationalIndexKey(column: "CustomerID")], method: "clustered", isUnique: true, isPrimary: true,
                                isClustered: true, size: 98_304, scans: 2_310, constraint: "PK_Customers"),
                RelationalIndex(name: "UQ_Customers_Email", keys: [RelationalIndexKey(column: "Email")], method: "nonclustered", isUnique: true,
                                size: 65_536, scans: 412, constraint: "UQ_Customers_Email"),
            ],
            referencedBy: [RelationalConstraintReference(table: ref("dbo", "Orders"), constraint: "FK_Orders_Customers", columns: ["CustomerID"],
                                                         referencedColumns: ["CustomerID"])],
            tableSize: 196_608, indexesSize: 163_840, properties: ["Filegroup": "PRIMARY", "Compression": "None"])
    }

    private static var orders: RelationalTableDetails {
        let table = ref("dbo", "Orders")
        let customers = RelationalForeignKeyTarget(table: ref("dbo", "Customers"), columns: ["CustomerID"])
        return RelationalTableDetails(
            object: RelationalObject(ref: table, kind: .table, objectID: "917578307", owner: "dbo", estimatedRows: 5_418, totalSize: 884_736),
            columns: [
                RelationalColumnInfo(name: "OrderID", position: 1, type: int, isNullable: false, identity: .always, identitySeed: "1",
                                     identityIncrement: "1", isPrimaryKey: true),
                RelationalColumnInfo(name: "CustomerID", position: 2, type: int, isNullable: false, references: customers),
                RelationalColumnInfo(name: "OrderedAt", position: 3, type: moment, isNullable: false, defaultExpression: "(sysutcdatetime())",
                                     defaultConstraintName: "DF_Orders_OrderedAt"),
                RelationalColumnInfo(name: "Status", position: 4, type: text(20), isNullable: false, defaultExpression: "(N'new')",
                                     defaultConstraintName: "DF_Orders_Status"),
                RelationalColumnInfo(name: "Total", position: 5, type: amount, isNullable: false, defaultExpression: "((0))",
                                     defaultConstraintName: "DF_Orders_Total"),
                RelationalColumnInfo(name: "Note", position: 6, type: text(nil), comment: "What the courier should know"),
            ],
            constraints: [
                RelationalConstraint(name: "PK_Orders", kind: .primaryKey, columns: ["OrderID"], definition: "PRIMARY KEY CLUSTERED (OrderID)", index: "PK_Orders"),
                RelationalConstraint(name: "FK_Orders_Customers", kind: .foreignKey, columns: ["CustomerID"],
                                     definition: "FOREIGN KEY (CustomerID) REFERENCES dbo.Customers (CustomerID)", foreignKey: customers,
                                     onUpdate: .noAction, onDelete: .noAction),
                RelationalConstraint(name: "CK_Orders_Total", kind: .check, columns: ["Total"], definition: "([Total]>=(0))"),
                RelationalConstraint(name: "DF_Orders_OrderedAt", kind: .default, columns: ["OrderedAt"], definition: "(sysutcdatetime())"),
                RelationalConstraint(name: "DF_Orders_Status", kind: .default, columns: ["Status"], definition: "(N'new')"),
                RelationalConstraint(name: "DF_Orders_Total", kind: .default, columns: ["Total"], definition: "((0))"),
            ],
            indexes: [
                RelationalIndex(name: "PK_Orders", keys: [RelationalIndexKey(column: "OrderID")], method: "clustered", isUnique: true, isPrimary: true,
                                isClustered: true, size: 393_216, scans: 5_120, constraint: "PK_Orders"),
                RelationalIndex(name: "IX_Orders_CustomerID", keys: [RelationalIndexKey(column: "CustomerID")], includedColumns: ["OrderedAt", "Total"],
                                method: "nonclustered", size: 212_992, scans: 1_877),
                RelationalIndex(name: "IX_Orders_Open", keys: [RelationalIndexKey(column: "Status")], method: "nonclustered",
                                predicate: "([Status]<>N'shipped')", size: 16_384, scans: 0),
            ],
            triggers: [RelationalTrigger(name: "TR_Orders_Audit", timing: "AFTER", events: ["INSERT", "UPDATE"],
                                         definition: "CREATE TRIGGER dbo.TR_Orders_Audit ON dbo.Orders AFTER INSERT, UPDATE AS\nBEGIN\n    SET NOCOUNT ON;\n    INSERT INTO audit.Changes (TableName, ChangedAt, LoginName) SELECT N'Orders', SYSUTCDATETIME(), SUSER_SNAME();\nEND\n")],
            referencedBy: [RelationalConstraintReference(table: ref("dbo", "OrderLines"), constraint: "FK_OrderLines_Orders", columns: ["OrderID"],
                                                         referencedColumns: ["OrderID"])],
            tableSize: 491_520, indexesSize: 393_216, properties: ["Filegroup": "PRIMARY", "Compression": "Page"])
    }

    private static var orderLines: RelationalTableDetails {
        let table = ref("dbo", "OrderLines")
        let orders = RelationalForeignKeyTarget(table: ref("dbo", "Orders"), columns: ["OrderID"])
        let products = RelationalForeignKeyTarget(table: ref("dbo", "Products"), columns: ["ProductID"])
        return RelationalTableDetails(
            object: RelationalObject(ref: table, kind: .table, objectID: "933578364", owner: "dbo", estimatedRows: 15_872, totalSize: 1_769_472),
            columns: [
                RelationalColumnInfo(name: "OrderID", position: 1, type: int, isNullable: false, isPrimaryKey: true, references: orders),
                RelationalColumnInfo(name: "LineNumber", position: 2, type: int, isNullable: false, isPrimaryKey: true),
                RelationalColumnInfo(name: "ProductID", position: 3, type: int, isNullable: false, references: products),
                RelationalColumnInfo(name: "Quantity", position: 4, type: int, isNullable: false, defaultExpression: "((1))"),
                RelationalColumnInfo(name: "Price", position: 5, type: money, isNullable: false),
            ],
            constraints: [
                RelationalConstraint(name: "PK_OrderLines", kind: .primaryKey, columns: ["OrderID", "LineNumber"], index: "PK_OrderLines"),
                RelationalConstraint(name: "FK_OrderLines_Orders", kind: .foreignKey, columns: ["OrderID"], foreignKey: orders, onDelete: .cascade),
                RelationalConstraint(name: "FK_OrderLines_Products", kind: .foreignKey, columns: ["ProductID"], foreignKey: products),
            ],
            indexes: [
                RelationalIndex(name: "PK_OrderLines", keys: [RelationalIndexKey(column: "OrderID"), RelationalIndexKey(column: "LineNumber")],
                                method: "clustered", isUnique: true, isPrimary: true, isClustered: true, constraint: "PK_OrderLines"),
            ],
            properties: ["Filegroup": "PRIMARY"])
    }

    private static var products: RelationalTableDetails {
        let table = ref("dbo", "Products")
        return RelationalTableDetails(
            object: RelationalObject(ref: table, kind: .table, objectID: "949578421", owner: "dbo", estimatedRows: 86, totalSize: 49_152),
            columns: [
                RelationalColumnInfo(name: "ProductID", position: 1, type: int, isNullable: false, identity: .always, identitySeed: "1",
                                     identityIncrement: "1", isPrimaryKey: true),
                RelationalColumnInfo(name: "Name", position: 2, type: text(100), isNullable: false),
                RelationalColumnInfo(name: "Price", position: 3, type: money, isNullable: false),
                RelationalColumnInfo(name: "InStock", position: 4, type: bit, isNullable: false, defaultExpression: "((1))"),
            ],
            constraints: [RelationalConstraint(name: "PK_Products", kind: .primaryKey, columns: ["ProductID"], index: "PK_Products")],
            indexes: [RelationalIndex(name: "PK_Products", keys: [RelationalIndexKey(column: "ProductID")], method: "clustered", isUnique: true,
                                      isPrimary: true, isClustered: true, constraint: "PK_Products")],
            referencedBy: [RelationalConstraintReference(table: ref("dbo", "OrderLines"), constraint: "FK_OrderLines_Products", columns: ["ProductID"],
                                                         referencedColumns: ["ProductID"])],
            properties: ["Filegroup": "PRIMARY"])
    }

    private static var activeCustomers: RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref("dbo", "ActiveCustomers"), kind: .view, objectID: "965578478", owner: "dbo"),
            columns: [
                RelationalColumnInfo(name: "CustomerID", position: 1, type: int, isNullable: false),
                RelationalColumnInfo(name: "Name", position: 2, type: text(100), isNullable: false),
                RelationalColumnInfo(name: "Email", position: 3, type: text(254)),
            ],
            viewDefinition: "SELECT c.CustomerID, c.Name, c.Email\nFROM dbo.Customers AS c\nWHERE EXISTS (SELECT 1 FROM dbo.Orders AS o WHERE o.CustomerID = c.CustomerID);\n")
    }

    private static func invoiceColumns(history: Bool) -> [RelationalColumnInfo] {
        [
            RelationalColumnInfo(name: "InvoiceID", position: 1, type: int, isNullable: false, isPrimaryKey: !history),
            RelationalColumnInfo(name: "OrderID", position: 2, type: int, isNullable: false),
            RelationalColumnInfo(name: "Amount", position: 3, type: amount, isNullable: false),
            RelationalColumnInfo(name: "ValidFrom", position: 4, type: moment, isNullable: false, isGeneratedAlways: !history, isHidden: true),
            RelationalColumnInfo(name: "ValidTo", position: 5, type: moment, isNullable: false, isGeneratedAlways: !history, isHidden: true),
        ]
    }

    private static var invoices: RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref("sales", "Invoices"), kind: .table, traits: .temporal, objectID: "981578535", owner: "dbo", estimatedRows: 2_210),
            columns: invoiceColumns(history: false),
            constraints: [RelationalConstraint(name: "PK_Invoices", kind: .primaryKey, columns: ["InvoiceID"], index: "PK_Invoices")],
            indexes: [RelationalIndex(name: "PK_Invoices", keys: [RelationalIndexKey(column: "InvoiceID")], method: "clustered", isUnique: true,
                                      isPrimary: true, isClustered: true, constraint: "PK_Invoices")],
            historyTable: ref("sales", "InvoicesHistory"), properties: ["Filegroup": "PRIMARY", "System-versioned": "Yes"])
    }

    private static var invoicesHistory: RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref("sales", "InvoicesHistory"), kind: .table, traits: .historyTable, objectID: "997578592", owner: "dbo",
                                     estimatedRows: 731),
            columns: invoiceColumns(history: true))
    }

    private static var changes: RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref("audit", "Changes"), kind: .table, objectID: "1013578649", owner: "dbo", estimatedRows: 402),
            columns: [
                RelationalColumnInfo(name: "ChangeID", position: 1, type: bigint, isNullable: false, identity: .always, identitySeed: "1",
                                     identityIncrement: "1", isPrimaryKey: true),
                RelationalColumnInfo(name: "TableName", position: 2, type: sysname, isNullable: false),
                RelationalColumnInfo(name: "ChangedAt", position: 3, type: moment, isNullable: false),
                RelationalColumnInfo(name: "LoginName", position: 4, type: sysname, isNullable: false),
            ],
            constraints: [RelationalConstraint(name: "PK_Changes", kind: .primaryKey, columns: ["ChangeID"], index: "PK_Changes")])
    }

    private static var pageViews: RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref("dbo", "PageViews", database: "analytics"), kind: .table, objectID: "565577053", owner: "dbo",
                                     estimatedRows: 120_448, totalSize: 8_617_984),
            columns: [
                RelationalColumnInfo(name: "ViewID", position: 1, type: bigint, isNullable: false, identity: .always, identitySeed: "1",
                                     identityIncrement: "1", isPrimaryKey: true),
                RelationalColumnInfo(name: "Path", position: 2, type: text(400), isNullable: false),
                RelationalColumnInfo(name: "ViewedAt", position: 3, type: type("datetime2(3)", .timestamp), isNullable: false),
            ],
            constraints: [RelationalConstraint(name: "PK_PageViews", kind: .primaryKey, columns: ["ViewID"], index: "PK_PageViews")])
    }

    // MARK: Scripts

    private static var scripts: [String: String] {
        func create(_ target: RelationalDefinitionTarget) -> String { scriptKey(.create, target) }
        return [
            create(.object(ref("dbo", "Customers"), .table)): """
                CREATE TABLE [dbo].[Customers] (
                    [CustomerID] int IDENTITY(1,1) NOT NULL,
                    [Name] nvarchar(100) NOT NULL,
                    [Email] nvarchar(254) NULL,
                    [City] nvarchar(60) NULL,
                    [CreatedAt] datetime2(7) NOT NULL CONSTRAINT [DF_Customers_CreatedAt] DEFAULT (sysutcdatetime()),
                    [RowVersion] rowversion NOT NULL,
                    CONSTRAINT [PK_Customers] PRIMARY KEY CLUSTERED ([CustomerID]),
                    CONSTRAINT [UQ_Customers_Email] UNIQUE NONCLUSTERED ([Email])
                );

                """,
            create(.object(ref("dbo", "Orders"), .table)): """
                CREATE TABLE [dbo].[Orders] (
                    [OrderID] int IDENTITY(1,1) NOT NULL,
                    [CustomerID] int NOT NULL,
                    [OrderedAt] datetime2(7) NOT NULL CONSTRAINT [DF_Orders_OrderedAt] DEFAULT (sysutcdatetime()),
                    [Status] nvarchar(20) NOT NULL CONSTRAINT [DF_Orders_Status] DEFAULT (N'new'),
                    [Total] decimal(10,2) NOT NULL CONSTRAINT [DF_Orders_Total] DEFAULT ((0)),
                    [Note] nvarchar(max) NULL,
                    CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED ([OrderID]),
                    CONSTRAINT [FK_Orders_Customers] FOREIGN KEY ([CustomerID]) REFERENCES [dbo].[Customers] ([CustomerID]),
                    CONSTRAINT [CK_Orders_Total] CHECK ([Total]>=(0))
                );

                """,
            create(.object(ref("dbo", "ActiveCustomers"), .view)): """
                CREATE VIEW [dbo].[ActiveCustomers]
                AS
                SELECT c.CustomerID, c.Name, c.Email
                FROM dbo.Customers AS c
                WHERE EXISTS (SELECT 1 FROM dbo.Orders AS o WHERE o.CustomerID = c.CustomerID);

                """,
        ]
    }

    // MARK: Runs

    private static var runs: [String: [RelationalEvent]] {
        var runs: [String: [RelationalEvent]] = [
            "SELECT 1": value("1", int),
            "PRINT 'Hello from the sample server'": [.message(RelationalMessage(severity: .info, number: 0, state: 1, level: 0, message: "Hello from the sample server"))],
            "RAISERROR('Something went wrong', 16, 1)": [.message(RelationalMessage(severity: .error, code: "50000", number: 50_000, state: 1, level: 16,
                                                                                      message: "Something went wrong", line: 1))],
            "SELECT 1/0": [.message(RelationalMessage(severity: .error, code: "8134", number: 8_134, state: 1, level: 16,
                                                      message: "Divide by zero error encountered.", line: 1))],
            "WAITFOR DELAY '00:00:05'": [],
            "WAITFOR DELAY '00:00:30'": [],
        ]
        for begin in ["BEGIN TRANSACTION", "BEGIN TRAN"] { runs[begin] = [.transactionStatus(.inTransaction)] }
        for end in ["COMMIT", "COMMIT TRANSACTION", "COMMIT TRAN", "ROLLBACK", "ROLLBACK TRANSACTION", "ROLLBACK TRAN"] {
            runs[end] = [.transactionStatus(.idle)]
        }
        for name in ["master", "model", "msdb", "tempdb", "pugshop", "analytics"] {
            let events: [RelationalEvent] = [.message(RelationalMessage(severity: .info, number: 5_701, state: 2, level: 0,
                                                                       message: "Changed database context to '\(name)'.")), .databaseChanged(name)]
            runs["USE \(name)"] = events
            runs["USE [\(name)]"] = events
        }
        return runs
    }

    /// What the server says about itself, its session and its database, as SQL Server does.
    private static let respond: @Sendable (SampleSQLServerRequest) -> [RelationalEvent]? = { request in
        switch request.key {
        case "select @@version":
            let server = request.server
            let text = server.isAzureSQLDatabase
                ? "Microsoft SQL Azure (RTM) - \(server.productVersion)\n\tCopyright (C) 2026 Microsoft Corporation\n"
                : "Microsoft SQL Server 2022 (RTM-\(server.updateLevel ?? "GDR")) - \(server.productVersion) (X64)\n\t\(server.edition) on Linux (Ubuntu 22.04.5 LTS) <X64>"
            return SampleSQLServerData.value(text, RelationalColumnType(name: "nvarchar(300)", category: .text))
        case "select db_name()":
            return SampleSQLServerData.value(request.database, RelationalColumnType(name: "nvarchar(128)", category: .text))
        case "select @@spid":
            return SampleSQLServerData.value(String(request.processID), RelationalColumnType(name: "smallint", category: .integer))
        case "select suser_sname()":
            return SampleSQLServerData.value(request.server.login, RelationalColumnType(name: "nvarchar(128)", category: .text))
        default:
            return nil
        }
    }
}
#endif
