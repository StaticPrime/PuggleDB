import Foundation
import Testing
@testable import PuggleDBKit

/// The client’s commands against MySQL 8.0: prepared statements, local files, warnings, resets, cancels, time limits,
/// big results and packets over 16 MB.
@Suite("Live: MySQL client features 8.0", .enabled(if: MySQLLive.isAvailable), .timeLimit(.minutes(5)))
struct LiveMySQLClientFeatureTests {
    /// A table with a column of every common type and one row of awkward values.
    private static let typesTable = """
        CREATE TABLE types (
            id INT PRIMARY KEY, ti TINYINT, si SMALLINT, mi MEDIUMINT, i INT, bi BIGINT, ubi BIGINT UNSIGNED, d DECIMAL(30,10),
            f FLOAT, db DOUBLE, dt DATE, tm TIME(6), dtm DATETIME(6), ts TIMESTAMP(3) NULL, y YEAR, c CHAR(4), vc VARCHAR(40), tx TEXT,
            bn BINARY(4), vb VARBINARY(8), bl BLOB, bt BIT(10), e ENUM('small','large'), st SET('a','b','c'), j JSON, g GEOMETRY,
            nothing INT NULL
        )
        """

    private static let typesRow = """
        INSERT INTO types VALUES (1, -128, -32768, -8388608, -2147483648, -9223372036854775808, 18446744073709551615,
            12345678901234567890.0123456789, 1.5, 0.25, '2026-12-01', '-837:12:34.000001', '2026-12-01 10:20:30.123456',
            '2026-12-01 10:20:30.125', 2026, 'ab', 'héllo 🐶', 'long text', 0x01020304, 0xCAFE, 0x00FF00, b'1010101010', 'large', 'a,c',
            '{"a": [1, 2], "b": null}', ST_GeomFromText('POINT(1 2)'), NULL)
        """

    @Test("A prepared statement’s binary rows read as the same text as the text protocol’s, for every common type: catches broken binary-row decoding or the NULL bitmap")
    func preparedRowsMatchTextRows() async throws {
        try await MySQLLive.withScratchDatabase("client_types", on: .mysql80) { session, database in
            _ = try await session.execute(Self.typesTable, in: database)
            _ = try await session.execute(Self.typesRow, in: database)
            let text = try await session.query("SELECT * FROM types WHERE id = 1", in: database)
            let binary = try await session.query("SELECT * FROM types WHERE id = ?", parameters: [RelationalParameter(value: "1")], in: database)
            #expect(text.columns.map(\.name) == binary.columns.map(\.name))
            #expect(text.rows.count == 1)
            #expect(binary.rows.count == 1)
            let names = text.columns.map(\.name)
            for (index, name) in names.enumerated() {
                #expect(binary.rows[0][index] == text.rows[0][index], "column \(name)")
            }
            let row = Dictionary(uniqueKeysWithValues: zip(names, text.rows[0]))
            #expect(row["ubi"] == "18446744073709551615")
            #expect(row["d"] == "12345678901234567890.0123456789")
            #expect(row["tm"] == "-837:12:34.000001")
            #expect(row["dtm"] == "2026-12-01 10:20:30.123456")
            #expect(row["ts"] == "2026-12-01 10:20:30.125")
            #expect(row["vc"] == "héllo 🐶")
            #expect(row["bn"] == "0x01020304")
            #expect(row["bt"] == "1010101010")
            #expect(row["st"] == "a,c")
            #expect(row["nothing"] == .some(nil))
            #expect(row["f"] == "1.5")
            #expect(row["db"] == "0.25")
        }
    }

    @Test("Parameters go in as strings the server converts, NULL through the bitmap, binary as bytes, and a count mismatch is an error: catches broken COM_STMT_EXECUTE")
    func parametersRoundTrip() async throws {
        try await MySQLLive.withScratchDatabase("client_params", on: .mysql80) { session, database in
            _ = try await session.execute("CREATE TABLE p (id INT PRIMARY KEY, n DECIMAL(10,2), s VARCHAR(20), b VARBINARY(4), d DATETIME)", in: database)
            let binary = RelationalColumnType(name: "varbinary(4)", category: .binary)
            let inserted = try await session.execute(
                "INSERT INTO p VALUES (?, ?, ?, ?, ?)",
                parameters: [RelationalParameter(value: "7"), RelationalParameter(value: "3.25"), RelationalParameter(value: "it’s"),
                             RelationalParameter(value: "0xDEADBEEF", type: binary), RelationalParameter(value: nil)],
                in: database
            )
            #expect(inserted.last?.rowsAffected == 1)
            let row = try await session.query("SELECT id, n, s, b, d FROM p", in: database)
            #expect(row.rows == [["7", "3.25", "it’s", "0xDEADBEEF", nil]])
            do {
                _ = try await session.execute("SELECT ?, ?", parameters: [RelationalParameter(value: "1")], in: database)
                Issue.record("A count mismatch should fail")
            } catch let error as any RelationalServerError {
                #expect(error.serverMessage.message.contains("2 placeholders"))
            }
        }
    }

