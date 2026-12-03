import Foundation
import Testing
@testable import PuggleDBKit

/// Where Amazon Aurora MySQL and MySQL meet the rest of PuggleDB: saved connections, saved queries, the connector’s
/// registry entry, and tasks.
@Suite("MySQL seams", .timeLimit(.minutes(1)))
struct MySQLSeamTests {
    static let clusterHost = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Connections.json")
    }

    // MARK: The library

    @Test("Aurora MySQL and MySQL connections save under their own kinds and the mysql key, and read back with their tags: catches an Aurora connection lost or read as MySQL")
    func libraryRoundTrip() throws {
        let url = temporaryFile()
        var aurora = SavedConnection(mySQL: MySQLProfile(name: "Pug Aurora", kind: .auroraMySQL, host: Self.clusterHost, authentication: .awsIAM(user: "jane_iam")))
        aurora.tags = [ConnectionTag(key: "env", value: "production")]
        let folder = ConnectionFolder(name: "AWS")
        let mysql = SavedConnection(mySQL: MySQLProfile(name: "Local", host: "127.0.0.1", port: 13380), folderID: folder.id)
        let library = ConnectionLibrary(folders: [folder], connections: [aurora, mysql])
        try ConnectionLibraryStore(fileURL: url).save(library)
        let json = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(json.contains(#""kind" : "auroramysql""#) && json.contains(#""mysql" : {"#))
        let loaded = ConnectionLibraryStore(fileURL: url).load()
        #expect(loaded.problem == nil && loaded.library == library)
        #expect(loaded.library.connections.map(\.kind) == [.auroraMySQL, .mySQL])
    }

    @Test("An entry’s kind decides between Aurora MySQL and MySQL, and an Aurora entry always has AWS settings: catches a hand-edited file losing the cluster’s region")
    func entryKindWins() throws {
        let url = temporaryFile()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let id = UUID().uuidString
        let json = #"{"schemaVersion": 1, "folders": [], "connections": [{"kind": "auroramysql", "mysql": {"id": "\#(id)", "host": "\#(Self.clusterHost)"}}]}"#
        try Data(json.utf8).write(to: url)
        let profile = try #require(ConnectionLibraryStore(fileURL: url).load().library.connections.first?.mySQL)
        #expect(profile.kind == .auroraMySQL && profile.aws?.region == "us-east-1")
    }

    @Test("A saved connection reads and writes its MySQL settings through the shared accessors, and both MySQL tiles can be chosen: catches the MySQL or Aurora tile switched off")
    func savedConnection() {
        var saved = SavedConnection(mySQL: MySQLProfile(kind: .auroraMySQL, host: Self.clusterHost, database: "shop", isReadOnly: true))
        #expect(saved.mySQL?.host == Self.clusterHost && saved.sqlServer == nil && saved.kind == .auroraMySQL && saved.kind.windowKind == .mySQL)
        #expect(saved.displayName == Self.clusterHost + "/shop" && saved.serverDescription == Self.clusterHost && saved.isReadOnly && saved.name.isEmpty)
        saved.color = .purple
        saved.lastConnectedAt = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(saved.mySQL?.color == .purple && saved.mySQL?.lastConnectedAt != nil && saved.id == saved.mySQL?.id)
        let copy = saved.duplicate(id: ConnectionProfile.ID(UUID()))
        #expect(copy.id != saved.id && copy.mySQL?.lastConnectedAt == nil && copy.kind == .auroraMySQL)
        #expect(DatabaseKind.auroraMySQL.isSupported && DatabaseKind.mySQL.isSupported)
    }

    // MARK: Queries and the connector

    @Test("MySQL queries are kept as written under their own kind: catches a saved MySQL query read back as T-SQL")
    func queryBody() throws {
        let body = QueryBody.mySQL("SELECT * FROM orders WHERE id = 1;\nSHOW WARNINGS")
        #expect(body.kind == .mySQL && body.kind.displayName == "MySQL Query" && body.text == "SELECT * FROM orders WHERE id = 1;\nSHOW WARNINGS")
        let data = try JSONEncoder().encode(body)
        #expect(try JSONDecoder().decode(QueryBody.self, from: data) == body)
        #expect(String(decoding: data, as: UTF8.self).contains(#""kind":"mySQL""#))
    }

    @Test("The MySQL connector takes only MySQL connections, and says so for others: catches a SQL Server connection sent to the MySQL client")
    func connectorUnwraps() async {
        let connector = MySQLConnector(appVersion: "test")
        let other = SavedConnection(sqlServer: SQLServerProfile(name: "Shop"))
        await #expect(throws: DatabaseError.configuration(message: "“Shop” isn’t an Amazon Aurora MySQL or MySQL connection.")) {
            _ = try await connector.connect(other, secrets: ConnectionSecrets())
        }
    }

    // MARK: Tasks

    @Test("Tasks on Aurora MySQL connections pass the check every relational session goes through, without sending anything: catches MySQL tasks refused once they’re built")
    func tasksPassMySQL() async throws {
        let session = ScriptedRelationalSession(kind: .auroraMySQL, dialect: MySQLDialect(server: nil), serverDescription: "Amazon Aurora MySQL 3.10.2 (MySQL 8.0.42)",
                                                serverVersion: "8.0.42", user: "admin", defaultDatabase: "", databases: [RelationalDatabase(name: "shop")]) { _, _, _ in [] }
        let execution = TaskExecution(sessions: { throw TaskRunner.MissingConnection($0) }, postgresSessions: { throw TaskRunner.MissingConnection($0) },
                                      postgresServices: .standard, redisSessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in session },
                                      calendar: TaskTest.newYork, started: TaskTest.runTime, stop: TransferStopSignal(), progress: { _ in })
        #expect(throws: Never.self) { try execution.refuseUnbuiltMySQLTasks(session) }
        #expect(try await execution.relationalSession(TaskTest.id("aurora")) === session)
        #expect(session.calls.isEmpty)
    }

    @Test("Other kinds’ sessions pass the MySQL check, and MySQL’s own tasks refuse other kinds: catches SQL Server tasks refused as MySQL")
    func taskSessions() async throws {
        let sqlServer = ScriptedRelationalSession { _, _, _ in [] }
        let execution = TaskExecution(sessions: { throw TaskRunner.MissingConnection($0) }, postgresSessions: { throw TaskRunner.MissingConnection($0) },
                                      postgresServices: .standard, redisSessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in sqlServer },
                                      calendar: TaskTest.newYork, started: TaskTest.runTime, stop: TransferStopSignal(), progress: { _ in })
        #expect(throws: Never.self) { try execution.refuseUnbuiltMySQLTasks(sqlServer) }
        #expect(try await execution.relationalSession(TaskTest.id("local")) === sqlServer)
        await #expect(throws: TransferError("Its connection isn’t an Amazon Aurora MySQL or MySQL connection.")) {
            _ = try await execution.mySQLSession(TaskTest.id("local"))
        }
    }
}
