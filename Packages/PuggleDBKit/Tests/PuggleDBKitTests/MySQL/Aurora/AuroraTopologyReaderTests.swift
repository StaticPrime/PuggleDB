import Foundation
import Testing
@testable import PuggleDBKit

/// Which Aurora instance a connection reached and the cluster’s topology, read from scripted servers: an Aurora writer
/// and reader, plain MySQL, stale and duplicate rows, and the errors the reader tolerates or passes on.
@Suite("Aurora topology", .timeLimit(.minutes(1)))
struct AuroraTopologyReaderTests {
    static let factsColumns = ["@@aurora_version", "@@aurora_server_id", "@@innodb_read_only"]
    static let topologyColumns = ["SERVER_ID", "SESSION_ID", "CPU", "REPLICA_LAG_IN_MILLISECONDS", "LAST_UPDATE_TIMESTAMP"]

    /// The replies of an Aurora instance with these facts and topology rows.
    static func aurora(version: String = "3.10.2", serverID: String = "puggledb-test-instance-1", readOnly: String = "0",
                       topology: [RelationalRow]) -> [String: [RelationalEvent]] {
        [AuroraTopologyReader.instanceQuery: Scripted.resultSet(factsColumns, [[version, serverID, readOnly]]),
         AuroraTopologyReader.topologyQuery: Scripted.resultSet(topologyColumns, topology)]
    }

    static let twoInstances: [RelationalRow] = [
        ["puggledb-test-instance-2", "8f3a6c1e-1d2b-4c5d-9e8f-0a1b2c3d4e5f", "3.5", "12.25", "2026-12-01 12:00:00.250000"],
        ["puggledb-test-instance-1", "MASTER_SESSION_ID", "7.75", "0", "2026-12-01 12:00:00.500000"],
    ]

    @Test("A writer’s facts and topology are read, the writer first and readers by name: catches the reader shown as the writer")
    func writer() async throws {
        let log = LockedValue<[String]>([])
        let connection = AuroraScripted.connection(Self.aurora(topology: Self.twoInstances), log: log)
        let info = try #require(try await AuroraTopologyReader().info(reading: connection))
        #expect(info.auroraVersion == "3.10.2" && info.majorLine == 3 && info.serverID == "puggledb-test-instance-1" && info.isWriter)
        #expect(info.topology.map(\.serverID) == ["puggledb-test-instance-1", "puggledb-test-instance-2"])
        #expect(info.writer?.serverID == "puggledb-test-instance-1" && info.readers.map(\.serverID) == ["puggledb-test-instance-2"])
        let reader = info.topology[1]
        #expect(reader.sessionID == "8f3a6c1e-1d2b-4c5d-9e8f-0a1b2c3d4e5f" && !reader.isWriter && reader.cpuPercent == 3.5 && reader.replicaLagMs == 12.25)
        #expect(reader.lastUpdate == Date(timeIntervalSince1970: 1_796_126_400.25))
        #expect(log.value == [AuroraTopologyReader.instanceQuery, AuroraTopologyReader.topologyQuery])
        #expect(abs(info.readAt.timeIntervalSinceNow) < 60)
    }