    @Test("CALL returns each of its result sets and then its count: catches a client that stops after the first result")
    func callReturnsSeveralResults() async throws {
        try await MySQLLive.withScratchDatabase("client_call", on: .mysql80) { session, database in
            _ = try await session.execute("CREATE PROCEDURE two() BEGIN SELECT 1 AS a; SELECT 2 AS b, 3 AS c; END", in: database)
            let results = try await session.execute("CALL two()", in: database)
            #expect(results.count == 3)
            #expect(results[0].rows == [["1"]])
            #expect(results[1].columns.map(\.name) == ["b", "c"])
            #expect(results[1].rows == [["2", "3"]])
            #expect(!results[2].hasResultSet)
            let prepared = try await session.execute("CALL two()", parameters: [], in: database)
            #expect(prepared.count == 3)
        }
    }

    @Test("LOAD DATA LOCAL INFILE sends the registered file and refuses any other name the server asks for: catches a client that sends files it wasn’t given")
    func localInfile() async throws {
        try await MySQLLive.withScratchDatabase("client_infile", on: .mysql80) { session, database in
            _ = try await session.execute("CREATE TABLE f (id INT, name VARCHAR(20))", in: database)
            let connection = try await session.openConnection(database: database)
            await connection.setLocalFileProvider { name in
                guard name == "puggledb-import.csv" else { throw DatabaseError.invalidWrite(message: "PuggleDB chose another file.") }
                return AsyncThrowingStream { continuation in
                    continuation.yield(Data("1,one\n2,two\n".utf8))
                    continuation.yield(Data("3,three\n".utf8))
                    continuation.finish()
                }
            }
            let loaded = try await connection.execute("LOAD DATA LOCAL INFILE 'puggledb-import.csv' INTO TABLE f FIELDS TERMINATED BY ','")
            #expect(loaded.last?.rowsAffected == 3)
            do {
                _ = try await connection.execute("LOAD DATA LOCAL INFILE '/etc/passwd' INTO TABLE f")
                Issue.record("Another file should be refused")
            } catch let error as any RelationalServerError {
                #expect(error.serverMessage.message.contains("/etc/passwd"))
            }
            let count = try await connection.query("SELECT COUNT(*) FROM f")
            #expect(count.rows == [["3"]])
            await connection.setLocalFileProvider(nil)
            do {
                _ = try await connection.execute("LOAD DATA LOCAL INFILE 'puggledb-import.csv' INTO TABLE f")
                Issue.record("Without a provider, every request should be refused")
            } catch is any RelationalServerError {}
            await connection.close()
        }
    }

    @Test("A connection that fetches warnings reports them as messages after the statement: catches warnings that never show")
    func warnings() async throws {
        let session = try await MySQLLive.session(for: .mysql80)
        defer { Task { await session.disconnect() } }
        let connection = try await session.openConnection(database: "")
        await connection.setFetchesWarnings(true)
        var messages: [RelationalMessage] = []
        for try await event in connection.run("SELECT CAST('abc' AS SIGNED) AS n") {
            if case .message(let message) = event { messages.append(message) }
        }
        #expect(messages.contains { $0.severity == .warning && $0.number == 1292 })
        await connection.setFetchesWarnings(false)
        var quiet: [RelationalMessage] = []
        for try await event in connection.run("SELECT CAST('abc' AS SIGNED) AS n") {
            if case .message(let message) = event { quiet.append(message) }
        }
        #expect(quiet.isEmpty)
        await connection.close()
    }

