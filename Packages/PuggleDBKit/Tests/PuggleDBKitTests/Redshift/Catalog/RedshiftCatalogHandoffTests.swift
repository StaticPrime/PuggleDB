import Foundation
import Testing
@testable import PuggleDBKit

/// Signing in lists the session's databases and opens the explorer's Databases folder by itself: one SHOW DATABASES
/// does for both (`RedshiftCatalogDatabaseHandoff`), as a Serverless workgroup bills each statement.
@Suite("Redshift catalog: the database list signing in read", .timeLimit(.minutes(1)))
struct RedshiftCatalogHandoffTests {
    typealias Canned = RedshiftCatalogCanned

    static let svvDatabases = "SELECT * FROM svv_redshift_databases ORDER BY database_name"

    /// The last result set of `events`.
    static func result(_ events: [RelationalEvent]) -> RelationalResult {
        var collector = RelationalResultCollector(clock: nil)
        for event in events { collector.add(event) }
        return collector.finish().last(where: \.hasResultSet) ?? RelationalResult()
    }

    /// What a take gave, in words.
    static func taken(_ outcome: Result<RedshiftCatalogQueries.Answer, RelationalStatementError>?) -> String {
        switch outcome {
        case .success(let answer)?: "answer " + answer.rows.map { $0.name("database_name") }.joined(separator: ",")
        case .failure(let refusal)?: "refused " + refusal.serverMessage.code
        case nil: "nothing"
        }
    }

    @Test("Signing in sends SHOW DATABASES once: the session's list and the catalog's first read share it, and the next read asks again")
    func signInReadsOnce() async throws {
        let server = try await RedshiftScriptedServer.start()
        defer { server.stop() }
        let session = try await RedshiftClientTests.session(server)
        let listed = try await session.databases()
        let first = try await RedshiftCatalogReader.databases(session: session)
        #expect(listed.map(\.name) == ["dev", "padb_harvest", "sales_share"])
        #expect(first.items.map(\.name) == ["dev", "padb_harvest", "sales_share"] && first.items.map(\.origin) == [.local, .local, .datashare])
        #expect(first.items.first?.isolationLevel == "Snapshot Isolation")
        #expect(server.queries.filter { $0 == "SHOW DATABASES" }.count == 1)
        let again = try await RedshiftCatalogReader.databases(session: session)
        #expect(again.items.map(\.name) == first.items.map(\.name))
        #expect(server.queries.filter { $0 == "SHOW DATABASES" }.count == 2)
        await session.disconnect()
    }

    @Test("When signing in found SHOW DATABASES refused, the catalog's first read goes straight to SVV_REDSHIFT_DATABASES")
    func refusalHandedOn() async throws {
        let server = try await RedshiftScriptedServer.start { settings in
            settings.refusesShowDatabases = true
            settings.respond = { sql, _ in
                sql == Self.svvDatabases ? .text(["database_name", "database_owner", "database_type"], [["dev", "100", "local"]]) : .command("SELECT")
            }
        }
        defer { server.stop() }
        let session = try await RedshiftClientTests.session(server)
        _ = try await session.databases()
        let listing = try await RedshiftCatalogReader.databases(session: session)
        #expect(listing.items.map(\.name) == ["dev"])
        #expect(server.queries.filter { $0 == "SHOW DATABASES" }.count == 1 && server.queries.filter { $0 == Self.svvDatabases }.count == 1)
        await session.disconnect()
    }

    @Test("What was read is taken once, only while it's fresh, and a read stopped for another reason isn't handed on")
    func takenOnceWhileFresh() async throws {
        let rows = Canned.show(Canned.databaseColumns, [["database_name": "dev", "database_owner": "1", "database_type": "local"]])
        let handoff = RedshiftCatalogDatabaseHandoff()
        #expect(Self.taken(await handoff.take()) == "nothing")
        handoff.hand(Self.result(rows))
        #expect(Self.taken(await handoff.take()) == "answer dev")
        #expect(Self.taken(await handoff.take()) == "nothing")

        let brief = RedshiftCatalogDatabaseHandoff(freshness: .milliseconds(1))
        brief.hand(Self.result(rows))
        try await Task.sleep(for: .milliseconds(20))
        #expect(Self.taken(await brief.take()) == "nothing")

        let session = Canned.session([:])
        let refused = RedshiftCatalogDatabaseHandoff()
        _ = try? await session.withConnection(to: "dev") { connection in try await refused.show(on: connection) }
        #expect(Self.taken(await refused.take()) == "refused 42601")

        let cancelled = RedshiftCatalogDatabaseHandoff()
        let stopping = Canned.session(["SHOW DATABASES": [.message(Canned.error("Query (5) cancelled on user's request.", code: "57014"))]])
        _ = try? await stopping.withConnection(to: "dev") { connection in try await cancelled.show(on: connection) }
        #expect(Self.taken(await cancelled.take()) == "nothing")

        let newer = RedshiftCatalogDatabaseHandoff()
        newer.hand(Self.result(rows))
        newer.hand(Self.result(Canned.show(Canned.databaseColumns, [["database_name": "analytics", "database_owner": "1"]])))
        #expect(Self.taken(await newer.take()) == "answer analytics")
    }
}
