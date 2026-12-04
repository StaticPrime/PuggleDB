import Foundation
import Testing
@testable import PuggleDBKit

/// LOAD DATA LOCAL INFILE on a fresh install, whose `local_infile` is off until an administrator turns it on: MySQL 8.4
/// where the run started it, else the first other fresh install it did. The test turns `local_infile` on with SET GLOBAL
/// as `admin` (never SET PERSIST, so a server that restarts has it off again), runs there the bulk load’s live checks that
/// otherwise run only where it’s on (the Aurora-like 8.0), and puts it back however the test ends. Other tests read
/// `local_infile` (once a run, through `MySQLLive.facts(of:)`, which this test reads first), so it runs alone: outside
/// `.inTurns`, through `MySQLLiveTurns.alone`, holding `MySQLLive.serverSettings`.
@Suite("Live: MySQL LOAD DATA on a fresh install", .enabled(if: MySQLLive.isAvailable), .timeLimit(.minutes(10)))
struct LiveMySQLLocalFilesTests {
    /// The fresh install the checks run on.
    static var server: MySQLLive.Server? {
        [MySQLLive.Server.community84, .community2610, .community97, .community80].first { MySQLLive.isAvailable($0) }
    }

    @Test("With local_infile turned on, a fresh install takes LOAD DATA LOCAL INFILE as the Aurora-like 8.0 does (every awkward value exactly, warnings that fail a load with the server’s words, spatial bytes in their axis order, every refused row of an import by its row, INSERTs for a connection that sends no local files), and local_infile is off again after: catches a bulk load tried only on MySQL 8.0")
    func loadDataOnAFreshInstall() async throws {
        guard let server = Self.server, try await MySQLLive.facts(of: server).adminChangesGlobals else { return }
        try await MySQLLiveTurns.alone {
            try await MySQLLive.changingServerSettings {
                guard try await Self.localInfile(on: server) == "0" else {
                    // Already on: nothing to turn on or back.
                    try await Self.checks(on: server)
                    return
                }
                do {
                    try await Self.setLocalInfile(true, on: server)
                    try await Self.checks(on: server)
                } catch {
                    await Self.turnOff(on: server)
                    throw error
                }
                await Self.turnOff(on: server)
                #expect(try await Self.localInfile(on: server) == "0", "local_infile is still on.")
            }
        }
    }

    /// The checks, on connections opened once `local_infile` is on (a session reads it as it starts).
    static func checks(on server: MySQLLive.Server) async throws {
        let session = try await MySQLLive.session(for: server)
        let takesLocalFiles = session.server.localInfile
        await session.disconnect()
        try #require(takesLocalFiles, "A session opened once local_infile is on doesn’t say so.")
        try await LiveMySQLTransferTests.loadsEveryValue(on: server)
        try await LiveMySQLTransferTests.loadWarnings(on: server)
        try await LiveMySQLTransferTests.spatialBytes(on: server, method: .loadData)
        try await LiveMySQLTransferRefusalTests.everyRefusal(on: server, localFiles: true)
        try await LiveMySQLTransferRefusalTests.connectionWithoutLocalFiles(on: server)
    }

    /// The server’s `@@GLOBAL.local_infile`, "1" or "0".
    static func localInfile(on server: MySQLLive.Server) async throws -> String? {
        let admin = try await MySQLLive.session(for: server)
        do {
            let value = try await admin.query("SELECT @@GLOBAL.local_infile", in: "").rows.first?.first ?? nil
            await admin.disconnect()
            return value
        } catch {
            await admin.disconnect()
            throw error
        }
    }

    /// Sets `local_infile` on a connection of its own, in a task of its own, which a stopped test doesn’t stop.
    static func setLocalInfile(_ isOn: Bool, on server: MySQLLive.Server) async throws {
        try await Task {
            let admin = try await MySQLLive.session(for: server)
            do {
                _ = try await admin.execute("SET GLOBAL local_infile = \(isOn ? "ON" : "OFF")", in: "")
                await admin.disconnect()
            } catch {
                await admin.disconnect()
                throw error
            }
        }.value
    }

    /// Turns `local_infile` off again, trying twice, and says so when it can’t.
    static func turnOff(on server: MySQLLive.Server) async {
        for _ in 0..<2 {
            if (try? await setLocalInfile(false, on: server)) != nil { return }
        }
        Issue.record("local_infile couldn’t be turned off again on \(server.rawValue): turn it off with SET GLOBAL local_infile = OFF.")
    }
}