    @Test("Reset clears user variables and temporary tables, ping answers, and USE reports the new database: catches broken COM_RESET_CONNECTION, COM_PING or session tracking")
    func resetPingAndUse() async throws {
        try await MySQLLive.withScratchDatabase("client_reset", on: .mysql80) { session, database in
            let connection = try await session.openConnection(database: "")
            #expect(await connection.currentDatabase == "")
            var changed: String?
            for try await event in connection.run("USE `\(database)`") {
                if case .databaseChanged(let name) = event { changed = name }
            }
            #expect(changed == database)
            #expect(await connection.currentDatabase == database)
            _ = try await connection.execute("SET @x = 5")
            _ = try await connection.execute("CREATE TEMPORARY TABLE tmp (a INT)")
            _ = try await connection.execute("BEGIN")
            #expect(await connection.transactionStatus == .inTransaction)
            try await connection.reset()
            #expect(await connection.transactionStatus == .idle)
            let x = try await connection.query("SELECT @x")
            #expect(x.rows == [[nil]])
            do {
                _ = try await connection.execute("SELECT * FROM tmp")
                Issue.record("The temporary table should be gone")
            } catch is any RelationalServerError {}
            try await connection.ping()
            await connection.close()
        }
    }

    @Test("Cancelling a running statement stops it on the server and the connection goes on: catches a cancel that hangs or breaks the connection")
    func cancel() async throws {
        let session = try await MySQLLive.session(for: .mysql80)
        defer { Task { await session.disconnect() } }
        let connection = try await session.openConnection(database: "")
        let started = ContinuousClock.now
        let task = Task {
            try await connection.execute("SELECT SLEEP(30)")
        }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(started.duration(to: .now) < .seconds(15))
        let after = try await connection.query("SELECT 'still here'")
        #expect(after.rows == [["still here"]])
        let cancelled = Task { try await connection.execute("SELECT SLEEP(30)") }
        try await Task.sleep(for: .milliseconds(500))
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        await connection.close()
    }

    @Test("A statement past its time limit is stopped and throws a timeout: catches a limit that’s ignored")
    func timeout() async throws {
        let session = try await MySQLLive.session(for: .mysql80)
        defer { Task { await session.disconnect() } }
        let started = ContinuousClock.now
        do {
            _ = try await session.execute("SELECT SLEEP(20)", parameters: [], in: "", options: RelationalExecuteOptions(timeout: .seconds(1)))
            Issue.record("The statement should time out")
        } catch let error as MySQLServerError {
            #expect(error.isTimeout)
        }
        #expect(started.duration(to: .now) < .seconds(15))
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
    }

    @Test("A big result streams in batches without being kept whole, and maxRows keeps the first rows while counting all: catches buffering or a wrong count")
    func bigResults() async throws {
        let session = try await MySQLLive.session(for: .mysql80)
        defer { Task { await session.disconnect() } }
        let sql = "WITH RECURSIVE seq(n) AS (SELECT 0 UNION ALL SELECT n + 1 FROM seq WHERE n < 999) SELECT a.n * 1000 + b.n AS v FROM seq a CROSS JOIN seq b WHERE b.n < 200"
        let counter = LockedValue((rows: 0, batches: 0, largest: 0))
        let summary = try await session.withConnection(to: "") { connection in
            try await connection.stream(sql, parameters: [], batchSize: 5_000, columns: { columns in
                #expect(columns.map(\.name) == ["v"])
            }, rows: { batch in
                counter.withLock { $0 = ($0.rows + batch.count, $0.batches + 1, max($0.largest, batch.count)) }
            })
        }
        #expect(counter.value.rows == 200_000)
        #expect(counter.value.batches >= 40)
        #expect(counter.value.largest <= 5_000)
        #expect(summary == "200000 rows in set")
        let cut = try await session.execute(sql, parameters: [], in: "", options: RelationalExecuteOptions(maxRows: 100))
        #expect(cut.last?.rows.count == 100)
        #expect(cut.last?.rowsAffected == 200_000)
        #expect(cut.last?.isCut == true)
    }

    @Test("Values over 16 MB come back whole and statements over 16 MB go out whole, in pieces: catches broken packet splitting either way")
    func packetsOver16MB() async throws {
        let session = try await MySQLLive.session(for: .mysql80)
        defer { Task { await session.disconnect() } }
        let size = 17 * 1024 * 1024 + 3
        let result = try await session.query("SELECT REPEAT('x', \(size)) AS big, 'after' AS tail", in: "")
        #expect(result.rows.first?.first??.utf8.count == size)
        #expect(result.rows.first?.last == "after")
        let literal = String(repeating: "y", count: size)
        let length = try await session.query("SELECT LENGTH('\(literal)') AS n", in: "")
        #expect(length.rows == [[String(size)]])
        // One command byte, "SELECT LENGTH('" and "')" around the literal: 18 bytes besides it.
        let exact = String(repeating: "z", count: 0xFF_FFFF - 18)
        let exactLength = try await session.query("SELECT LENGTH('\(exact)')", in: "")
        #expect(exactLength.rows == [[String(exact.count)]], "a statement that fills a packet exactly ends with an empty one")
        let cut = try await session.execute("SELECT REPEAT('x', \(size)) AS big", parameters: [], in: "", options: RelationalExecuteOptions(maxValueLength: 10))
        #expect(cut.last?.rows == [["xxxxxxxxxx"]])
        #expect(cut.last?.truncatedCells == [RelationalCellIndex(row: 0, column: 0)])
    }

