import Foundation
import Testing
@testable import PuggleDBKit

/// Copies of SQL tables between relational sessions of one kind: definitions as drafts the target’s dialect writes,
/// rows streamed with INSERTs or bulk loads, keys and indexes after the rows, foreign keys last.
@Suite("Relational table copies", .timeLimit(.minutes(1)))
struct RelationalTableCopyTests {
    private static let orders = RelationalTransferTest.orders
    private static let customers = RelationalTransferTest.customers
    private static let archiveOrders = RelationalObjectRef(database: "archive", schema: "dbo", name: "orders")
    private static let archiveCustomers = RelationalObjectRef(database: "archive", schema: "dbo", name: "customers")

    /// The source: `orders` and `customers` in shop.dbo, with rows.
    private static func source(stopping stop: TransferStopSignal? = nil, kind: DatabaseKind = .sqlServer) -> ScriptedRelationalSession {
        let dialect = TransferTestDialect()
        dialect.tables.add(RelationalTransferTest.ordersTable(), rows: 1)
        dialect.tables.add(RelationalTransferTest.customersTable(), rows: 2)
        return RelationalTransferTest.session(dialect: dialect, kind: kind) { sql, _ in
            if sql.hasPrefix("SELECT IDENTITY OF") { return Scripted.resultSet(["server", "object"], [["srv", "42"]]) }
            if sql.hasSuffix("FROM [dbo].[customers]") {
                stop?.stop()
                return Scripted.resultSet(["id", "name"], [["1", "Ann"], ["2", "Bob"]])
            }
            if sql.hasSuffix("FROM [dbo].[orders]") { return Scripted.resultSet(["id", "customer_id", "total"], [["10", "1", "12.50"]]) }
            return nil
        }
    }

