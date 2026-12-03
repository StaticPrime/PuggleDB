import Foundation
import Testing
@testable import PuggleDBKit

/// The topology views and Azure’s tools against a real SQL Server: Resource Governor, Always On turned off, a linked
/// server made, tested and dropped, automatic tuning, and Azure’s tools refused with a sentence.
@Suite("Live: SQL Server topology", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerTopologyLiveTests {
    @Test("Resource Governor shows its built-in pools, Always On says it’s off, and a linked server is listed, tested and dropped: catches a topology view failing on a plain server")
    func topology() async throws {
        let linked = ServerAdminLive.name("topology_link")
        try await ServerAdminLive.withScratch("topology", cleanUp: ["IF EXISTS (SELECT 1 FROM sys.servers WHERE name = N'\(linked)') EXEC sys.sp_dropserver @server = N'\(linked)', @droplogins = 'droplogins'"]) { session, database in
            let governor = try await SQLServerTopology.resourceGovernor(session: session)
            #expect(governor.pools.contains { $0.name == "internal" } && governor.pools.contains { $0.name == "default" } && governor.isEditionSupported)
            #expect(governor.groups.contains { $0.name == "default" })
            let alwaysOn = try await SQLServerTopology.alwaysOn(session: session)
            #expect(!alwaysOn.isHadrEnabled && alwaysOn.groups.isEmpty)

            try await ServerAdminLive.run("EXEC master.dbo.sp_addlinkedserver @server = N'\(linked)', @srvproduct = N'', @provider = N'MSOLEDBSQL', @datasrc = N'localhost'",
                                          in: "master", session: session)
            let servers = try await SQLServerTopology.linkedServers(session: session)
            let server = try #require(servers.first { $0.name == linked })
            #expect(server.provider == "MSOLEDBSQL" && server.dataSource == "localhost" && server.logins.contains { $0.localLogin == nil })
            let test = try await SQLServerTopology.testLinkedServer(named: linked, session: session)
            #expect(!test.message.isEmpty)

            let tuning = try await SQLServerAzure.automaticTuning(of: database, session: session)
            #expect(tuning.desiredMode == nil && tuning.options.contains { $0.name == "FORCE_LAST_GOOD_PLAN" })
            await #expect(throws: DatabaseError.self) { try await SQLServerAzure.firewallRules(session: session) }
        }
    }
}