    @Test("A caching_sha2_password account signs in without TLS by encrypting its password with the server’s RSA key: catches a broken RSA path")
    func cachingSHA2OverRSA() async throws {
        let admin = try await MySQLLive.session(for: .mysql80)
        defer { Task { await admin.disconnect() } }
        let user = "puggledb_t_client_rsa_" + String(format: "%08x", UInt32(clamping: Int(Date().timeIntervalSince1970)))
        _ = try await admin.execute("CREATE USER '\(user)'@'%' IDENTIFIED WITH caching_sha2_password BY 'Rsa-Test-Pass-1'", in: "")
        do {
            var profile = MySQLLive.profile(for: .mysql80, user: user)
            profile.tlsMode = .disabled
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: ConnectionSecrets(password: "Rsa-Test-Pass-1"))
            #expect(session.server.tlsVersion == nil)
            #expect(try await session.query("SELECT CURRENT_USER()", in: "").rows.first?.first??.hasPrefix(user) == true)
            await session.disconnect()
            var wrong = profile
            wrong.authentication = .password(user: user)
            do {
                _ = try await MySQLConnector(appVersion: "test").connect(wrong, secrets: ConnectionSecrets(password: "wrong"))
                Issue.record("A wrong password should be refused")
            } catch let error as DatabaseError {
                guard case .configuration(let message) = error else { throw error }
                #expect(message.contains("refused the sign-in as \(user)"))
            }
        } catch {
            _ = try? await admin.execute("DROP USER IF EXISTS '\(user)'@'%'", in: "")
            throw error
        }
        _ = try await admin.execute("DROP USER IF EXISTS '\(user)'@'%'", in: "")
    }

    @Test("A read-only connection refuses writes and turning read-only off before sending them, and its session is read-only on the server too, so a write that got past the check would still be refused: catches a write that gets through")
    func readOnlyConnections() async throws {
        try await MySQLLive.withScratchDatabase("client_readonly", on: .mysql80) { session, database in
            _ = try await session.execute("CREATE TABLE t (id INT)", in: database)
            var profile = MySQLLive.profile(for: .mysql80, database: database)
            profile.isReadOnly = true
            let readOnly = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
            #expect(try await readOnly.query("SELECT @@transaction_read_only", in: database).rows == [["1"]])
            #expect(try await readOnly.query("SELECT COUNT(*) FROM t", in: database).rows == [["0"]])
            await #expect(throws: DatabaseError.self) { _ = try await readOnly.execute("INSERT INTO t VALUES (2)", in: database) }
            await #expect(throws: DatabaseError.self) { _ = try await readOnly.execute("SET transaction_read_only = OFF", in: database) }
            // What a stored function called from a SELECT would do, which no statement check can see: the server refuses it.
            let connection = try await readOnly.openConnection(database: database) as! MySQLClientConnection
            await #expect {
                _ = try await connection.runInternal("INSERT INTO t VALUES (3)")
            } throws: { error in
                (error as? MySQLServerError)?.code == 1792
            }
            await connection.close()
            await readOnly.disconnect()
            #expect(try await session.query("SELECT COUNT(*) FROM t", in: database).rows == [["0"]])
        }
    }

    @Test("An IAM sign-in never goes out without TLS: catches a token sent in clear text")
    func iamNeedsTLS() async throws {
        var profile = MySQLLive.profile(for: .mysql80)
        profile.authentication = .awsIAM(user: "jane_iam")
        profile.tlsMode = .disabled
        profile.aws = MySQLAWSSettings(region: "us-east-1", credentials: .accessKey(accessKeyID: "AKIAPUGGLEDBTEST0001"))
        let secrets = ConnectionSecrets(awsSecretAccessKey: "PuggleDBTestSecretAccessKey0000000000001")
        do {
            _ = try await MySQLConnector(appVersion: "test").connect(profile, secrets: secrets)
            Issue.record("An IAM sign-in without TLS should be refused")
        } catch let error as DatabaseError {
            guard case .configuration(let message) = error else { throw error }
            #expect(message.contains("only over TLS"))
        }
    }

    @Test("Verify Identity accepts the server as localhost and as 127.0.0.1, both on its certificate: catches a host check that reads the common name or misses IP addresses")
    func verifyIdentityNames() async throws {
        guard let caPEM = MySQLLive.caPEM, let address = MySQLLive.address(of: .mysql80) else { return }
        let port = MySQLLive.hostAndPort(address).port
        for host in ["localhost", "127.0.0.1"] {
            var profile = MySQLLive.profile(for: .mysql80)
            profile.host = host
            profile.port = port
            profile.tlsMode = .verifyIdentity
            profile.certificateAuthorities = .custom(CACertificate(fileName: "ca.pem", pem: caPEM))
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
            #expect(session.server.tlsVersion != nil, "host \(host)")
            await session.disconnect()
        }
    }

    @Test("Verify Identity refuses a name the certificate doesn’t list, Verify CA takes it, and the system’s authorities refuse the test CA: catches checks that pass anything")
    func verifyIdentityRefusals() async throws {
        guard let caPEM = MySQLLive.caPEM, let address = MySQLLive.address(of: .mysql80) else { return }
        let (host, port) = MySQLLive.hostAndPort(address)
        try await AWSTestHooks.withOverrides(hosts: ["db.puggledb.test": (host, port)]) {
            var profile = MySQLLive.profile(for: .mysql80)
            profile.host = "db.puggledb.test"
            profile.port = port
            profile.tlsMode = .verifyIdentity
            profile.certificateAuthorities = .custom(CACertificate(fileName: "ca.pem", pem: caPEM))
            do {
                _ = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
                Issue.record("A name the certificate doesn’t list should be refused")
            } catch let error as DatabaseError {
                guard case .configuration(let message) = error else { throw error }
                #expect(message.contains("isn’t valid for db.puggledb.test"))
            }
            profile.tlsMode = .verifyCA
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
            await session.disconnect()
            profile.tlsMode = .verifyIdentity
            profile.host = "localhost"
            profile.certificateAuthorities = .system
            do {
                _ = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
                Issue.record("The test CA isn’t one the Mac trusts")
            } catch let error as DatabaseError {
                guard case .configuration = error else { throw error }
            }
        }
    }
}

