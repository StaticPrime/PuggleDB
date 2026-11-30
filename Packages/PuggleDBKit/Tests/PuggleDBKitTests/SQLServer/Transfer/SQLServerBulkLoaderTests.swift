import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s bulk loader for the shared transfers, and what SQL Server’s dialect adds to them.
@Suite("SQL Server bulk loads", .timeLimit(.minutes(1)))
struct SQLServerBulkLoaderTests {
    private static let table = RelationalObjectRef(database: "shop", schema: "dbo", name: "orders")

    private static func column(_ name: String, _ type: String, category: RelationalValueCategory = .text, isNullable: Bool = true,
                               identity: RelationalColumnInfo.Identity = .none, collation: String? = nil, computed: String? = nil,
                               rowVersion: Bool = false) -> RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: 1, type: RelationalColumnType(name: type, category: category), isNullable: isNullable, identity: identity,
                             computedExpression: computed, isRowVersion: rowVersion, collation: collation)
    }

    @Test("Rows go to the connection’s bulk load with each column’s T-SQL type, nullability and collation, behaving as INSERTs would: catches a load that skips constraints or turns NULL into defaults")
    func load() async throws {
        let connection = RecordingSQLServerConnection()
        let columns = [Self.column("name", "nvarchar(40)", collation: "Latin1_General_100_CI_AS_SC_UTF8"), Self.column("total", "decimal(10,2)", category: .decimal, isNullable: false)]
        let rows: [RelationalRow] = [["Ann", "12.50"], [nil, "0.00"]]
        let count = try await SQLServerBulkLoader().load(RelationalRowChannel.stream(of: rows, batchSize: 1), into: Self.table, columns: columns, on: connection)
        let load = try #require(connection.loads.first)
        #expect(count == 2 && load.rows == rows && load.table == Self.table)
        #expect(load.columns == [SQLServerBulkColumn(name: "name", typeName: "nvarchar(40)", isNullable: true, collation: "Latin1_General_100_CI_AS_SC_UTF8"),
                                 SQLServerBulkColumn(name: "total", typeName: "decimal(10,2)", isNullable: false)])
        #expect(load.options == SQLServerBulkLoadOptions(tableLock: false, checkConstraints: true, fireTriggers: true, keepNulls: true, keepIdentity: false, batchSize: nil))
    }

    @Test("An identity column among the columns keeps the rows’ values: catches copied rows renumbered, breaking the foreign keys that point at them")
    func keepsIdentity() async throws {
        let connection = RecordingSQLServerConnection()
        let columns = [Self.column("id", "int", category: .integer, isNullable: false, identity: .always), Self.column("name", "nvarchar(40)")]
        _ = try await SQLServerDialect(server: nil).load(RelationalRowChannel.stream(of: [["7", "Ann"]], batchSize: 10), into: Self.table, columns: columns, on: connection)
        #expect(connection.loads.first?.options.keepIdentity == true)
    }

    @Test("Columns a bulk load can’t write, and types it leaves to INSERTs, are refused before anything is sent: catches a load that fails halfway on a geography column")
    func refusals() async throws {
        let loader = SQLServerBulkLoader()
        #expect(loader.refusal(for: [Self.column("doubled", "decimal(10,2)", computed: "([total]*(2))")])
            == "“doubled” is a computed column, which a bulk load can’t write.")
        #expect(loader.refusal(for: [Self.column("version", "rowversion", category: .binary, rowVersion: true)]) == "“version” is a row version column, which a bulk load can’t write.")
        #expect(loader.refusal(for: [Self.column("where", "geography", category: .spatial)])
            == "“where” holds geography values, which PuggleDB writes with INSERT statements rather than a bulk load.")
        #expect(loader.refusal(for: [Self.column("node", "hierarchyid", category: .hierarchy)]) != nil)
        #expect(loader.refusal(for: [Self.column("any", "sql_variant", category: .other)]) != nil)
        #expect(loader.refusal(for: [Self.column("doc", "xml", category: .xml), Self.column("name", "nvarchar(max)")]) == nil)
        let connection = RecordingSQLServerConnection()
        await #expect(throws: TransferError.self) {
            _ = try await loader.load(RelationalRowChannel.stream(of: [["POINT(1 2)"]], batchSize: 1), into: Self.table,
                                      columns: [Self.column("where", "geography", category: .spatial)], on: connection)
        }
        #expect(connection.loads.isEmpty)
    }

    @Test("A connection that isn’t SQL Server’s can’t bulk-load, and the server’s refusal comes back as it is: catches a load sent to the wrong kind or an error swallowed")
    func connections() async throws {
        await #expect(throws: TransferError.self) {
            _ = try await SQLServerBulkLoader().load(RelationalRowChannel.stream(of: [["1"]], batchSize: 1), into: Self.table, columns: [Self.column("n", "int")],
                                                     on: ScriptedRelationalConnection(database: "shop") { _, _, _ in [] })
        }
        let refusing = RecordingSQLServerConnection(failing: RelationalStatementError(Scripted.error("Violation of PRIMARY KEY constraint.", number: 2627)))
        await #expect(throws: RelationalStatementError.self) {
            _ = try await SQLServerBulkLoader().load(RelationalRowChannel.stream(of: [["1"]], batchSize: 1), into: Self.table, columns: [Self.column("n", "int")], on: refusing)
        }
    }

    @Test("Every SQL Server session has the bulk loader through its dialect, which the transfers find and ask first: catches imports into SQL Server that never use the fast way")
    func foundThroughTheDialect() {
        let session = ScriptedRelationalSession { _, _, _ in [] }
        let loader = RelationalTransferKind.bulkLoader(for: session)
        #expect(loader != nil)
        #expect(loader?.transferRefusal(for: [Self.column("where", "geography", category: .spatial)]) != nil)
        #expect(loader?.transferRefusal(for: [Self.column("n", "int", category: .integer)]) == nil)
    }

    @Test("SQL Server’s identity insert, batch separator and object identity are written with names quoted and literals escaped: catches a table named o'brien]s breaking the statements")
    func dialectAdditions() throws {
        let dialect = SQLServerDialect(server: nil)
        let odd = RelationalObjectRef(database: "shop", schema: "sales", name: "o'brien]s")
        let statements = dialect.transferIdentityInsert(for: odd)
        #expect(statements.enable == ["SET IDENTITY_INSERT [sales].[o'brien]]s] ON"] && statements.disable == ["SET IDENTITY_INSERT [sales].[o'brien]]s] OFF"])
        let identity = try #require(dialect.transferIdentitySQL(for: odd))
        #expect(identity.contains("OBJECT_ID(N'[sales].[o''brien]]s]')") && identity.contains("SERVERPROPERTY('ServerName')"))
        #expect(dialect.transferBatchSeparator == "GO" && dialect.transferFractionDigits == 7)
        #expect(SQLServerBulkLoader.baseTypeName("sys.geography") == "geography" && SQLServerBulkLoader.baseTypeName("NVARCHAR(40)") == "nvarchar")
    }
}
