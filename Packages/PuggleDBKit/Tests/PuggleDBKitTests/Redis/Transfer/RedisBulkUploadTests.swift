import Foundation
import Testing
@testable import PuggleDBKit

/// Bulk upload: a file of commands read a line at a time, split as Redis’s own command line splits them, and run in
/// pipelines, every reply counted against its line.
@Suite("Redis bulk upload", .timeLimit(.minutes(1)))
struct RedisBulkUploadTests {
    private func upload(_ text: String, into redis: FakeRedis, database: Int = 0, chunkSize: Int = ChunkSize.standard,
                        stop: TransferStopSignal = TransferStopSignal()) async throws -> TransferReport {
        try await RedisBulkUpload(input: .text(text), database: database).run(session: redis.session(), stop: stop, progress: { _ in }, chunkSize: chunkSize)
    }

    @Test("Commands run as written, quotes and \\xHH escapes read as bytes, comments and blank lines passed over: catches a quoted space splitting an argument")
    func runsCommands() async throws {
        let redis = FakeRedis()
        let text = """
        # sample data
        SET plain value

          SET "a key" "line\\none"
        SET 'single' 'it\\'s'
        SET bin "\\x00\\xff"
        RPUSH list a b "c d"
        """
        let report = try await upload(text, into: redis)
        #expect(report.documents == 5 && report.failed == 0 && report.issues.isEmpty)
        #expect(redis.entry("plain")?.value == .string(Data("value".utf8)))
        #expect(redis.entry("a key")?.value == .string(Data("line\none".utf8)))
        #expect(redis.entry("single")?.value == .string(Data("it's".utf8)))
        #expect(redis.entry("bin")?.value == .string(Data([0x00, 0xFF])))
        #expect(redis.entry("list")?.value == .list([Data("a".utf8), Data("b".utf8), Data("c d".utf8)]))
    }

    @Test("A line holding bytes that aren't UTF-8 is split byte by byte and sent as it is: catches binary keys turned into U+FFFD")
    func rawBytes() async throws {
        let redis = FakeRedis()
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("raw.txt")
        try (Data("SET ".utf8) + Data([0xC3, 0x28, 0xFF]) + Data(" \"q\\x41 b\"\nSET next 1\n".utf8)).write(to: file)
        let report = try await RedisBulkUpload(input: .file(file)).run(session: redis.session())
        #expect(report.documents == 2 && report.failed == 0)
        #expect(redis.entry(Data([0xC3, 0x28, 0xFF]))?.value == .string(Data("qA b".utf8)))
        #expect(redis.entry("next")?.value == .string(Data("1".utf8)))
    }

    @Test("The byte splitter reads every UTF-8 line exactly as RedisCommandLine does: catches the two drifting apart", arguments: [
        "SET key value", "  GET   spaced  ", #"SET "a key" "line\nbreak""#, #"SET 'it\'s' x"#, #"ECHO "\x41\x42""#, #"ECHO a"b c""#, "", #"ECHO """#,
        #"SET "open"#, #"SET "a"b"#, "caf\u{E9} \u{2615}", #"X "\q\"\\" 'a\b'"#,
    ])
    func splitterParity(_ line: String) {
        let contract = Result { try RedisCommandLine.split(line) }
        let bytes = Result { try RedisBulkUploadSplitter.split(Array(line.utf8)) }
        switch (contract, bytes) {
        case (.success(let a), .success(let b)): #expect(a == b)
        case (.failure(let a), .failure(let b)): #expect((a as? RedisCommandLineError) == (b as? RedisCommandLineError))
        default: Issue.record("The splitters disagree on \(line)")
        }
    }