/// What MySQL 8.4 refuses, set up like Aurora MySQL 8.4.
@Suite("Live: MySQL client features 8.4", .enabled(if: MySQLLive.is84Available), .timeLimit(.minutes(5)))
struct LiveMySQLClientFeature84Tests {
    @Test("8.4 refuses a connection without TLS, and the client says to choose a TLS mode: catches a raw server error")
    func refusesPlainConnections() async throws {
        var profile = MySQLLive.profile(for: .mysql84)
        profile.tlsMode = .disabled
        do {
            _ = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
            Issue.record("8.4 should refuse a plain connection")
        } catch let error as DatabaseError {
            guard case .configuration(let message) = error else { throw error }
            #expect(message.contains("takes only TLS connections"))
        }
    }

    @Test("LOAD DATA LOCAL INFILE is refused by 8.4, whose local_infile is off, with advice: catches a raw refusal or a file sent anyway")
    func localInfileRefused() async throws {
        try await MySQLLive.withScratchDatabase("client_infile84", on: .mysql84) { session, database in
            _ = try await session.execute("CREATE TABLE f (id INT)", in: database)
            #expect(!session.server.localInfile)
            let connection = try await session.openConnection(database: database)
            let sent = LockedValue(false)
            await connection.setLocalFileProvider { _ in
                sent.set(true)
                return AsyncThrowingStream { $0.finish() }
            }
            do {
                _ = try await connection.execute("LOAD DATA LOCAL INFILE 'x.csv' INTO TABLE f")
                Issue.record("8.4 should refuse local files")
            } catch let error as RelationalStatementError {
                #expect([1148, 3948].contains(error.serverMessage.number ?? 0))
                #expect(error.serverMessage.hint?.contains("local_infile") == true)
            }
            #expect(!sent.value)
            await connection.close()
        }
    }

    @Test("A prepared statement and its binary rows work over 8.4’s TLS: catches a difference between the versions")
    func preparedOn84() async throws {
        let session = try await MySQLLive.session(for: .mysql84)
        defer { Task { await session.disconnect() } }
        let result = try await session.query("SELECT ? + 1 AS n, CAST(? AS DATETIME(3)) AS t",
                                             parameters: [RelationalParameter(value: "41"), RelationalParameter(value: "2026-12-01 01:02:03.004")],
                                             in: "")
        #expect(result.rows == [["42", "2026-12-01 01:02:03.004"]])
    }
}
