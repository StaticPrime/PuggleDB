import Foundation
import Testing
@testable import PuggleDBKit

/// Snowflake's part of the shared transfers: types for imports, array-binding loads, copies inside an account, lock waits.
@Suite("Snowflake transfers")
struct SnowflakeTransferTests {
    typealias Server = SnowflakeScriptedServer

    static let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")

    static func column(_ name: String, _ type: String, at position: Int) -> RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: position, type: SnowflakeColumnTypes.columnType(type))
    }

    @Test("What an import finds becomes Snowflake's types; other kinds' guesses map onto NUMBER, FLOAT, timestamps and VARIANT")
    func typeNames() {
        let dialect = SnowflakeDialect()
        let names = [RelationalImportGuess.boolean, .integer, .bigInteger, .decimal(precision: 12, scale: 2), .decimal(precision: 40, scale: 2),
                     .decimal(precision: 38, scale: 38), .floatingPoint, .date, .timestamp(fractionDigits: 3), .timestampWithTimeZone(fractionDigits: 12),
                     .uuid, .json, .text(length: 20)].map(dialect.transferTypeName)
        #expect(names == ["BOOLEAN", "NUMBER(38,0)", "NUMBER(38,0)", "NUMBER(12,2)", "VARCHAR", "NUMBER(38,37)", "FLOAT", "DATE", "TIMESTAMP_NTZ(3)",
                          "TIMESTAMP_TZ(9)", "VARCHAR(36)", "VARIANT", "VARCHAR"])
        #expect(dialect.transferFractionDigits == 9 && dialect.transferBatchSeparator == nil)
        #expect(dialect.transferIdentityInsert(for: Self.orders) == ([], []))
        #expect(dialect.capabilities.contains(.bulkLoad))
    }

    @Test("A load is one INSERT with a ? for each column, sent in requests of at most 10,000 rows and about 8 MB")
    func loadStatements() {
        let columns = [Self.column("ID", "NUMBER(38,0)", at: 1), Self.column("note", "VARCHAR", at: 2), Self.column("ORDER", "BINARY", at: 3)]
        #expect(SnowflakeBulkLoader.insertStatement(into: Self.orders, columns: columns) == #"INSERT INTO SHOP.PUBLIC.ORDERS (ID, "note", "ORDER") VALUES (?, ?, ?)"#)
        #expect(SnowflakeBulkLoader.refusal(for: columns) == nil)

        let small = Array(repeating: ["1", "a"] as RelationalRow, count: 25_000)
        #expect(SnowflakeBulkLoader.requests(small) == [0..<10_000, 10_000..<20_000, 20_000..<25_000])
        let wide = Array(repeating: [String(repeating: "x", count: 1 << 20)] as RelationalRow, count: 20)
        #expect(SnowflakeBulkLoader.requests(wide).map(\.count) == [8, 8, 4])
        #expect(SnowflakeBulkLoader.requests([]).isEmpty)
    }

    @Test("Columns whose values need converting go in as INSERT statements, not array binding")
    func refusals() {
        for type in ["VARIANT", "OBJECT", "ARRAY", "GEOGRAPHY", "GEOMETRY", "VECTOR(FLOAT, 3)", "ARRAY(NUMBER(38,0))"] {
            let refusal = SnowflakeDialect().bulkLoadRefusal(for: [Self.column("ID", "NUMBER(38,0)", at: 1), Self.column("V", type, at: 2)])
            #expect(refusal?.contains("(V)") == true, "\(type)")
        }
        #expect(SnowflakeBulkLoader.refusal(for: []) != nil)
    }

    @Test("Copies inside one account are one INSERT … SELECT; a table's identity names the account and the table")
    func inServer() {
        let target = RelationalObjectRef(database: "SHOP_COPY", schema: "my schema", name: "ORDERS")
        let columns = [Self.column("ID", "NUMBER(38,0)", at: 1), Self.column("select", "VARCHAR", at: 2)]
        #expect(SnowflakeInServerCopy.statement(from: Self.orders, to: target, columns: columns)
                == #"INSERT INTO SHOP_COPY."my schema".ORDERS (ID, "select") SELECT ID, "select" FROM SHOP.PUBLIC.ORDERS"#)
        #expect(SnowflakeDialect().transferIdentitySQL(for: target) == "SELECT CURRENT_REGION(), CURRENT_ACCOUNT(), 'SHOP_COPY', 'my schema', 'ORDERS'")
    }

    @Test("A wait for another transaction's lock stops an import rather than sending its rows again")
    func lockWaits() {
        let lock = RelationalStatementError(RelationalMessage(severity: .error, code: "57014", number: 625,
                                                              message: "Statement '01b' has locked table 'ORDERS' in transaction 17 and this lock has not yet been released."))
        let refused = RelationalStatementError(RelationalMessage(severity: .error, code: "22018", number: 100038, message: "Numeric value 'x' is not recognized"))
        #expect(SnowflakeDialect().transferIsLockWait(lock))
        #expect(!SnowflakeDialect().transferIsLockWait(refused))
        #expect(!SnowflakeDialect().transferIsLockWait(CancellationError()))
    }

    @Test("A load sends each column's values as one array, typed by the column, and one that needs two requests goes in its own transaction")
    func scriptedLoad() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            guard sql.hasPrefix("INSERT") else { return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x5000) }
            let bindings = Server.json(request)["bindings"] as? [String: [String: Any]] ?? [:]
            let count = (bindings["1"]?["value"] as? [Any])?.count ?? 0
            return Server.rows([Server.column("number of rows inserted", "fixed", precision: 19, scale: 0)], [[String(count)]], type: 0x3100)
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let columns = [Self.column("ID", "NUMBER(38,0)", at: 1), Self.column("PLACED", "DATE", at: 2), Self.column("NOTE", "VARCHAR", at: 3)]
        let rows: [RelationalRow] = [["1", "2024-01-31", "a"], ["2", nil, nil]]
        let loaded = try await SnowflakeDialect().load(RelationalRowChannel.stream(of: rows, batchSize: 2), into: Self.orders, columns: columns, on: connection)
        #expect(loaded == 2)
        let insert = try #require(server.requests(to: Server.queryPath).last { (Server.json($0)["sqlText"] as? String)?.hasPrefix("INSERT") == true })
        let bindings = try #require(Server.json(insert)["bindings"] as? [String: [String: Any]])
        #expect(bindings["1"]?["type"] as? String == "FIXED" && bindings["2"]?["type"] as? String == "DATE" && bindings["3"]?["type"] as? String == "TEXT")
        #expect((bindings["1"]?["value"] as? [Any])?.compactMap { $0 as? String } == ["1", "2"])

        let many = (0..<10_001).map { [String($0), nil, nil] as RelationalRow }
        let before = server.statements.count
        #expect(try await SnowflakeDialect().load(RelationalRowChannel.stream(of: many, batchSize: many.count), into: Self.orders, columns: columns,
                                                   on: connection) == 10_001)
        #expect(Array(server.statements.dropFirst(before)).map { $0.prefix(6) } == ["BEGIN", "INSERT", "INSERT", "COMMIT"])
        await connection.close()
        await session.disconnect()
    }
}