    @Test("Failures name their lines: the server's refusal, a line that doesn't read, a command that can't run in an upload: catches errors counted but not placed")
    func failuresNameLines() async throws {
        let redis = FakeRedis()
        let text = "SET a 1\nNOSUCH x\nSET \"open\nSUBSCRIBE news\nCLIENT REPLY OFF\nINCRBY\nSET b 2\n"
        let report = try await upload(text, into: redis)
        #expect(report.documents == 2 && report.failed == 5)
        #expect(report.issues.map(\.location) == ["line 2", "line 3", "line 4", "line 5", "line 6"])
        #expect(report.issues[0].message.hasPrefix("unknown command 'NOSUCH'"))
        #expect(report.issues[1].message.hasPrefix("A quote isn’t closed."))
        #expect(report.issues[2].message == "“SUBSCRIBE” can’t run in an upload: it waits for messages instead of answering once.")
        #expect(report.issues[3].message.contains("CLIENT REPLY"))
    }

    @Test("Commands go in pipelines of 10,000, and fewer when their arguments are large: catches a whole file sent as one pipeline")
    func batches() async throws {
        let redis = FakeRedis()
        let counting = PipelineCountingSession(redis.session())
        let text = (1...25_000).map { "SET k\($0) v" }.joined(separator: "\n")
        let report = try await RedisBulkUpload(input: .text(text)).run(session: counting, stop: TransferStopSignal(), progress: { _ in }, chunkSize: 4096)
        #expect(report.documents == 25_000)
        #expect(counting.pipelineSizes == [10_000, 10_000, 5_000])
        #expect(redis.keyspace().count == 25_000)

        // A pipeline goes early once its arguments reach the byte limit: here 3,000 bytes, lines of about 1,000.
        let large = String(repeating: "x", count: 1_000)
        let bigCounting = PipelineCountingSession(FakeRedis().session())
        _ = try await RedisBulkUpload(input: .text((1...5).map { "SET big\($0) \(large)" }.joined(separator: "\n")))
            .run(session: bigCounting, stop: TransferStopSignal(), progress: { _ in }, chunkSize: ChunkSize.standard, batchBytes: 3_000)
        #expect(bigCounting.pipelineSizes == [3, 2])
    }

    @Test("Lines cut across the file's chunks, CRLF endings and a byte-order mark read as whole lines: catches a command split at a chunk's edge")
    func chunkEdges() async throws {
        let redis = FakeRedis()
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("commands.txt")
        try (Data([0xEF, 0xBB, 0xBF]) + Data("SET first \"one two\"\r\nSET second 2\r\n\r\nSET third 3".utf8)).write(to: file)
        let report = try await RedisBulkUpload(input: .file(file)).run(session: redis.session(), stop: TransferStopSignal(), progress: { _ in }, chunkSize: 3)
        #expect(report.documents == 3 && report.failed == 0)
        #expect(redis.entry("first")?.value == .string(Data("one two".utf8)))
        #expect(redis.entry("third")?.value == .string(Data("3".utf8)))

        let utf16 = folder.appendingPathComponent("utf16.txt")
        try (Data([0xFF, 0xFE]) + "SET wide café\n".data(using: .utf16LittleEndian)!).write(to: utf16)
        _ = try await RedisBulkUpload(input: .file(utf16)).run(session: redis.session())
        #expect(redis.entry("wide")?.value == .string(Data("café".utf8)))
    }

    @Test("On one server the commands run on a connection of their own, so SELECT holds for the lines after it: catches commands after SELECT landing in the first database")
    func selectAndTransactions() async throws {
        let redis = FakeRedis()
        let session = redis.session()
        let report = try await RedisBulkUpload(input: .text("SET a 0\nSELECT 2\nSET b 2\n"), database: 1).run(session: session)
        #expect(report.failed == 0 && report.documents == 3)
        #expect(redis.entry("a", database: 1) != nil && redis.entry("b", database: 2) != nil && redis.entry("b", database: 1) == nil)
        #expect(session.openedConnections.count == 1 && session.openedConnections[0].isClosed)
        #expect(session.openedConnections[0].name == "PuggleDB upload")
    }

