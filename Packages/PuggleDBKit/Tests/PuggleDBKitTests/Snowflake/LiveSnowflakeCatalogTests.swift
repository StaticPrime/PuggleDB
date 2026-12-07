import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog, explorer and scripting against the local Snowflake stand-in: SHOW and DESCRIBE as it answers them.
@Suite("Live: Snowflake catalog", .enabled(if: SnowflakeLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct LiveSnowflakeCatalogTests {
    static let database = "LIVE_SF_CATALOG"
    static let orders = RelationalObjectRef(database: database, schema: "SALES", name: "ORDERS")
    static let customers = RelationalObjectRef(database: database, schema: "SALES", name: "CUSTOMERS")
    static let bigOrders = RelationalObjectRef(database: database, schema: "SALES", name: "BIG_ORDERS")

    /// A session in the database, with SALES's two tables and a view made (once per run: the stand-in keeps them until it
    /// stops). The stand-in describes a table only in the session's database.
    static func session() async throws -> any SnowflakeSession {
        try await make()
        return try await SnowflakeConnector().open(SnowflakeLive.profile(database: database), secrets: SnowflakeLive.secrets)
    }

    private static func make() async throws {
        let session = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        let connection = try await session.openSnowflakeConnection(to: "")
        do {
            if !SnowflakeLive.hasDatabase(database, in: try await connection.query("SHOW DATABASES LIKE '\(database)'")) {
                for statement in [
                    "CREATE DATABASE \(database)",
                    "CREATE SCHEMA \(database).SALES",
                    "CREATE TABLE \(database).SALES.CUSTOMERS (ID NUMBER(38,0) NOT NULL PRIMARY KEY, NAME VARCHAR(100) COMMENT 'Full name')",
                    "CREATE TABLE \(database).SALES.ORDERS (ID NUMBER(38,0) NOT NULL, CUSTOMER_ID NUMBER(38,0), TOTAL NUMBER(10,2) DEFAULT 0, NOTE VARCHAR)",
                    "CREATE VIEW \(database).SALES.BIG_ORDERS AS SELECT ID, TOTAL FROM \(database).SALES.ORDERS WHERE TOTAL > 100",
                    "INSERT INTO \(database).SALES.ORDERS (ID, CUSTOMER_ID, TOTAL, NOTE) VALUES (1, 1, 150, 'big'), (2, 1, 20, NULL)",
                ] {
                    let events = try await SnowflakeLive.events(connection, statement)
                    #expect(SnowflakeLive.errors(events).isEmpty, "\(statement): \(SnowflakeLive.errors(events).map(\.message))")
                }
            }
        } catch {
            await connection.close()
            await session.disconnect()
            throw error
        }
        await connection.close()
        await session.disconnect()
    }

    @Test("Schemas, a schema's tables and views, columns, details and row counts, from SHOW and DESCRIBE")
    func catalog() async throws {
        let session = try await Self.session()
        let reader = SnowflakeCatalogReader()
        do {
            #expect(try await reader.schemas(in: Self.database, session: session).map(\.name).contains("SALES"))
            let objects = try await reader.objects(in: "SALES", database: Self.database, session: session)
            #expect(objects.map(\.ref.name) == ["BIG_ORDERS", "CUSTOMERS", "ORDERS"] && objects.map(\.kind) == [.view, .table, .table])

            let columns = try await reader.columns(of: Self.orders, session: session)
            #expect(columns.map(\.name) == ["ID", "CUSTOMER_ID", "TOTAL", "NOTE"])
            #expect(columns.map(\.type.category) == [.integer, .integer, .decimal, .text] && columns.map(\.isNullable) == [false, true, true, true])
            #expect(columns[2].defaultExpression == "0")

            let details = try await reader.details(of: Self.orders, session: session)
            #expect(details.object.kind == .table && details.columns.count == 4 && details.properties["Kind"] == "Permanent")
            let customers = try await reader.details(of: Self.customers, session: session)
            // The stand-in keeps no column comments; the unit tests read them from DESCRIBE.
            #expect(customers.columns.map(\.name) == ["ID", "NAME"] && customers.columns.map(\.isNullable) == [false, true])
            let view = try await reader.details(of: Self.bigOrders, session: session)
            #expect(view.object.kind == .view && view.columns.map(\.name) == ["ID", "TOTAL"])

            let bySchema = try await reader.columnsByObject(in: "SALES", database: Self.database, session: session)
            #expect(bySchema[Self.orders]?.map(\.name) == ["ID", "CUSTOMER_ID", "TOTAL", "NOTE"])
            #expect(try await reader.exactRowCount(of: Self.orders, session: session, timeout: .seconds(30)) == 2)
            await #expect(throws: (any Error).self) {
                _ = try await reader.details(of: RelationalObjectRef(database: Self.database, schema: "SALES", name: "NO_SUCH_TABLE"), session: session)
            }
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("The explorer's databases, schemas, tables, views and columns, search, and SELECT and INSERT scripts")
    func explorerAndScripts() async throws {
        let session = try await Self.session()
        let tree = SnowflakeExplorerTree()
        do {
            let roots = try await tree.roots(session: session)
            let databases = try await tree.children(of: roots[0], session: session)
            let database = try #require(databases.first { $0.title == Self.database })
            #expect(database.id == "databases/database:\(Self.database)")
            let schemas = try await tree.children(of: database, session: session)
            let sales = try #require(schemas.first { $0.title == "SALES" })
            let folders = try await tree.children(of: sales, session: session)
            let tables = try await tree.children(of: try #require(folders.first { $0.title == "Tables" }), session: session)
            #expect(tables.map(\.title) == ["CUSTOMERS", "ORDERS"] && tables.allSatisfy { $0.values["tableKind"] == "Permanent" })
            let views = try await tree.children(of: try #require(folders.first { $0.title == "Views" }), session: session)
            #expect(views.map(\.title) == ["BIG_ORDERS"])
            let parts = try await tree.children(of: tables[1], session: session)
            let columns = try await tree.children(of: try #require(parts.first { $0.title == "Columns" }), session: session)
            #expect(columns.map(\.title) == ["ID", "CUSTOMER_ID", "TOTAL", "NOTE"] && columns[0].detail == "NUMBER(38,0), not null")
            #expect(columns[0].id == "databases/database:\(Self.database)/schema:SALES/tables/table:ORDERS/columns/column:ID")

            let found = try await tree.search("orders", session: session, limit: 20)
            #expect(found.map(\.id).contains(tables[1].id) && found.map(\.id).contains(views[0].id))

            let dialect = SnowflakeDialect()
            #expect(try await dialect.script(.select, for: .object(Self.orders, .table), options: RelationalScriptOptions(includeUse: true), session: session)
                == "USE DATABASE \(Self.database);\n\nSELECT\n  ID,\n  CUSTOMER_ID,\n  TOTAL,\n  NOTE\nFROM \(Self.database).SALES.ORDERS;\n")
            let insert = try await dialect.script(.insert, for: .object(Self.orders, .table), options: RelationalScriptOptions(), session: session)
            #expect(insert.hasPrefix("INSERT INTO \(Self.database).SALES.ORDERS (\n  ID,\n  CUSTOMER_ID,\n  TOTAL,\n  NOTE\n)") && insert.contains("<TOTAL, NUMBER,>"))
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }
}
