import Foundation
import Testing
@testable import PuggleDBKit

/// Which errors send the catalog on to its next read of a list (SHOW, then an SVV_ view, then `pg_catalog`): only
/// Redshift refusing the read for what it asks or how it's written. What would stop any statement stops the list, so
/// a Serverless workgroup, which bills each statement, isn't sent reads that would fail the same way.
@Suite("Redshift catalog: which errors are refusals")
struct RedshiftCatalogRefusalTests {
    typealias Canned = RedshiftCatalogCanned

    static let svvDatabases = "SELECT * FROM svv_redshift_databases ORDER BY database_name"

    /// Errors that stop any statement, each as Redshift words it.
    static let stops: [(code: String, message: String)] = [
        ("57014", "Query (1234) cancelled on user's request."),
        ("25P02", "current transaction is aborted, commands ignored until end of transaction block"),
        ("25P03", "terminating connection due to idle-in-transaction timeout"),
        ("57P01", "terminating connection due to administrator command"),
        ("57P05", "terminating connection due to idle-session timeout"),
        ("08006", "connection failure"),
        ("53200", "out of memory"),
    ]

    /// Refusals of a read for what it asks or how it's written.
    static let refusals: [(code: String, message: String)] = [
        ("42704", "unrecognized configuration parameter \"databases\""),
        ("42P01", "relation \"svv_redshift_databases\" does not exist"),
        ("42601", "syntax error at or near \"DATABASES\""),
        ("42501", "permission denied for relation pg_database"),
        ("0A000", "SHOW DATABASES is not supported on this node."),
        ("XX000", "Specified types or functions (one per INFO message) not supported on Redshift tables."),
    ]

    @Test("A cancel, a failed transaction, the session ending, a lost connection or the cluster out of memory stops the list at its first read",
          arguments: RedshiftCatalogRefusalTests.stops.map(\.code))
    func stopsAtTheFirstRead(code: String) async throws {
        let message = Self.stops.first { $0.code == code }?.message ?? ""
        let session = Canned.session(["SHOW DATABASES": [.message(Canned.error(message, code: code))]])
        do {
            _ = try await RedshiftCatalogReader.databases(session: session)
            Issue.record("\(code) was taken as an answer")
        } catch let error as RelationalStatementError {
            #expect(error.serverMessage.code == code && error.serverMessage.message == message)
        }
        #expect(session.sentSQL == ["SHOW DATABASES"])
    }

    @Test("A name Redshift doesn't know, a syntax it doesn't take, a missing privilege, something unsupported or its own refusal goes on to the next read",
          arguments: RedshiftCatalogRefusalTests.refusals.map(\.code))
    func refusalGoesOn(code: String) async throws {
        let message = Self.refusals.first { $0.code == code }?.message ?? ""
        let session = Canned.session([
            "SHOW DATABASES": [.message(Canned.error(message, code: code))],
            Self.svvDatabases: Canned.show(Canned.databaseColumns, [["database_name": "dev", "database_owner": "1", "database_type": "local"]]),
        ])
        let listing = try await RedshiftCatalogReader.databases(session: session)
        #expect(listing.items.map(\.name) == ["dev"] && listing.notes.isEmpty)
        #expect(session.sentSQL == ["SHOW DATABASES", Self.svvDatabases])
        #expect(RedshiftCatalogQueries.isRefusal(RelationalStatementError(Canned.error(message, code: code))))
    }

    @Test("SHOW's own limit of 10,000 rows is a refusal of the command even in the out-of-room class, and a time limit never is")
    func rowLimitAndTimeLimit() async throws {
        let limit = Canned.error("SHOW DATABASES result exceeds the 10000 row limit", code: "53400")
        let session = Canned.session([
            "SHOW DATABASES": [.message(limit)],
            Self.svvDatabases: Canned.show(Canned.databaseColumns, [["database_name": "dev", "database_owner": "1", "database_type": "local"]]),
        ])
        let listing = try await RedshiftCatalogReader.databases(session: session)
        #expect(listing.items.map(\.name) == ["dev"])
        #expect(listing.notes == ["SHOW DATABASES lists at most 10,000 rows, so this list was read from SVV_REDSHIFT_DATABASES."])
        #expect(!RedshiftCatalogQueries.isRefusal(RelationalStatementError(Canned.error("out of memory", code: "53200"))))
        #expect(!RedshiftCatalogQueries.isRefusal(RelationalStatementError(Canned.error("canceling statement due to statement timeout", code: "57014"),
                                                                           isTimeout: true)))
        #expect(!RedshiftCatalogQueries.isRefusal(RelationalStatementError(Canned.error("permission denied", code: "42501"), isTimeout: true)))
    }

    @Test("A fact the details can do without is left out when refused, and a cancel still stops the read")
    func optionalFacts() async throws {
        let refused = "SELECT 1 AS refused"
        let cancelled = "SELECT 1 AS cancelled"
        let session = Canned.session([
            refused: [.message(Canned.error("permission denied for relation svv_table_info", code: "42501"))],
            cancelled: [.message(Canned.error("Query (77) cancelled on user's request.", code: "57014"))],
        ])
        let left = try await session.withConnection(to: "dev") { connection in
            try await RedshiftCatalogQueries.optionalRows(refused, on: connection)
        }
        #expect(left == nil)
        do {
            _ = try await session.withConnection(to: "dev") { connection in
                try await RedshiftCatalogQueries.optionalRows(cancelled, on: connection)
            }
            Issue.record("The cancel was taken as a refusal")
        } catch let error as RelationalStatementError {
            #expect(error.serverMessage.code == "57014")
        }
    }

    @Test("When SHOW SCHEMAS and SVV_ALL_SCHEMAS are refused, a refused pg_namespace gives SHOW's words, and a cancelled one its own")
    func lastRead() async throws {
        let showRefusal = Canned.error("unrecognized configuration parameter \"schemas\"", code: "42704")
        let namespaces = "SELECT nspname AS schema_name, nspowner AS schema_owner FROM pg_namespace ORDER BY nspname"
        func session(_ last: RelationalMessage) -> ScriptedRelationalSession {
            Canned.session(byDatabase: [
                "dev": ["SHOW SCHEMAS FROM DATABASE sales": [.message(showRefusal)],
                        "SELECT * FROM svv_all_schemas WHERE database_name = 'sales' ORDER BY schema_name":
                            [.message(Canned.error("relation \"svv_all_schemas\" does not exist", code: "42P01"))]],
                "sales": [namespaces: [.message(last)]],
            ])
        }
        for (last, expected) in [(Canned.error("permission denied for relation pg_namespace", code: "42501"), "42704"),
                                 (Canned.error("Query (78) cancelled on user's request.", code: "57014"), "57014")] {
            do {
                _ = try await RedshiftCatalogReader.schemaInfos(in: "sales", session: session(last))
                Issue.record("\(last.code) gave a list")
            } catch let error as RelationalStatementError {
                #expect(error.serverMessage.code == expected)
            }
        }
    }
}