    @Test("In a cluster each command goes by its key, and transactions, SELECT and AUTH are refused line by line: catches MULTI queued on one node and EXEC run on another")
    func cluster() async throws {
        let redis = FakeRedis(nodes: FakeRedis.clusterNodes)
        let session = redis.session()
        let report = try await RedisBulkUpload(input: .text("SET a 1\nMULTI\nSET b 2\nEXEC\nSELECT 0\nAUTH user pass\nSCRIPT DEBUG YES\nSCRIPT DEBUG NO\n"))
            .run(session: session)
        #expect(report.documents == 2 && report.failed == 6)
        #expect(report.issues.map(\.location) == ["line 2", "line 4", "line 5", "line 6", "line 7", "line 8"])
        #expect(report.issues[2].message == "“SELECT” can’t run in an upload to a cluster, which has only database 0.")
        #expect(report.issues[4].message == "“SCRIPT DEBUG” can’t run in an upload: it starts the Lua debugger.")
        #expect(session.openedConnections.isEmpty)
        #expect(session.sent.allSatisfy { $0.node == nil })
        await #expect(throws: TransferError(RedisExportPlanning.clusterDatabase)) {
            _ = try await RedisBulkUpload(input: .text("SET a 1"), database: 3).run(session: session)
        }
    }

    @Test("A transaction whose commands failed counts its EXEC as failed: catches errors inside EXEC's answer reported as success")
    func transactionErrors() async throws {
        let session = ScriptedRedisSession { command, _, _ in
            switch command.name {
            case "EXEC": .array([.ok, .error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value"))])
            case "MULTI": .ok
            default: .simple("QUEUED")
            }
        }
        let report = try await RedisBulkUpload(input: .text("MULTI\nSET a 1\nLPUSH a x\nEXEC\n")).run(session: session)
        #expect(report.documents == 3 && report.failed == 1)
        #expect(report.issues.first?.message == "1 of the transaction’s 2 commands failed: WRONGTYPE Operation against a key holding the wrong kind of value")
    }

    @Test("Stop ends the upload before its next pipeline, keeping what ran: catches a stop that waits for the whole file")
    func stopping() async throws {
        let redis = FakeRedis()
        let stop = TransferStopSignal()
        // The server’s answer to the first pipeline’s last command asks for the stop.
        let session = ScriptedRedisSession(profile: RedisProfile(name: "Fake"), server: redis.server, nodes: redis.nodes) { command, database, node in
            if command.description == "SET k10000 v" { stop.stop() }
            return redis.respond(command, database: database, node: node)
        }
        let text = (1...30_000).map { "SET k\($0) v" }.joined(separator: "\n")
        let report = try await RedisBulkUpload(input: .text(text)).run(session: session, stop: stop)
        #expect(report.wasStopped && report.documents == 10_000)
        #expect(redis.keyspace().count == 10_000)

        let stopped = TransferStopSignal()
        stopped.stop()
        let none = try await RedisBulkUpload(input: .text("SET a 1")).run(session: redis.session(), stop: stopped)
        #expect(none.wasStopped && none.documents == 0)
    }

    @Test("Progress counts commands and the file's bytes, and names the line: catches an upload that shows nothing while it runs")
    func progress() async throws {
        let redis = FakeRedis()
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("many.txt")
        try Data((1...12_000).map { "SET k\($0) v\n" }.joined().utf8).write(to: file)
        let seen = LockedValue<[TransferProgress]>([])
        _ = try await RedisBulkUpload(input: .file(file)).run(session: redis.session(), progress: { progress in seen.withLock { $0.append(progress) } })
        let last = try #require(seen.value.last)
        #expect(last.documents == 12_000 && last.bytes == last.expectedBytes && last.fraction == 1)
        #expect(seen.value.first?.expectedBytes == Int64(try Data(contentsOf: file).count))
    }
}