    @Test("The exact SQL is what the Aurora stand-in rewrites: catches the reader and the stand-in drifting apart")
    func statements() {
        #expect(AuroraTopologyReader.instanceQuery == "SELECT @@aurora_version, @@aurora_server_id, @@innodb_read_only")
        #expect(AuroraTopologyReader.topologyQuery == "SELECT SERVER_ID, SESSION_ID, CPU, REPLICA_LAG_IN_MILLISECONDS, LAST_UPDATE_TIMESTAMP FROM "
            + "information_schema.replica_host_status")
    }

    @Test("A reader instance is read as a reader, on 8.4’s four-part versions too: catches line 8 read as 0 or innodb_read_only ignored")
    func reader() async throws {
        let log = LockedValue<[String]>([])
        let replies = Self.aurora(version: "8.4.7.1", serverID: "puggledb-test-84-instance-2", readOnly: "1", topology: Self.twoInstances)
        let info = try #require(try await AuroraTopologyReader().info(reading: AuroraScripted.connection(replies, log: log)))
        #expect(!info.isWriter && info.majorLine == 8 && info.auroraVersion == "8.4.7.1" && info.serverID == "puggledb-test-84-instance-2")
        #expect(AuroraTopologyReader.flag("ON") && AuroraTopologyReader.flag(" true ") && !AuroraTopologyReader.flag("OFF") && !AuroraTopologyReader.flag(nil))
    }

    @Test("Plain MySQL gives nil without an error and without asking for a topology: catches every MySQL connection failing to open")
    func plainMySQL() async throws {
        let log = LockedValue<[String]>([])
        let replies = [AuroraTopologyReader.instanceQuery: AuroraScripted.error(1193, "Unknown system variable 'aurora_version'")]
        let info = try await AuroraTopologyReader().info(reading: AuroraScripted.connection(replies, log: log))
        #expect(info == nil && log.value == [AuroraTopologyReader.instanceQuery])
    }

    @Test("A server that knows aurora_version but not another variable is read a variable at a time: catches an Aurora server taken for plain MySQL")
    func oneVariableMissing() async throws {
        let log = LockedValue<[String]>([])
        var replies = Self.aurora(topology: [])
        replies[AuroraTopologyReader.instanceQuery] = AuroraScripted.error(1193, "Unknown system variable 'aurora_server_id'")
        replies["SELECT @@aurora_version"] = Scripted.resultSet(["@@aurora_version"], [["3.04.6"]])
        replies["SELECT @@aurora_server_id"] = AuroraScripted.error(1193, "Unknown system variable 'aurora_server_id'")
        replies["SELECT @@innodb_read_only"] = Scripted.resultSet(["@@innodb_read_only"], [["1"]])
        let info = try #require(try await AuroraTopologyReader().info(reading: AuroraScripted.connection(replies, log: log)))
        #expect(info.auroraVersion == "3.04.6" && info.serverID.isEmpty && !info.isWriter && info.topology.isEmpty)
    }

    @Test("Rows more than five minutes behind the newest are left out, the writer always stays, and an instance’s newest row wins: catches a deleted reader")
    func staleAndDuplicateRows() async throws {
        let log = LockedValue<[String]>([])
        let rows: [RelationalRow] = [
            ["puggledb-test-instance-3", "a", "1", "5", "2026-12-01 11:54:59"],
            ["puggledb-test-instance-2", "b", "2", "40", "2026-12-01 11:59:00"],
            ["puggledb-test-instance-2", "b", "4", "10", "2026-12-01 12:00:00"],
            ["puggledb-test-instance-1", "MASTER_SESSION_ID", "9", nil, "2026-12-01 11:40:00"],
            ["puggledb-test-instance-4", "d", nil, nil, nil],
            [nil, "e", "1", "1", "2026-12-01 12:00:00"],
        ]
        let info = try #require(try await AuroraTopologyReader().info(reading: AuroraScripted.connection(Self.aurora(topology: rows), log: log)))
        #expect(info.topology.map(\.serverID) == ["puggledb-test-instance-1", "puggledb-test-instance-2", "puggledb-test-instance-4"])
        #expect(info.topology[0].replicaLagMs == nil && info.topology[1].cpuPercent == 4 && info.topology[1].replicaLagMs == 10)
        #expect(info.topology[2].lastUpdate == nil && info.topology[2].cpuPercent == nil)
    }

    @Test("During a failover two writer rows can show, the fresher first: catches the old writer named as the writer")
    func twoWriters() {
        let rows: [RelationalRow] = [
            ["puggledb-test-instance-1", "MASTER_SESSION_ID", "1", "0", "2026-12-01 12:00:00"],
            ["puggledb-test-instance-2", "MASTER_SESSION_ID", "1", "0", "2026-12-01 12:00:05"],
        ]
        let topology = AuroraTopologyReader.current(rows.compactMap(AuroraTopologyReader.status(from:)))
        #expect(topology.map(\.serverID) == ["puggledb-test-instance-2", "puggledb-test-instance-1"] && topology.allSatisfy(\.isWriter))
    }

    @Test("A topology the server won’t show is empty, but a lost connection is thrown: catches a failover hidden behind an empty topology")
    func topologyErrors() async throws {
        let log = LockedValue<[String]>([])
        var replies = Self.aurora(topology: [])
        replies[AuroraTopologyReader.topologyQuery] = AuroraScripted.error(1109, "Unknown table 'REPLICA_HOST_STATUS' in information_schema", sqlState: "42S02")
        let info = try #require(try await AuroraTopologyReader().info(reading: AuroraScripted.connection(replies, log: log)))
        #expect(info.isWriter && info.topology.isEmpty)

        let lost = ScriptedRelationalConnection(database: "") { sql, _, _ in
            guard sql == AuroraTopologyReader.instanceQuery else { throw MySQLServerError(code: 2013, message: "Lost connection to MySQL server during query") }
            return Scripted.resultSet(Self.factsColumns, [["3.10.2", "puggledb-test-instance-1", "0"]])
        }
        await #expect(throws: MySQLServerError.self) { try await AuroraTopologyReader().info(reading: lost) }
    }

    @Test("Other errors reading the facts are thrown as the server’s: catches a dropped connection read as plain MySQL")
    func factErrors() async throws {
        let dropped = ScriptedRelationalConnection(database: "") { _, _, _ in throw DatabaseError.connection(message: "The connection was reset.") }
        await #expect(throws: DatabaseError.self) { try await AuroraTopologyReader().info(reading: dropped) }
        let log = LockedValue<[String]>([])
        let denied = AuroraScripted.connection([AuroraTopologyReader.instanceQuery: AuroraScripted.error(1227, "Access denied", sqlState: "42000")], log: log)
        let error = await #expect(throws: RelationalStatementError.self) { try await AuroraTopologyReader().info(reading: denied) }
        #expect(error?.serverMessage.number == 1227)
    }

    @Test("Timestamps read as UTC with or without fractions and with a T, and nonsense reads as nothing: catches lag judged hours off")
    func timestamps() {
        #expect(AuroraTopologyReader.utcDate("2026-12-01 12:00:00") == Date(timeIntervalSince1970: 1_796_126_400))
        #expect(AuroraTopologyReader.utcDate("2026-12-01T12:00:00.5") == Date(timeIntervalSince1970: 1_796_126_400.5))
        let micro = AuroraTopologyReader.utcDate("2026-12-01 12:00:00.000001")?.timeIntervalSince1970 ?? 0
        #expect(abs(micro - 1_796_126_400.000001) < 0.000_01)
        #expect(AuroraTopologyReader.utcDate("yesterday") == nil && AuroraTopologyReader.utcDate("2026-12-01") == nil)
        #expect(AuroraTopologyReader.utcDate("2026-12-01 12:00:xx") == nil)
    }
}
