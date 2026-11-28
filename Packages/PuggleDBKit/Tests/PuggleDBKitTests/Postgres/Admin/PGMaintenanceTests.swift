import Foundation
import Testing
@testable import PuggleDBKit

/// The statements Maintenance runs.
@Suite("PostgreSQL maintenance statements")
struct PGMaintenanceTests {
    private static let orders = PGRelationRef(database: "shop", schema: "public", name: "orders")
    private static let lines = PGRelationRef(database: "shop", schema: "Sales", name: "Order Lines")

    @Test("VACUUM puts the options chosen in parentheses, has none without any, and covers the whole database without a table")
    func vacuum() {
        #expect(PGMaintenance.vacuumSQL(Self.orders, full: false, analyze: false) == "VACUUM public.orders")
        #expect(PGMaintenance.vacuumSQL(Self.lines, full: true, analyze: true, freeze: true, verbose: true)
            == "VACUUM (FULL, FREEZE, VERBOSE, ANALYZE) \"Sales\".\"Order Lines\"")
        #expect(PGMaintenance.vacuumSQL(Self.orders, full: true, analyze: false) == "VACUUM (FULL) public.orders")
        #expect(PGMaintenance.vacuumSQL(Self.orders, full: false, analyze: false, freeze: true) == "VACUUM (FREEZE) public.orders")
        #expect(PGMaintenance.vacuumSQL(nil, full: false, analyze: true) == "VACUUM (ANALYZE)")
        #expect(PGMaintenance.vacuumSQL(nil, full: false, analyze: false, verbose: true) == "VACUUM (VERBOSE)")
        #expect(PGMaintenance.vacuumSQL(nil, full: false, analyze: false) == "VACUUM")
    }

    @Test("ANALYZE of a table, or of the whole database")
    func analyze() {
        #expect(PGMaintenance.analyzeSQL(Self.lines) == "ANALYZE \"Sales\".\"Order Lines\"")
        #expect(PGMaintenance.analyzeSQL(nil) == "ANALYZE")
    }

    @Test("REINDEX of a table, an index in its table's schema, a schema or a database, CONCURRENTLY when asked; nothing for other objects")
    func reindex() {
        #expect(PGMaintenance.reindexSQL(.relation(Self.lines), concurrently: false) == "REINDEX TABLE \"Sales\".\"Order Lines\"")
        #expect(PGMaintenance.reindexSQL(.relation(Self.orders), concurrently: true) == "REINDEX TABLE CONCURRENTLY public.orders")
        #expect(PGMaintenance.reindexSQL(.index(Self.lines, name: "Order Lines_pkey"), concurrently: true)
            == "REINDEX INDEX CONCURRENTLY \"Sales\".\"Order Lines_pkey\"")
        #expect(PGMaintenance.reindexSQL(.index(Self.orders, name: "orders_pkey"), concurrently: false) == "REINDEX INDEX public.orders_pkey")
        #expect(PGMaintenance.reindexSQL(.schema(database: "shop", name: "public"), concurrently: false) == "REINDEX SCHEMA public")
        #expect(PGMaintenance.reindexSQL(.schema(database: "shop", name: "Sales"), concurrently: true) == "REINDEX SCHEMA CONCURRENTLY \"Sales\"")
        #expect(PGMaintenance.reindexSQL(.database("Shop"), concurrently: true) == "REINDEX DATABASE CONCURRENTLY \"Shop\"")
        #expect(PGMaintenance.reindexSQL(.database("shop"), concurrently: false) == "REINDEX DATABASE shop")
        for object: PGObjectRef in [.function(database: "shop", oid: 1), .type(database: "shop", oid: 2), .trigger(Self.orders, name: "audit"),
                                    .constraint(Self.orders, name: "orders_pkey"), .role("ann"), .extensionNamed(database: "shop", name: "pg_trgm")] {
            #expect(PGMaintenance.reindexSQL(object, concurrently: true).isEmpty)
        }
    }

    @Test("TRUNCATE lists every table, adds RESTART IDENTITY and CASCADE when asked, and is empty without tables")
    func truncate() {
        #expect(PGMaintenance.truncateSQL([Self.orders], restartIdentity: false, cascade: false) == "TRUNCATE public.orders")
        #expect(PGMaintenance.truncateSQL([Self.orders, Self.lines], restartIdentity: true, cascade: true)
            == "TRUNCATE public.orders, \"Sales\".\"Order Lines\" RESTART IDENTITY CASCADE")
        #expect(PGMaintenance.truncateSQL([Self.orders], restartIdentity: false, cascade: true) == "TRUNCATE public.orders CASCADE")
        #expect(PGMaintenance.truncateSQL([], restartIdentity: true, cascade: true).isEmpty)
    }

    @Test("REFRESH MATERIALIZED VIEW, CONCURRENTLY when asked")
    func refresh() {
        #expect(PGMaintenance.refreshSQL(Self.orders, concurrently: false) == "REFRESH MATERIALIZED VIEW public.orders")
        #expect(PGMaintenance.refreshSQL(Self.lines, concurrently: true) == "REFRESH MATERIALIZED VIEW CONCURRENTLY \"Sales\".\"Order Lines\"")
    }
}
