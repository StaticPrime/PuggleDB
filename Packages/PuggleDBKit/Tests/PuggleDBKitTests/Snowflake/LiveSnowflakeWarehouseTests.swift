import Foundation
import Testing
@testable import PuggleDBKit

/// Warehouses against the local Snowflake stand-in: SHOW WAREHOUSES as it answers it, read the way the Warehouses tab
/// reads it.
@Suite("Live: Snowflake warehouses", .enabled(if: SnowflakeLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct LiveSnowflakeWarehouseTests {
    @Test("SHOW WAREHOUSES reads back as warehouses with names, states and sizes, and LIKE finds one by name")
    func warehouses() async throws {
        let session = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        do {
            let warehouses = try await SnowflakeWarehouses.list(on: session)
            #expect(warehouses.allSatisfy { !$0.name.isEmpty })
            #expect(warehouses.map(\.name) == warehouses.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
            if let first = warehouses.first {
                let found = try await SnowflakeWarehouses.warehouse(named: first.name, on: session)
                #expect(found?.name == first.name && found?.state == first.state && found?.sizeText == first.sizeText)
            }
            #expect(try await SnowflakeWarehouses.warehouse(named: "NO_SUCH_WAREHOUSE_ANYWHERE", on: session) == nil)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("SHOW … HISTORY reads back with the objects there now marked as taken, and a table clones (now) with CREATE … CLONE")
    func timeTravel() async throws {
        let session = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        let connection = try await session.openSnowflakeConnection(to: "")
        do {
            let database = "LIVE_SF_OPS"
            if !SnowflakeLive.hasDatabase(database, in: try await connection.query("SHOW DATABASES LIKE '\(database)'")) {
                for statement in ["CREATE DATABASE \(database)", "CREATE SCHEMA \(database).SALES",
                                  "CREATE TABLE \(database).SALES.ORDERS (ID NUMBER(38,0), TOTAL NUMBER(10,2))",
                                  "INSERT INTO \(database).SALES.ORDERS (ID, TOTAL) VALUES (1, 10), (2, 20)"] {
                    let events = try await SnowflakeLive.events(connection, statement)
                    #expect(SnowflakeLive.errors(events).isEmpty, "\(statement): \(SnowflakeLive.errors(events).map(\.message))")
                }
            }
            let orders = SnowflakeTimeTravelTarget.table(RelationalObjectRef(database: database, schema: "SALES", name: "ORDERS"))
            let listing = try await SnowflakeTimeTravel.dropped(database: database, on: session)
            #expect(listing.isTaken(orders) && listing.isTaken(.schema("SALES", in: database)) && listing.isTaken(.database(database)))
            #expect(listing.freeName(for: orders) == "ORDERS_BEFORE_UNDROP" && !listing.isCut)
            let schemaListing = try await SnowflakeTimeTravel.dropped(database: database, schema: "SALES", on: session)
            #expect(schemaListing.isTaken(orders))

            let clone = SnowflakeTimeTravel.clone(orders, as: "ORDERS_COPY")
            let events = try await SnowflakeLive.events(connection, clone)
            #expect(SnowflakeLive.errors(events).isEmpty, "\(clone): \(SnowflakeLive.errors(events).map(\.message))")
            let after = try await SnowflakeTimeTravel.dropped(database: database, schema: "SALES", on: session)
            #expect(after.isTaken(orders.renamed("ORDERS_COPY")))
            _ = try await SnowflakeLive.events(connection, "DROP TABLE \(database).SALES.ORDERS_COPY")
        } catch {
            await connection.close()
            await session.disconnect()
            throw error
        }
        await connection.close()
        await session.disconnect()
    }
}