    /// A source of `orders` whose SELECT answers with the columns it names, as a server would, so a copy that writes some
    /// of them shows which values it wrote.
    private static func namedOrdersSource(kind: DatabaseKind) -> ScriptedRelationalSession {
        let dialect = TransferTestDialect()
        dialect.tables.add(RelationalTransferTest.ordersTable(), rows: 1)
        let row: [String: String] = ["id": "10", "customer_id": "1", "total": "12.50"]
        return RelationalTransferTest.session(dialect: dialect, kind: kind) { sql, _ in
            if sql.hasPrefix("SELECT IDENTITY OF") { return Scripted.resultSet(["server", "object"], [["srv", "42"]]) }
            guard sql.hasPrefix("SELECT "), let from = sql.range(of: " FROM [dbo].[orders]") else { return nil }
            let names = sql[sql.index(sql.startIndex, offsetBy: 7)..<from.lowerBound].components(separatedBy: ", ")
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }
            return Scripted.resultSet(names, [names.map { row[$0] }])
        }
    }

    /// The target: archive, holding `existing` already, answering with `respond` first.
    private static func target(_ existing: [RelationalTableDetails] = [], bulk: TransferTestBulkLoads? = nil, readOnly: Bool = false, kind: DatabaseKind = .sqlServer,
                               respond: @escaping @Sendable (String, String) throws -> [RelationalEvent]? = { _, _ in nil }) -> ScriptedRelationalSession {
        var dialect = TransferTestDialect()
        for details in existing { dialect.tables.add(details) }
        if let bulk {
            dialect.bulk = bulk
            dialect.capabilities.insert(.bulkLoad)
        }
        return RelationalTransferTest.session(dialect: dialect, isReadOnly: readOnly, kind: kind) { sql, database in
            if let events = try respond(sql, database) { return events }
            if sql.hasPrefix("SELECT IDENTITY OF") { return Scripted.resultSet(["server", "object"], [["other", "7"]]) }
            return nil
        }
    }

    /// What a target session ran, without the identity checks.
    private static func changes(_ session: ScriptedRelationalSession) -> [String] {
        session.sentSQL.filter { !$0.hasPrefix("SELECT IDENTITY OF") }
    }

    private static func copy(_ sources: [RelationalObjectRef] = [orders, customers], configure: (inout RelationalTableCopy) -> Void = { _ in }) -> RelationalTableCopy {
        var copy = RelationalTableCopy(sources: sources, targetDatabase: "archive", targetSchema: "dbo")
        copy.usesBulkLoad = false
        configure(&copy)
        return copy
    }

    @Test("Tables are made from their definitions, referenced ones first, rows copied with identity values kept, keys and indexes after the rows, foreign keys last: catches a copy that can’t be made or loses its keys")
    func newTables() async throws {
        let target = Self.target()
        let report = try await Self.copy().run(from: Self.source(), to: target)
        #expect(RelationalTransferTest.statements(target) == [
            "CREATE TABLE [dbo].[customers] ([id] int NOT NULL, [name] nvarchar(100) NULL)",
            "INSERT INTO [dbo].[customers] ([id], [name]) VALUES (1, N'Ann'), (2, N'Bob')",
            "ALTER TABLE [dbo].[customers] ADD CONSTRAINT [PK_customers] PRIMARY KEY ([id])",
            "CREATE TABLE [dbo].[orders] ([id] int IDENTITY(1,1) NOT NULL, [customer_id] int NULL, [total] decimal(10,2) DEFAULT ((0)) NULL, [doubled] AS ([total]*(2)))",
            "SET IDENTITY_INSERT [dbo].[orders] ON",
            "INSERT INTO [dbo].[orders] ([id], [customer_id], [total]) VALUES (10, 1, 12.50)",
            "SET IDENTITY_INSERT [dbo].[orders] OFF",
            "ALTER TABLE [dbo].[orders] ADD CONSTRAINT [PK_orders] PRIMARY KEY ([id])",
            "ALTER TABLE [dbo].[orders] ADD CONSTRAINT [CK_orders_total] CHECK (([total]>=(0)))",
            "CREATE INDEX [IX_orders_customer] ON [dbo].[orders] ([customer_id])",
        ])
        #expect(target.sentSQL.last == "ALTER TABLE [dbo].[orders] ADD CONSTRAINT [FK_orders_customers] FOREIGN KEY ([customer_id]) REFERENCES [dbo].[customers] ([id])")
        #expect(target.calls.filter(\.isDedicated).allSatisfy { $0.database == "archive" })
        #expect(target.sentSQL.filter { $0 == "BEGIN TRANSACTION" }.count == 2 && target.sentSQL.filter { $0 == "COMMIT TRANSACTION" }.count == 2)
        #expect(report.documents == 3 && report.parts.map(\.name) == ["archive.dbo.customers", "archive.dbo.orders"] && report.issues.isEmpty)
    }

    @Test("A copy under another name in the same schema names its keys and indexes for itself, leaving out foreign keys to tables it didn’t copy: catches names that clash with the original’s")
    func renamedCopy() async throws {
        let session = Self.source()
        let copy = RelationalTableCopy(sources: [Self.orders], targetDatabase: "shop", targetSchema: "dbo", renames: [Self.orders: "orders_copy"], usesBulkLoad: false)
        _ = try await copy.run(from: session, to: session)
        let statements = RelationalTransferTest.statements(session)
        #expect(statements.contains("ALTER TABLE [dbo].[orders_copy] ADD CONSTRAINT [PK_orders_copy] PRIMARY KEY ([id])"))
        #expect(statements.contains("ALTER TABLE [dbo].[orders_copy] ADD CONSTRAINT [CK_orders_copy_total] CHECK (([total]>=(0)))"))
        #expect(statements.contains("CREATE INDEX [IX_orders_copy_customer] ON [dbo].[orders_copy] ([customer_id])"))
        #expect(!session.sentSQL.contains { $0.contains("FOREIGN KEY") })
    }

    @Test("Bulk loads take the rows when the target has them, with identity columns only when their values are kept: catches a copy that renumbers rows or ignores the fast way")
    func bulk() async throws {
        let bulk = TransferTestBulkLoads()
        let target = Self.target(bulk: bulk)
        _ = try await Self.copy(configure: { $0.usesBulkLoad = true }).run(from: Self.source(), to: target)
        #expect(bulk.loads.map(\.table) == [Self.archiveCustomers, Self.archiveOrders])
        #expect(bulk.loads.map(\.columns) == [["id", "name"], ["id", "customer_id", "total"]] && bulk.rows.count == 3)
        #expect(!target.sentSQL.contains { $0.hasPrefix("INSERT") || $0.hasPrefix("SET IDENTITY_INSERT") })
        let renumbering = TransferTestBulkLoads()
        _ = try await Self.copy([Self.orders], configure: { $0.usesBulkLoad = true; $0.keepsIdentity = false }).run(from: Self.source(), to: Self.target(bulk: renumbering))
        #expect(renumbering.loads.map(\.columns) == [["customer_id", "total"]])
    }

    @Test("Identity columns the server always numbers keep their values where the target’s INSERTs can give them (SQL Server’s IDENTITY, PostgreSQL’s GENERATED ALWAYS), in new tables and in ones that are there: catches a copy that renumbers rows where it needn’t")
    func alwaysIdentityKept() async throws {
        let created = Self.target()
        let report = try await Self.copy([Self.orders]).run(from: Self.source(), to: created)
        #expect(RelationalTransferTest.statements(created).contains("INSERT INTO [dbo].[orders] ([id], [customer_id], [total]) VALUES (10, 1, 12.50)"))
        #expect(report.issues.isEmpty)
        let existing = RelationalTableDetails(object: RelationalObject(ref: Self.archiveOrders, kind: .table), columns: [
            RelationalTransferTest.column("id", RelationalTestTypes.int, position: 1, isNullable: false, identity: .always),
            RelationalTransferTest.column("total", RelationalTestTypes.decimal, position: 2),
        ])
        let filled = Self.target([existing], kind: .postgreSQL)
        _ = try await Self.copy([Self.orders]).run(from: Self.namedOrdersSource(kind: .postgreSQL), to: filled)
        #expect(RelationalTransferTest.statements(filled).contains("INSERT INTO [dbo].[orders] ([id], [total]) VALUES (10, 12.50)"))
        #expect(TransferTestDialect().transferWritesAlwaysIdentity && RelationalTransferKind(SQLServerDialect(server: nil)).writesAlwaysIdentity
            && RelationalTransferKind(MySQLDialect(server: nil)).writesAlwaysIdentity
            && RelationalTransferKind(SnowflakeDialect()).writesAlwaysIdentity && RelationalTransferKind(SQLiteDialect()).writesAlwaysIdentity)
    }

    @Test("Where the target’s INSERTs can’t give an always-numbered identity column values, as Amazon Redshift’s IDENTITY takes none, the copy leaves it out and says the server numbered it, keeping BY DEFAULT ones: catches a copy into Redshift that fails on every row")
    func alwaysIdentityNumbered() async throws {
        var dialect = TransferTestDialect()
        dialect.kind = .redshift
        dialect.identityInserts = false
        dialect.transferWritesAlwaysIdentity = false
        let existing = RelationalTableDetails(object: RelationalObject(ref: Self.archiveOrders, kind: .table), columns: [
            RelationalTransferTest.column("id", RelationalTestTypes.int, position: 1, isNullable: false, identity: .always),
            RelationalTransferTest.column("customer_id", RelationalTestTypes.int, position: 2, identity: .byDefault),
            RelationalTransferTest.column("total", RelationalTestTypes.decimal, position: 3),
        ])
        func target(_ tables: [RelationalTableDetails] = []) -> ScriptedRelationalSession {
            var copy = dialect
            copy.tables = TransferTestCatalog()
            for details in tables { copy.tables.add(details) }
            return RelationalTransferTest.session(dialect: copy, kind: .redshift)
        }
        let note = "Amazon Redshift numbers “id” itself and takes no values for it, so the copied rows got new ones."
        // A new table is made with the identity column, and its rows go in without it.
        let created = target()
        let report = try await Self.copy([Self.orders]).run(from: Self.namedOrdersSource(kind: .redshift), to: created)
        let statements = RelationalTransferTest.statements(created)
        #expect(statements.first?.hasPrefix("CREATE TABLE [dbo].[orders] ([id] int IDENTITY(1,1) NOT NULL") == true)
        #expect(statements.contains("INSERT INTO [dbo].[orders] ([customer_id], [total]) VALUES (1, 12.50)"))
        #expect(report.issues == [TransferIssue(location: "archive.dbo.orders", message: note)] && report.documents == 1)
        // A table that's there keeps its BY DEFAULT column's values.
        let filled = target([existing])
        let into = try await Self.copy([Self.orders]).run(from: Self.namedOrdersSource(kind: .redshift), to: filled)
        #expect(RelationalTransferTest.statements(filled) == ["INSERT INTO [dbo].[orders] ([customer_id], [total]) VALUES (1, 12.50)"])
        #expect(into.issues == [TransferIssue(location: "archive.dbo.orders", message: note)])
        // Without Keep Identity there's nothing to say, and nothing to say without rows either.
        let renumbered = try await Self.copy([Self.orders], configure: { $0.keepsIdentity = false }).run(from: Self.namedOrdersSource(kind: .redshift), to: target())
        #expect(renumbered.issues.isEmpty)
        let empty = try await Self.copy([Self.orders], configure: { $0.copiesRows = false }).run(from: Self.namedOrdersSource(kind: .redshift), to: target())
        #expect(empty.issues.isEmpty)
        #expect(RelationalCopyRunner.numberedNote(["id", "seq"], kind: .redshift)
            == "Amazon Redshift numbers “id” and “seq” itself and takes no values for them, so the copied rows got new ones.")
    }

    @Test("Rows go into a table that’s there by the columns both have, after emptying it when asked, deleting where truncating is refused: catches a copy that appends when it should replace rows")
    func existingTables() async throws {
        let existing = RelationalTableDetails(object: RelationalObject(ref: Self.archiveCustomers, kind: .table),
                                              columns: [RelationalTransferTest.column("id", RelationalTestTypes.int), RelationalTransferTest.column("note", RelationalTestTypes.nvarchar)])
        let appending = Self.target([existing])
        _ = try await Self.copy([Self.customers]).run(from: Self.source(), to: appending)
        #expect(RelationalTransferTest.statements(appending) == ["INSERT INTO [dbo].[customers] ([id]) VALUES (1), (2)"])
        let truncating = Self.target([existing]) { sql, _ in
            sql.hasPrefix("TRUNCATE") ? [.message(Scripted.error("Cannot truncate table because it is being referenced by a FOREIGN KEY constraint.", number: 4712))] : nil
        }
        _ = try await Self.copy([Self.customers], configure: { $0.existing = .truncate }).run(from: Self.source(), to: truncating)
        #expect(Array(Self.changes(truncating).prefix(2)) == ["TRUNCATE TABLE [dbo].[customers]", "DELETE FROM [dbo].[customers]"])
    }

    @Test("Replacing drops the table first and makes it again; one the server won’t drop is an issue and gets nothing: catches rows appended to a table that was meant to go")
    func replace() async throws {
        let existing = RelationalTableDetails(object: RelationalObject(ref: Self.archiveCustomers, kind: .table), columns: [RelationalTransferTest.column("id", RelationalTestTypes.int)])
        let target = Self.target([existing])
        _ = try await Self.copy([Self.customers], configure: { $0.existing = .replace }).run(from: Self.source(), to: target)
        #expect(Self.changes(target).first == "DROP TABLE [dbo].[customers]" && RelationalTransferTest.statements(target).first?.hasPrefix("CREATE TABLE [dbo].[customers]") == true)
        let refusing = Self.target([existing]) { sql, _ in
            sql.hasPrefix("DROP") ? [.message(Scripted.error("Could not drop object 'dbo.customers' because it is referenced by a FOREIGN KEY constraint.", number: 3726))] : nil
        }
        let report = try await Self.copy([Self.customers], configure: { $0.existing = .replace }).run(from: Self.source(), to: refusing)
        #expect(report.failed == 1 && report.issues.first?.message.hasSuffix("It wasn’t replaced.") == true && RelationalTransferTest.statements(refusing).isEmpty)
    }

    @Test("A view in the target’s place, or a missing table when the copy makes none, is an issue and the rest go on: catches rows sent into a view")
    func unusableTargets() async throws {
        let view = RelationalTableDetails(object: RelationalObject(ref: Self.archiveCustomers, kind: .view), columns: [RelationalTransferTest.column("id", RelationalTestTypes.int)])
        let report = try await Self.copy().run(from: Self.source(), to: Self.target([view]))
        #expect(report.issues.first == TransferIssue(location: "shop.dbo.customers",
                                                     message: "archive.dbo.customers is a view, so rows can’t be copied into it. Replace it, or choose another name."))
        #expect(report.documents == 1 && report.failed == 1)
        let none = try await Self.copy(configure: { $0.createsTables = false }).run(from: Self.source(), to: Self.target())
        #expect(none.issues.map(\.message) == ["archive.dbo.customers isn’t there, and the copy doesn’t create tables.",
                                              "archive.dbo.orders isn’t there, and the copy doesn’t create tables."])
    }

    @Test("A copy onto its own source, between kinds, into a read-only connection or with two tables under one name is refused before anything changes: catches a table copied onto itself")
    func refusals() async throws {
        let session = Self.source()
        await #expect(throws: TransferError.self) {
            _ = try await RelationalTableCopy(sources: [Self.orders], targetDatabase: "shop", targetSchema: "dbo").run(from: session, to: session)
        }
        await #expect(throws: DatabaseError.readOnly) { _ = try await Self.copy().run(from: Self.source(), to: Self.target(readOnly: true)) }
        await #expect(throws: TransferError.self) { _ = try await Self.copy().run(from: Self.source(), to: Self.target(kind: .postgreSQL)) }
        await #expect(throws: TransferError.self) {
            _ = try await Self.copy(configure: { $0.renames = [Self.customers: "orders"] }).run(from: Self.source(), to: Self.target())
        }
        _ = try await Self.copy([Self.customers]).run(from: Self.source(), to: Self.target(kind: .azureSQL))
    }

    @Test("A target the server says is the source itself, reached through another connection, is refused: catches a table that copies onto itself forever")
    func sameObjectAnotherWay() async throws {
        let existing = RelationalTableDetails(object: RelationalObject(ref: Self.archiveOrders, kind: .table), columns: [RelationalTransferTest.column("id", RelationalTestTypes.int)])
        let sameServer = Self.target([existing]) { sql, _ in sql.hasPrefix("SELECT IDENTITY OF") ? Scripted.resultSet(["server", "object"], [["srv", "42"]]) : nil }
        await #expect(throws: TransferError.self) { _ = try await Self.copy([Self.orders]).run(from: Self.source(), to: sameServer) }
        _ = try await Self.copy([Self.orders]).run(from: Self.source(), to: Self.target([existing]))
    }

    @Test("A table the target refuses is an issue, rolled back, and the next table goes on; a refused index is an issue and its table is kept: catches one failure ending the whole copy")
    func failures() async throws {
        let target = Self.target { sql, _ in
            if sql.hasPrefix("CREATE TABLE [dbo].[customers]") { return [.message(Scripted.error("There is already an object named 'customers' in the database.", number: 2714))] }
            if sql.hasPrefix("CREATE INDEX") { return [.message(Scripted.error("Index creation failed.", number: 1913))] }
            return nil
        }
        let report = try await Self.copy().run(from: Self.source(), to: target)
        #expect(report.issues == [
            TransferIssue(location: "shop.dbo.customers", message: "There is already an object named 'customers' in the database."),
            TransferIssue(location: "archive.dbo.orders", message: "The index “IX_orders_customer” wasn’t made: Index creation failed."),
        ])
        #expect(target.sentSQL.contains("ROLLBACK TRANSACTION") && target.sentSQL.filter { $0 == "COMMIT TRANSACTION" }.count == 1)
        #expect(report.documents == 1 && report.parts.map(\.failed) == [1, 0] && !target.sentSQL.contains { $0.contains("FOREIGN KEY") })
    }

    @Test("A stop ends the copy after the batch in hand, keeping its rows, and adds no foreign keys: catches a stop that loses rows or leaves a dangling key")
    func stop() async throws {
        let stop = TransferStopSignal()
        let target = Self.target()
        let report = try await Self.copy(configure: { $0.batchSize = 1 }).run(from: Self.source(stopping: stop), to: target, stop: stop)
        #expect(report.wasStopped && report.documents == 1 && report.parts.count == 1)
        #expect(RelationalTransferTest.statements(target).filter { $0.hasPrefix("INSERT") } == ["INSERT INTO [dbo].[customers] ([id], [name]) VALUES (1, N'Ann')"])
        #expect(target.sentSQL.contains("COMMIT TRANSACTION") && !target.sentSQL.contains { $0.contains("FOREIGN KEY") })
    }

    @Test("A sequence or a missing source is an issue, not a table: catches a copy that fails on something it can’t copy")
    func unusableSources() async throws {
        let source = Self.source()
        (source.dialect as? TransferTestDialect)?.tables.add(RelationalTableDetails(object: RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: "seq"),
                                                                                                            kind: .sequence), columns: []))
        let report = try await Self.copy([RelationalObjectRef(database: "shop", schema: "dbo", name: "seq"), RelationalObjectRef(database: "shop", schema: "dbo", name: "gone")])
            .run(from: source, to: Self.target())
        #expect(report.issues.map(\.message) == ["A sequence isn’t a table, so it wasn’t copied.", "Invalid object name 'gone'."])
    }

    @Test("Definitions keep a constraint’s own name and drop one the server made up, and know a made-up name when they see one: catches DF__orders__… names clashing in a copy")
    func definitionNames() {
        #expect(RelationalTableDefinition.isServerNamed("DF__orders__total__3B75D760"))
        #expect(RelationalTableDefinition.isServerNamed("PK__orders__3213E83F1A2B3C4D"))
        #expect(!RelationalTableDefinition.isServerNamed("PK_orders") && !RelationalTableDefinition.isServerNamed("orders_pkey"))
        #expect(RelationalTransferNames.renamed("FK_order_lines_orders", from: "order_lines", to: "lines_2026", maxLength: 128) == "FK_lines_2026_orders")
        #expect(RelationalTransferNames.renamed("pk_1", from: "orders", to: "orders_copy", maxLength: 128) == "pk_1_orders_copy")
        #expect(RelationalTransferNames.renamed("PK_data", from: "a", to: "b", maxLength: 128) == "PK_data_b")
        #expect(RelationalTransferNames.renamed(String(repeating: "x", count: 10) + "_orders", from: "orders", to: "orders_copy", maxLength: 12) == "xxxxxxxxxx_o")
    }
}
