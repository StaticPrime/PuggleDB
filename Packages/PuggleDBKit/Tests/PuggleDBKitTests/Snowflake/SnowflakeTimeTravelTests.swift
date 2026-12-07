import Foundation
import Testing
@testable import PuggleDBKit

/// Time Travel: dropped tables, schemas and databases from SHOW … HISTORY, UNDROP (renaming what's there now first),
/// clones now or at a point in the past, a table's rows as they were, and retention.
@Suite("Snowflake Time Travel")
struct SnowflakeTimeTravelTests {
    static let pacific = TimeZone(secondsFromGMT: -8 * 3600)!
    static let orders = SnowflakeTimeTravelTarget.table(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS"))

    static let databaseColumns = ["created_on", "name", "is_default", "is_current", "origin", "owner", "comment", "options", "retention_time", "kind",
                                  "dropped_on"]
    static let schemaColumns = ["created_on", "name", "is_default", "is_current", "database_name", "owner", "comment", "options", "retention_time",
                                "dropped_on"]
    static var tableColumns: [String] { SnowflakeCanned.tableColumns + ["dropped_on", "is_dynamic"] }

    static func session() -> ScriptedRelationalSession {
        SnowflakeCanned.session([
            "SHOW DATABASES HISTORY LIMIT 10000": SnowflakeCanned.show(databaseColumns, [
                ["name": "SHOP", "retention_time": "1"],
                ["name": "OLD_SHOP", "retention_time": "1", "dropped_on": "2026-12-05 10:00:00.000 -0800", "owner": "SYSADMIN"],
            ]),
            "SHOW SCHEMAS HISTORY IN DATABASE SHOP LIMIT 10000": SnowflakeCanned.show(schemaColumns, [
                ["name": "PUBLIC", "database_name": "SHOP", "retention_time": "1"],
                ["name": "STAGING", "database_name": "SHOP", "retention_time": "7", "dropped_on": "2026-12-06 08:00:00.000 -0800"],
            ]),
            "SHOW TABLES HISTORY IN DATABASE SHOP LIMIT 10000": SnowflakeCanned.show(tableColumns, [
                SnowflakeCanned.table("ORDERS", ["retention_time": "1", "rows": "3"]),
                SnowflakeCanned.table("ORDERS", ["retention_time": "1", "rows": "12", "bytes": "4096", "dropped_on": "2026-12-06 09:00:00.000 -0800"]),
                SnowflakeCanned.table("ORDERS", ["retention_time": "1", "rows": "10", "dropped_on": "2026-12-04 09:00:00.000 -0800"]),
                SnowflakeCanned.table("LATE", ["retention_time": "0", "dropped_on": "2026-12-06 07:00:00.000 -0800", "is_dynamic": "Y"]),
                SnowflakeCanned.table("ORDERS_BEFORE_UNDROP", ["retention_time": "1"]),
            ]),
        ])
    }

    @Test("SHOW … HISTORY for the account's databases, a database's schemas, and a database's or a schema's tables")
    func historySQL() {
        #expect(SnowflakeTimeTravel.historySQL(.database) == "SHOW DATABASES HISTORY LIMIT 10000")
        #expect(SnowflakeTimeTravel.historySQL(.schema, database: "shop") == "SHOW SCHEMAS HISTORY IN DATABASE \"shop\" LIMIT 10000")
        #expect(SnowflakeTimeTravel.historySQL(.table, database: "SHOP") == "SHOW TABLES HISTORY IN DATABASE SHOP LIMIT 10000")
        #expect(SnowflakeTimeTravel.historySQL(.table, database: "SHOP", schema: "PUBLIC") == "SHOW TABLES HISTORY IN SCHEMA SHOP.PUBLIC LIMIT 10000")
    }

    @Test("Dropped versions newest first, each restorable until its retention ends; the names in use now are kept apart")
    func listing() async throws {
        let session = Self.session()
        let listing = try await SnowflakeTimeTravel.dropped(database: "SHOP", on: session)
        #expect(session.sentSQL == ["SHOW DATABASES HISTORY LIMIT 10000", "SHOW SCHEMAS HISTORY IN DATABASE SHOP LIMIT 10000",
                                    "SHOW TABLES HISTORY IN DATABASE SHOP LIMIT 10000"])
        #expect(listing.dropped.map(\.target.displayName) == ["SHOP.PUBLIC.ORDERS", "SHOP.STAGING", "SHOP.PUBLIC.LATE", "OLD_SHOP", "SHOP.PUBLIC.ORDERS"])
        #expect(listing.dropped.map(\.target.kind) == [.table, .schema, .table, .database, .table] && !listing.isCut)
        let newest = listing.dropped[0]
        #expect(newest.rows == 12 && newest.bytes == 4096 && newest.retentionDays == 1 && newest.target.tableKind == "Permanent")
        #expect(newest.droppedOn == Date(timeIntervalSince1970: 1_796_576_400) && newest.restorableUntil == Date(timeIntervalSince1970: 1_796_662_800))
        #expect(newest.isRestorable(now: Date(timeIntervalSince1970: 1_796_600_000)) && !newest.isRestorable(now: Date(timeIntervalSince1970: 1_796_700_000)))
        #expect(listing.dropped[2].target.tableKind == "Dynamic" && listing.dropped[2].retentionDays == 0)
        #expect(listing.isTaken(Self.orders) && !listing.isTaken(.schema("STAGING", in: "SHOP")) && listing.isTaken(.database("SHOP")))
        #expect(listing.freeName(for: Self.orders) == "ORDERS_BEFORE_UNDROP_2" && listing.freeName(for: .schema("STAGING", in: "SHOP")) == "STAGING_BEFORE_UNDROP")
        let schemaOnly = try await SnowflakeTimeTravel.dropped(database: "SHOP", schema: "PUBLIC", on: SnowflakeCanned.session([
            "SHOW DATABASES HISTORY LIMIT 10000": SnowflakeCanned.show(Self.databaseColumns, []),
            "SHOW TABLES HISTORY IN SCHEMA SHOP.PUBLIC LIMIT 10000": SnowflakeCanned.show(Self.tableColumns, []),
        ]))
        #expect(schemaOnly.dropped.isEmpty)
    }

    @Test("UNDROP, renaming the one there now first when asked; the review says what comes back and what's in the way")
    func undrop() async throws {
        let listing = try await SnowflakeTimeTravel.dropped(database: "SHOP", on: Self.session())
        let newest = listing.dropped[0], oldest = listing.dropped[4]
        #expect(SnowflakeTimeTravel.undrop(newest.target) == ["UNDROP TABLE SHOP.PUBLIC.ORDERS"])
        #expect(SnowflakeTimeTravel.undrop(newest.target, renamingCurrentTo: "ORDERS_BEFORE_UNDROP_2")
            == ["ALTER TABLE SHOP.PUBLIC.ORDERS RENAME TO SHOP.PUBLIC.ORDERS_BEFORE_UNDROP_2", "UNDROP TABLE SHOP.PUBLIC.ORDERS"])
        #expect(SnowflakeTimeTravel.undrop(.schema("STAGING", in: "SHOP"), renamingCurrentTo: "old")
            == ["ALTER SCHEMA SHOP.STAGING RENAME TO SHOP.\"old\"", "UNDROP SCHEMA SHOP.STAGING"])
        #expect(SnowflakeTimeTravel.undrop(.database("OLD_SHOP"), renamingCurrentTo: "OLD_SHOP_2")
            == ["ALTER DATABASE OLD_SHOP RENAME TO OLD_SHOP_2", "UNDROP DATABASE OLD_SHOP"])
        #expect(SnowflakeTimeTravel.undrop(listing.dropped[2].target) == ["UNDROP DYNAMIC TABLE SHOP.PUBLIC.LATE"])
        let blocked = SnowflakeTimeTravel.undropNotes(newest, listing: listing, renamesCurrent: false)
        #expect(blocked.contains { $0.contains("UNDROP fails unless it's renamed first") } && blocked.contains { $0.contains("no warehouse") })
        let older = SnowflakeTimeTravel.undropNotes(oldest, listing: listing, renamesCurrent: true)
        #expect(older.contains { $0.contains("dropped last of the 2 named ORDERS") } && older.contains { $0.contains("renamed first") })
    }

    @Test("Clones now, at or before a time (with its offset), so long ago, or a statement; grants copied, short retention left out")
    func clones() {
        let time = SnowflakeTimeTravelPoint(.at, .timestamp(Date(timeIntervalSince1970: 1_796_576_400)))
        #expect(SnowflakeTimeTravel.clone(Self.orders, as: "ORDERS_COPY") == "CREATE TABLE SHOP.PUBLIC.ORDERS_COPY CLONE SHOP.PUBLIC.ORDERS")
        #expect(SnowflakeTimeTravel.clone(Self.orders, as: "ORDERS_0900", at: time, copyGrants: true, timeZone: Self.pacific)
            == "CREATE TABLE SHOP.PUBLIC.ORDERS_0900 CLONE SHOP.PUBLIC.ORDERS AT(TIMESTAMP => TO_TIMESTAMP_TZ('2026-12-06 09:00:00.000 -08:00', "
            + "'YYYY-MM-DD HH24:MI:SS.FF3 TZH:TZM')) COPY GRANTS")
        #expect(SnowflakeTimeTravel.clone(.schema("PUBLIC", in: "SHOP"), as: "PUBLIC_HOUR_AGO", at: SnowflakeTimeTravelPoint(.at, .secondsAgo(3600)),
                                          ignoreTablesWithInsufficientRetention: true)
            == "CREATE SCHEMA SHOP.PUBLIC_HOUR_AGO CLONE SHOP.PUBLIC AT(OFFSET => -3600) IGNORE TABLES WITH INSUFFICIENT DATA RETENTION")
        #expect(SnowflakeTimeTravel.clone(.database("SHOP"), as: "SHOP_BEFORE", at: SnowflakeTimeTravelPoint(.before, .statement(" 01b-del ")))
            == "CREATE DATABASE SHOP_BEFORE CLONE SHOP BEFORE(STATEMENT => '01b-del')")
        #expect(SnowflakeTimeTravel.clone(.database("SHOP"), as: "SHOP_NOW", ignoreTablesWithInsufficientRetention: true) == "CREATE DATABASE SHOP_NOW CLONE SHOP")
        #expect(SnowflakeTimeTravel.cloneNotes(Self.orders, at: time).contains { $0.contains("within the source's Time Travel retention") })
        #expect(SnowflakeTimeTravelPoint(.at, .timestamp(Date().addingTimeInterval(60))).problem() != nil)
        #expect(SnowflakeTimeTravelPoint(.at, .secondsAgo(0)).problem() != nil && SnowflakeTimeTravelPoint(.before, .statement(" ")).problem() != nil)
        #expect(SnowflakeTimeTravelPoint(.at, .secondsAgo(5400)).description() == "1 h 30 min ago")
        #expect(SnowflakeTimeTravelPoint(.before, .statement("01b")).description() == "just before statement 01b")
    }

    @Test("A table as it was: SELECT … AT, at most so many rows")
    func asOf() {
        #expect(SnowflakeTimeTravel.selectSQL(of: RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "Order Lines"),
                                              at: SnowflakeTimeTravelPoint(.before, .secondsAgo(300)), limit: 500)
            == "SELECT * FROM SHOP.PUBLIC.\"Order Lines\" BEFORE(OFFSET => -300) LIMIT 500")
    }

    @Test("Retention: read with where it's set, SET or UNSET, refused where Snowflake can't keep it, and what changing it means")
    func retention() throws {
        #expect(SnowflakeTimeTravel.retentionSQL(Self.orders) == "SHOW PARAMETERS LIKE 'DATA_RETENTION_TIME_IN_DAYS' IN TABLE SHOP.PUBLIC.ORDERS")
        #expect(SnowflakeTimeTravel.retentionSQL(.database("SHOP")) == "SHOW PARAMETERS LIKE 'DATA_RETENTION_TIME_IN_DAYS' IN DATABASE SHOP")
        let retention = try #require(SnowflakeTimeTravel.retention(from: Scripted.result(["key", "value", "default", "level", "description", "type"], [
            ["DATA_RETENTION_TIME_IN_DAYS", "7", "1", "SCHEMA", "", "NUMBER"],
        ])))
        #expect(retention.days == 7 && retention.defaultDays == 1 && !retention.isSetOn(.table) && retention.isSetOn(.schema))
        #expect(retention.description(for: .table) == "7 days, from the schema")
        #expect(SnowflakeRetention(days: 0, level: "TABLE").description(for: .table) == "0 days (Time Travel off), set on the table")
        #expect(SnowflakeTimeTravel.setRetention(Self.orders, days: 30) == "ALTER TABLE SHOP.PUBLIC.ORDERS SET DATA_RETENTION_TIME_IN_DAYS = 30")
        #expect(SnowflakeTimeTravel.setRetention(.schema("PUBLIC", in: "SHOP"), days: nil) == "ALTER SCHEMA SHOP.PUBLIC UNSET DATA_RETENTION_TIME_IN_DAYS")
        var dynamic = Self.orders
        dynamic.tableKind = "Dynamic"
        #expect(SnowflakeTimeTravel.setRetention(dynamic, days: 2) == "ALTER DYNAMIC TABLE SHOP.PUBLIC.ORDERS SET DATA_RETENTION_TIME_IN_DAYS = 2")
        var transient = Self.orders
        transient.tableKind = "Transient"
        #expect(SnowflakeTimeTravel.retentionProblem(transient, days: 7) == "Transient and temporary tables keep at most 1 day.")
        #expect(SnowflakeTimeTravel.retentionProblem(Self.orders, days: 91) == "Retention is from 0 to 90 days.")
        #expect(SnowflakeTimeTravel.retentionProblem(Self.orders, days: 90) == nil && SnowflakeTimeTravel.retentionProblem(transient, days: nil) == nil)
        let off = SnowflakeTimeTravel.retentionNotes(Self.orders, from: retention, to: 0)
        #expect(off.first?.contains("turns Time Travel off") == true && off.contains { $0.contains("Fail-safe") })
        #expect(SnowflakeTimeTravel.retentionNotes(Self.orders, from: retention, to: 3).first?.contains("leaves Time Travel") == true)
        #expect(SnowflakeTimeTravel.retentionNotes(Self.orders, from: retention, to: 30).contains { $0.contains("Enterprise Edition") })
        #expect(SnowflakeTimeTravel.retentionNotes(transient, from: nil, to: 1).allSatisfy { !$0.contains("Fail-safe") })
    }
}
