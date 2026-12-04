import Foundation
import Testing
@testable import PuggleDBKit

/// A table tab’s changes as T-SQL: by key or optimistically by the whole row, with OUTPUT, IDENTITY_INSERT and the
/// conversions SQL Server’s own would get wrong; and rows as multi-row INSERTs.
@Suite("SQL Server row changes", .timeLimit(.minutes(1)))
struct SQLServerRowChangeTests {
    private let dialect = SQLServerDialect(server: nil)
    private static let keyNotFound = "IF @@ROWCOUNT <> 1 THROW 50000, N'The row to change wasn’t found by its key: it may have been deleted, or its key changed, "
        + "since it was read. Nothing was saved.', 1;"

    private func statements(_ changes: RelationalRowChanges, _ details: RelationalTableDetails = SQLServerQueryTables.ordersDetails(),
                            literals: Bool = false) throws -> [(sql: String, parameters: [RelationalParameter])] {
        try dialect.rowChangeStatements(changes, table: details, literals: literals)
    }

    private static func key(_ values: [ScalarName: String?]) -> RelationalRowChanges.RowKey {
        RelationalRowChanges.RowKey(values: values)
    }

    @Test("An update sets its columns by parameter, returns the row with OUTPUT and checks it changed one row: catches an edit that silently changes nothing")
    func updateByKey() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["name": "Pug", "total": nil]])
        let result = try statements(changes)
        #expect(result.count == 1)
        #expect(result[0].sql == "UPDATE [dbo].[Orders] SET [name] = @p1, [total] = NULL OUTPUT inserted.* WHERE [id] = @p2;\n" + Self.keyNotFound)
        #expect(result[0].parameters.map(\.name) == ["@p1", "@p2"] && result[0].parameters.map(\.value) == ["Pug", "7"])
        #expect(result[0].parameters.allSatisfy { $0.type?.name == "nvarchar(max)" })
    }

    @Test("Of two columns whose names differ only in how an accent is written, which a binary collation keeps apart, both edits of one row are written, each to its own column and converted as its own type, and so are both in a new row; rows of a table without a key whose values differ that way are two rows: catches one edit dropped, or written to the other column")
    func accentTwinColumns() throws {
        let (composed, decomposed) = ("Caf" + EquivalentNames.composed, "Caf" + EquivalentNames.decomposed)
        let details = RelationalTableDetails(object: RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: "Twins"), kind: .table), columns: [
            RelationalColumnInfo(name: "id", position: 1, type: SQLServerQueryTypes.int, isNullable: false, isPrimaryKey: true),
            RelationalColumnInfo(name: composed, position: 2, type: SQLServerQueryTypes.nvarchar),
            RelationalColumnInfo(name: decomposed, position: 3, type: SQLServerQueryTypes.varbinary),
        ], constraints: [RelationalConstraint(name: "PK_Twins", kind: .primaryKey, columns: ["id"])])
        let update = try statements(RelationalRowChanges(updates: [Self.key(["id": "7"]): [ScalarName(decomposed): "0x01", ScalarName(composed): "a"]]), details)
        #expect(EquivalentNames.bytes(update.map(\.sql)) == EquivalentNames.bytes([
            "UPDATE [dbo].[Twins] SET [\(composed)] = @p1, [\(decomposed)] = CONVERT(varbinary(max), @p2, 1) OUTPUT inserted.* WHERE [id] = @p3;\n"
                + Self.keyNotFound,
        ]))
        #expect(update.first?.parameters.map(\.value) == ["a", "0x01", "7"])
        let insert = try statements(RelationalRowChanges(inserts: [[ScalarName(decomposed): "0x01", ScalarName(composed): "a"]]), details)
        #expect(EquivalentNames.bytes(insert.map(\.sql)) == EquivalentNames.bytes([
            "INSERT INTO [dbo].[Twins] ([\(composed)], [\(decomposed)]) OUTPUT inserted.* VALUES (@p1, CONVERT(varbinary(max), @p2, 1));",
        ]))
        #expect(insert.first?.parameters.map(\.value) == ["a", "0x01"])
        // Rows of a table without a key whose values differ only in how an accent is written: two rows, the smaller bytes first.
        let keyless = SQLServerQueryTables.ordersDetails(primaryKey: false)
        let deletes = try statements(RelationalRowChanges(deletes: [Self.key(["name": .some(composed)]), Self.key(["name": .some(decomposed)])]), keyless)
        #expect(deletes.count == 2)
        #expect(EquivalentNames.bytes(deletes.compactMap { $0.parameters.first?.value }) == EquivalentNames.bytes([decomposed, composed]))
    }

    @Test("Binary and datetime values are converted where SQL Server’s own conversion goes wrong: catches 0x… stored as its characters and dates read day-first")
    func conversions() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["data": "0x0A0B", "created": "2024-05-08 12:35:29.123"]])
        let sql = try statements(changes)[0].sql
        #expect(sql.hasPrefix("UPDATE [dbo].[Orders] SET [created] = CAST(CAST(@p1 AS datetime2(7)) AS datetime), [data] = CONVERT(varbinary(max), @p2, 1) "))
        let preview = try statements(changes, literals: true)[0].sql
        #expect(preview.hasPrefix("UPDATE [dbo].[Orders] SET [created] = N'2024-05-08T12:35:29.123', [data] = 0x0A0B OUTPUT inserted.* WHERE [id] = 7;\n"))
    }

    @Test("Columns the server writes are never set, and an update of only those is dropped: catches an UPDATE of a computed column the server refuses")
    func serverWrittenColumns() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "7"]): ["rv": "0x01", "doubled": "4", "id": "8"],
                                                     Self.key(["id": "9"]): ["name": "x", "doubled": "4"]])
        let result = try statements(changes)
        #expect(result.count == 1 && result[0].sql.hasPrefix("UPDATE [dbo].[Orders] SET [name] = @p1 OUTPUT inserted.* WHERE [id] = @p2;"))
    }

    @Test("Deletes go first, then updates, then inserts, each key in a steady order: catches an insert colliding with a row deleted in the same save")
    func order() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "2"]): ["name": "b"]], inserts: [["name": "c"]], deletes: [Self.key(["id": "3"]), Self.key(["id": "1"])])
        let result = try statements(changes)
        #expect(result.map { $0.sql.prefix(6) } == ["DELETE", "DELETE", "UPDATE", "INSERT"])
        #expect(result[0].parameters.first?.value == "1" && result[1].parameters.first?.value == "3")
        #expect(result[0].sql == "DELETE FROM [dbo].[Orders] WHERE [id] = @p1;\nIF @@ROWCOUNT <> 1 THROW 50000, N'The row to delete wasn’t found by its key: "
            + "it may have been deleted, or its key changed, since it was read. Nothing was saved.', 1;")
    }

    @Test("Inserts leave out defaults, computed, row version and server-numbered columns, and DEFAULT VALUES when nothing’s left: catches an INSERT the server refuses")
    func inserts() throws {
        let changes = RelationalRowChanges(inserts: [["name": "a", "total": "5", "rv": nil, "doubled": "1", "id": nil, "created": "x"], [:]],
                                           insertDefaults: [["created"], []])
        let result = try statements(changes)
        #expect(result[0].sql == "INSERT INTO [dbo].[Orders] ([name], [total]) OUTPUT inserted.* VALUES (@p1, @p2);")
        #expect(result[0].parameters.map(\.value) == ["a", "5"])
        #expect(result[1].sql == "INSERT INTO [dbo].[Orders] OUTPUT inserted.* DEFAULT VALUES;" && result[1].parameters.isEmpty)
    }

    @Test("An identity column given a value is written with IDENTITY_INSERT, turned off whatever happens: catches IDENTITY_INSERT left on after a failed insert")
    func identityInsert() throws {
        let result = try statements(RelationalRowChanges(inserts: [["id": "42", "name": "a"]]))
        #expect(result[0].sql == """
            SET IDENTITY_INSERT [dbo].[Orders] ON;
            BEGIN TRY
                INSERT INTO [dbo].[Orders] ([id], [name]) OUTPUT inserted.* VALUES (@p1, @p2);
            END TRY
            BEGIN CATCH
                SET IDENTITY_INSERT [dbo].[Orders] OFF;
                THROW;
            END CATCH;
            SET IDENTITY_INSERT [dbo].[Orders] OFF;
            """)
    }

    @Test("A table without a key is changed by every comparable column the row holds, NULLs as IS NULL: catches an update of every row that looks alike")
    func withoutKey() throws {
        let details = SQLServerQueryTables.ordersDetails(primaryKey: false)
        let row = Self.key(["id": "7", "name": nil, "code": "AB", "notes": "long text", "spec": "<a/>", "data": "0x01", "created": "2024-05-08 12:00:00"])
        let result = try statements(RelationalRowChanges(updates: [row: ["total": "3"]]), details)
        #expect(result[0].sql == "UPDATE [dbo].[Orders] SET [total] = @p1 OUTPUT inserted.* WHERE [id] = @p2 AND [name] IS NULL AND [code] = CAST(@p3 AS varchar(max)) "
            + "AND [created] = CAST(CAST(@p4 AS datetime2(7)) AS datetime) AND [data] = CONVERT(varbinary(max), @p5, 1);\n"
            + "IF @@ROWCOUNT <> 1 THROW 50000, N'The row to change wasn’t found exactly as it was read, or more than one row matched it: it may have been "
            + "changed since it was read. Nothing was saved.', 1;")
        #expect(result[0].parameters.map(\.value) == ["3", "7", "AB", "2024-05-08 12:00:00", "0x01"])
        // Without any column to compare, the row can only be added to, never changed.
        #expect(throws: DatabaseError.self) {
            try statements(RelationalRowChanges(deletes: [Self.key(["notes": "x", "spec": "<a/>"])]), details)
        }
        // Inserts need nothing to find rows by.
        #expect(try statements(RelationalRowChanges(inserts: [["name": "a"]]), details).count == 1)
    }

    @Test("A key without a value fails with a sentence, and a NULL key is IS NULL: catches = NULL, which finds nothing")
    func keys() throws {
        #expect(throws: DatabaseError.self) { try statements(RelationalRowChanges(deletes: [Self.key(["name": "a"])])) }
        var details = SQLServerQueryTables.ordersDetails()
        details.constraints = [RelationalConstraint(name: "UQ", kind: .unique, columns: ["code"])]
        details.columns[2].isNullable = false
        let result = try statements(RelationalRowChanges(deletes: [Self.key(["code": nil])]), details)
        #expect(result[0].sql.hasPrefix("DELETE FROM [dbo].[Orders] WHERE [code] IS NULL;"))
    }

    @Test("With enabled triggers, OUTPUT is left out and the row read back by its key or new identity: catches SQL Server refusing OUTPUT on a table with triggers")
    func triggers() throws {
        let details = SQLServerQueryTables.ordersDetails(triggers: [RelationalTrigger(name: "trg", timing: "AFTER", events: ["UPDATE"])])
        let result = try statements(RelationalRowChanges(updates: [Self.key(["id": "7"]): ["name": "b"]], inserts: [["name": "a"]]), details)
        #expect(result[0].sql == "UPDATE [dbo].[Orders] SET [name] = @p1 WHERE [id] = @p2;\n" + Self.keyNotFound
            + "\nSELECT * FROM [dbo].[Orders] WHERE [id] = @p3;")
        #expect(result[0].parameters.map(\.value) == ["b", "7", "7"])
        #expect(result[1].sql == "INSERT INTO [dbo].[Orders] ([name]) VALUES (@p1);\nSELECT * FROM [dbo].[Orders] WHERE [id] = SCOPE_IDENTITY();")
        let disabled = SQLServerQueryTables.ordersDetails(triggers: [RelationalTrigger(name: "trg", isEnabled: false)])
        #expect(try statements(RelationalRowChanges(inserts: [["name": "a"]]), disabled)[0].sql.contains("OUTPUT inserted.*"))
    }

    @Test("Literals for a preview are bare for numbers and bit, N'…' for text, plain for ASCII varchar keys: catches a preview that runs differently from the real thing")
    func previewLiterals() throws {
        var details = SQLServerQueryTables.ordersDetails(primaryKey: false)
        details.columns.append(RelationalColumnInfo(name: "flag", position: 11, type: SQLServerQueryTypes.bit))
        let row = Self.key(["code": "A'B", "flag": "true"])
        let sql = try statements(RelationalRowChanges(updates: [row: ["name": "it's", "total": "1.50"]]), details, literals: true)[0].sql
        #expect(sql.hasPrefix("UPDATE [dbo].[Orders] SET [name] = N'it''s', [total] = 1.50 OUTPUT inserted.* WHERE [code] = 'A''B' AND [flag] = 1;\n"))
    }

    @Test("XML loses its declaration, whose encoding the Unicode text would contradict: catches an edit refused as unable to switch the encoding")
    func xmlDeclaration() throws {
        let changes = RelationalRowChanges(updates: [Self.key(["id": "1"]): ["spec": "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<a>é</a>"]])
        #expect(try statements(changes)[0].parameters.first?.value == "<a>é</a>")
        #expect(try statements(changes, literals: true)[0].sql.contains("[spec] = N'<a>é</a>'"))
        #expect(SQLServerRowChangeStatements.Values.withoutXMLDeclaration("<a/>") == "<a/>")
    }

    @Test("Spatial text with an SRID is read with STGeomFromText: catches a geography stored with the wrong SRID")
    func spatial() throws {
        var details = SQLServerQueryTables.ordersDetails()
        details.columns.append(RelationalColumnInfo(name: "place", position: 11, type: SQLServerQueryTypes.geography))
        let changes = RelationalRowChanges(updates: [Self.key(["id": "1"]): ["place": "SRID=4326;POINT (1 2)"]])
        let result = try statements(changes, details)
        #expect(result[0].sql.hasPrefix("UPDATE [dbo].[Orders] SET [place] = geography::STGeomFromText(@p1, 4326) "))
        #expect(result[0].parameters.first?.value == "POINT (1 2)")
        #expect(try statements(changes, details, literals: true)[0].sql.contains("geography::STGeomFromText(N'POINT (1 2)', 4326)"))
    }

    // MARK: INSERT statements

    @Test("Rows become multi-row INSERTs of at most 1,000 rows, row versions left out, values as literals: catches a VALUES list SQL Server refuses")
    func insertStatements() {
        let columns = [RelationalColumn(name: "id", type: SQLServerQueryTypes.int), RelationalColumn(name: "name", type: SQLServerQueryTypes.nvarchar),
                       RelationalColumn(name: "rv", type: SQLServerQueryTypes.rowversion), RelationalColumn(name: "created", type: SQLServerQueryTypes.datetime),
                       RelationalColumn(name: "data", type: SQLServerQueryTypes.varbinary)]
        let rows: [RelationalRow] = [["1", "it's", "0x01", "2024-05-08 12:00:00", "0xFF"], ["2", nil, "0x02", nil, nil], ["3"]]
        let statements = dialect.insertStatements(into: SQLServerQueryTables.orders, columns: columns, rows: rows, rowsPerStatement: 2)
        #expect(statements == [
            "INSERT INTO [dbo].[Orders] ([id], [name], [created], [data]) VALUES\n    (1, N'it''s', N'2024-05-08T12:00:00', 0xFF),\n    (2, NULL, NULL, NULL);",
            "INSERT INTO [dbo].[Orders] ([id], [name], [created], [data]) VALUES\n    (3, NULL, NULL, NULL);",
        ])
        let many = dialect.insertStatements(into: SQLServerQueryTables.orders, columns: [columns[0]], rows: (1...1001).map { [String($0)] }, rowsPerStatement: 5000)
        #expect(many.count == 2 && many[1] == "INSERT INTO [dbo].[Orders] ([id]) VALUES\n    (1001);")
        #expect(dialect.insertStatements(into: SQLServerQueryTables.orders, columns: [columns[2]], rows: [["0x01"]], rowsPerStatement: 10)
            == ["INSERT INTO [dbo].[Orders] DEFAULT VALUES;"])
    }

    @Test("Transactions roll back only when one is open: catches a rollback error after the server already rolled back")
    func transactionVerbs() {
        #expect(dialect.transactionVerbs.begin == "BEGIN TRANSACTION" && dialect.transactionVerbs.commit == "COMMIT TRANSACTION")
        #expect(dialect.transactionVerbs.rollback == "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION")
    }
}
