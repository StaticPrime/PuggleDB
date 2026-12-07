import Compression
import Foundation
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer

private func events(_ stream: AsyncThrowingStream<RelationalEvent, any Error>) async throws -> [RelationalEvent] {
    var events: [RelationalEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

private func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
    events.flatMap { event -> [RelationalRow] in
        if case .rows(let batch) = event { return batch.rows }
        return []
    }
}

/// Waits up to two seconds for `condition`.
private func eventually(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<200 where !condition() {
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Suite("Snowflake client, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeScriptedClientTests {
    // MARK: Signing in

    @Test("A refused sign-in fails the signing-in step with Snowflake's reason, after reaching the account")
    func refusedSignIn() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { _ in Server.failure("390100", "Incorrect username or password was specified.") }
        let steps = LockedValue<[ConnectionTestStep]>([])
        let error = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector().test(server.profile(), secrets: ConnectionSecrets(password: "wrong")) { step in steps.withLock { $0.append(step) } }
        }
        #expect(error?.reason == .signInRefused)
        #expect(error?.code == 390100)
        #expect(steps.value.last { $0.kind == .connecting }?.outcome == .succeeded)
        let failed = try #require(steps.value.last)
        #expect(failed.kind == .authenticating)
        #expect(failed.outcome == .failed)
        #expect(failed.detail.contains("user or the password is wrong"))
        let data = Server.loginData(try #require(server.requests(to: Server.loginPath).first))
        #expect(data["ACCOUNT_NAME"] as? String == "PUGGLE")
        #expect(data["LOGIN_NAME"] as? String == "alice")
        #expect(data["PASSWORD"] as? String == "wrong")
        #expect((data["SESSION_PARAMETERS"] as? [String: Any])?["CLIENT_VALIDATE_DEFAULT_PARAMETERS"] as? Bool == true)
    }

    @Test("Key pairs sign in with a JWT, programmatic access tokens with the token, and the profile's context goes along")
    func tokens() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        var profile = server.profile(authentication: .keyPair(keyFileName: "rsa_key.p8"))
        profile.database = "SALES"
        profile.warehouse = "WH"
        let key = Data(SnowflakeKeyPairTests.encryptedKey.utf8)
        let session = try await SnowflakeConnector().open(profile, secrets: ConnectionSecrets(privateKey: key, privateKeyPassphrase: "puggle"))
        await session.disconnect()
        profile.authentication = .programmaticAccessToken
        let second = try await SnowflakeConnector().open(profile, secrets: ConnectionSecrets(programmaticAccessToken: "pat-123"))
        await second.disconnect()
        let logins = server.requests(to: Server.loginPath)
        #expect(logins.count == 2)
        let jwt = Server.loginData(logins[0])
        #expect(jwt["AUTHENTICATOR"] as? String == "SNOWFLAKE_JWT")
        #expect((jwt["TOKEN"] as? String)?.split(separator: ".").count == 3)
        #expect(jwt["PASSWORD"] == nil)
        #expect(logins[0].query["databaseName"] == "SALES")
        #expect(logins[0].query["warehouse"] == "WH")
        let pat = Server.loginData(logins[1])
        #expect(pat["AUTHENTICATOR"] as? String == "PROGRAMMATIC_ACCESS_TOKEN")
        #expect(pat["TOKEN"] as? String == "pat-123")
        // Each session is signed out when the session disconnects.
        #expect(server.requests(to: Server.sessionPath).filter { $0.query["delete"] == "true" }.count == 2)
    }

    @Test("MFA asks for the passcode again with Snowflake's words when it's wrong, and keeps the MFA token")
    func passcode() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { request in
            let data = Server.loginData(request)
            guard data["AUTHENTICATOR"] as? String == "USERNAME_PASSWORD_MFA", data["PASSWORD"] as? String == "secret" else {
                return Server.failure("390100", "Incorrect username or password was specified.")
            }
            return data["PASSCODE"] as? String == "222222" ? Server.login(extra: ["mfaToken": "mfa-1"])
                : Server.failure("390127", "Incorrect passcode was specified.")
        }
        let interaction = SnowflakeScriptedInteraction(passcodes: ["111111", "222222"])
        let session = try await SnowflakeConnector(interaction: interaction).open(server.profile(authentication: .passwordWithMFA(.passcode)),
                                                                                    secrets: ConnectionSecrets(password: "secret"))
        await session.disconnect()
        #expect(interaction.problems.value == [nil, "Snowflake refused the passcode: it’s wrong or it expired."])
        #expect(interaction.kept.value == ["mfaToken=mfa-1"])
        #expect((Server.loginData(server.requests(to: Server.loginPath)[0])["SESSION_PARAMETERS"] as? [String: Any])?["CLIENT_REQUEST_MFA_TOKEN"] as? Bool == true)
    }

    @Test("MFA by push says it waits for the person while Snowflake holds the sign-in")
    func push() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { _ in
            try? await Task.sleep(for: .milliseconds(50))
            return Server.login()
        }
        let interaction = SnowflakeScriptedInteraction()
        let session = try await SnowflakeConnector(interaction: interaction).open(server.profile(authentication: .passwordWithMFA(.push)),
                                                                                    secrets: ConnectionSecrets(password: "secret"))
        await session.disconnect()
        #expect(interaction.waits.value == [.push, nil])
        #expect(Server.loginData(server.requests(to: Server.loginPath)[0])["PASSCODE"] == nil)
    }

    @Test("Nothing taking connections at the account's address is said as every kind says it, with the host and port")
    func refusedConnection() async throws {
        let port = try SSHTunnelListener.freePort()
        let profile = SnowflakeProfile(name: "Nothing There", account: "puggle", host: "127.0.0.1", port: Int(port), usesTLS: false, user: "alice")
        let steps = LockedValue<[ConnectionTestStep]>([])
        let error = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector().test(profile, secrets: ConnectionSecrets(password: "pw")) { step in steps.withLock { $0.append(step) } }
        }
        #expect(error?.reason == .unreachable)
        #expect(error?.serverMessage.message == "Couldn’t reach 127.0.0.1:\(port): connection refused.")
        #expect(steps.value.last?.kind == .connecting)
        #expect(steps.value.last?.outcome == .failed)
    }

    @Test("Proxies carry their credentials, and a refused token says which secret was wrong")
    func routes() throws {
        var profile = SnowflakeProfile(account: "myorg-myaccount", user: "alice")
        profile.proxy = ProxySettings(kind: .httpConnect, host: " proxy.example.com ", port: 3128, username: "puggle")
        let route = try #require(SnowflakeConnector.route(profile, secrets: ConnectionSecrets(proxyPassword: "pw")))
        #expect(route.kind == .httpConnect)
        #expect(route.host == "proxy.example.com")
        #expect(route.port == 3128)
        #expect(route.username == "puggle")
        #expect(route.password == "pw")
        let refusal = SnowflakeSignIn.refusal(code: 390100, message: "Incorrect username or password was specified.", authentication: .programmaticAccessToken)
        #expect(refusal.serverMessage.message.contains("programmatic access token"))
    }

    // MARK: Running

    @Test("A statement still running is polled until its result comes")
    func polling() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let polls = LockedValue(0)
        server.on(Server.queryPath) { _ in Server.running("q-1") }
        server.on("/queries/q-1/result") { _ in
            let count = polls.withLock { value -> Int in
                value += 1
                return value
            }
            return count < 2 ? Server.running("q-1") : Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["7"]])
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let result = try await events(connection.run("SELECT 7"))
        #expect(rows(result) == [["7"]])
        #expect(polls.value == 2)
        #expect(await connection.lastQueryID == "q-1")
        await connection.close()
        await session.disconnect()
    }

    @Test("Chunks are downloaded in order with their headers and without the session's token, only as far as rows are wanted")
    func chunks() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let base = server.baseURL
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            var extra: [String: Any] = [
                "total": 7,
                "chunks": [
                    ["url": base + "/chunks/1", "rowCount": 2, "uncompressedSize": 11],
                    ["url": base + "/chunks/2", "rowCount": 2, "uncompressedSize": 11],
                    ["url": base + "/chunks/3", "rowCount": 1, "uncompressedSize": 5],
                ],
            ]
            if sql.contains("KEYED") { extra["qrmk"] = "result-key" } else { extra["chunkHeaders"] = ["x-test-header": "abc"] }
            return Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["1"], ["2"]], extra: extra)
        }
        server.on("/chunks/1") { _ in TestHTTPServer.Response(status: 200, body: SnowflakeScriptedClientTests.gzip(#"["3"],["4"]"#)) }
        server.on("/chunks/2") { _ in TestHTTPServer.Response(status: 200, body: Data(#"["5"],["6"]"#.utf8)) }
        server.on("/chunks/3") { _ in TestHTTPServer.Response(status: 200, body: Data(#"["7"]"#.utf8)) }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")

        let all = try await events(connection.run("SELECT N FROM BIG"))
        #expect(rows(all) == [["1"], ["2"], ["3"], ["4"], ["5"], ["6"], ["7"]])
        #expect(all.last == .resultEnded(rowCount: 7, summary: "7 rows"))
        let downloads = server.requests(to: "/chunks/1") + server.requests(to: "/chunks/2") + server.requests(to: "/chunks/3")
        #expect(downloads.count == 3)
        #expect(downloads.allSatisfy { $0.headers["x-test-header"] == "abc" && $0.headers["authorization"] == nil })

        let first = try await events(connection.run("SELECT N FROM BIG", parameters: [], options: RelationalExecuteOptions(maxRows: 2)))
        #expect(rows(first) == [["1"], ["2"]])
        #expect(first.last == .resultEnded(rowCount: 7, summary: "7 rows"))
        #expect(server.requests(to: "/chunks/1").count == 1)

        _ = try await events(connection.run("SELECT N FROM KEYED"))
        let keyed = try #require(server.requests(to: "/chunks/1").last)
        #expect(keyed.headers["x-amz-server-side-encryption-customer-key"] == "result-key")
        #expect(keyed.headers["x-amz-server-side-encryption-customer-algorithm"] == "AES256")
        await connection.close()
        await session.disconnect()
    }

    @Test("Stopping a run asks Snowflake to abort the statement it sent")
    func cancelling() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { _ in
            // Each statement runs until an abort request for it comes.
            let number = server.requests(to: Server.queryPath).count
            for _ in 0..<300 where server.requests(to: Server.abortPath).count < number {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return Server.failure("000604", "SQL execution canceled", data: ["queryId": "q-slow", "sqlState": "57014"])
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")

        // The connection's Stop.
        let run = Task { try await events(connection.run("CALL SLOW()")) }
        try await eventually { !server.requests(to: Server.queryPath).isEmpty }
        await connection.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        let query = try #require(server.requests(to: Server.queryPath).first)
        let abort = Server.json(try #require(server.requests(to: Server.abortPath).first))
        #expect(abort["requestId"] as? String == query.query["requestId"])
        #expect(abort["sqlText"] as? String == "CALL SLOW()")

        // Cancelling the run's task.
        let second = Task { try await events(connection.run("CALL SLOW()")) }
        try await eventually { server.requests(to: Server.queryPath).count == 2 }
        second.cancel()
        _ = try? await second.value
        try await eventually { server.requests(to: Server.abortPath).count == 2 }
        #expect(server.requests(to: Server.abortPath).count == 2)
        await connection.close()
        await session.disconnect()
    }

    @Test("An expired session token is renewed with the master token, and the request sent again")
    func renewal() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            request.headers["authorization"] == "Snowflake Token=\"session-renewed\""
                ? Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["1"]])
                : Server.failure("390112", "Your session has expired. Please login again.")
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let result = try await session.query("SELECT 1", in: "")
        #expect(result.rows == [["1"]])
        let renew = try #require(server.requests(to: Server.renewPath).first)
        #expect(renew.headers["authorization"] == "Snowflake Token=\"master-1\"")
        #expect(Server.json(renew)["oldSessionToken"] as? String == "session-1")
        #expect(Server.json(renew)["requestType"] as? String == "RENEW")
        await session.disconnect()
    }

    @Test("A session that ended for good signs in again by itself, back in its context, and says so")
    func signsInAgain() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let logins = LockedValue(0)
        server.on(Server.loginPath) { _ in
            let count = logins.withLock { value -> Int in
                value += 1
                return value
            }
            // The third session, signed in again, starts with another warehouse.
            return Server.login(token: "session-\(count)", extra: count == 3 ? ["sessionInfo": ["databaseName": "SALES", "schemaName": "PUBLIC",
                                                                                                 "warehouseName": "OTHER_WH", "roleName": "ANALYST"]] : [:])
        }
        server.on(Server.queryPath) { request in
            // The dedicated connection's first session has ended.
            if request.headers["authorization"] == "Snowflake Token=\"session-2\"" { return Server.failure("390114", "Your session has expired.") }
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            if sql.hasPrefix("USE ") {
                return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x4330)
            }
            return Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["1"]])
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let result = try await events(connection.run("SELECT 1"))
        #expect(rows(result) == [["1"]])
        #expect(result.contains { if case .message(let message) = $0 { message.message.contains("signed in again") } else { false } })
        #expect(server.statements.contains("USE WAREHOUSE WH"))
        #expect(logins.value == 3)
        await connection.close()
        await session.disconnect()
    }

    @Test("A statement's error is a message with Snowflake's code, SQLSTATE and query ID; time limits and broken Arrow results end the run")
    func errors() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            let body = Server.json(request)
            switch body["sqlText"] as? String {
            case "SELECT * FROM NOPE":
                return Server.failure("002003", "SQL compilation error:\nObject 'NOPE' does not exist or not authorized.",
                                      data: ["sqlState": "42S02", "queryId": "q-err", "errorCode": "002003", "line": 1, "pos": 14])
            case "CALL LONG()":
                return Server.failure("000630", "Statement reached its statement or warehouse timeout of 2 second(s) and was canceled.",
                                      data: ["sqlState": "57014", "queryId": "q-long"])
            default:
                return Server.rows([Server.column("N", "fixed")], [], extra: ["queryResultFormat": "arrow", "rowsetBase64": "AAAA"])
            }
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")

        let failed = try await events(connection.run("SELECT * FROM NOPE"))
        guard case .message(let message) = try #require(failed.first) else {
            Issue.record("No message: \(failed)")
            return
        }
        #expect(message.isError)
        #expect(message.number == 2003)
        #expect(message.code == "42S02")
        #expect(message.line == 1)
        #expect(message.detail?.contains("q-err") == true)
        await #expect(throws: RelationalStatementError.self) { _ = try await connection.execute("SELECT * FROM NOPE") }

        let timeout = await #expect(throws: SnowflakeError.self) {
            _ = try await events(connection.run("CALL LONG()", parameters: [], options: RelationalExecuteOptions(timeout: .milliseconds(1500))))
        }
        #expect(timeout?.isTimeout == true)
        let parameters = Server.json(server.requests(to: Server.queryPath)[2])["parameters"] as? [String: Any]
        #expect(parameters?["STATEMENT_TIMEOUT_IN_SECONDS"] as? Int == 2)

        let arrow = await #expect(throws: SnowflakeError.self) { _ = try await events(connection.run("SELECT N FROM T")) }
        #expect(arrow?.reason == .invalidReply)
        await connection.close()
        await session.disconnect()
    }

    @Test("Several statements go as one request, and each one's result is read in order")
    func multipleStatements() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { _ in
            Server.rows([Server.column("multiple statement execution", "text")], [["Multiple statements executed successfully."]], type: 0xA000,
                        extra: ["resultIds": "c-1,c-2"])
        }
        server.on("/queries/c-1/result") { _ in Server.rows([Server.column("number of rows inserted", "fixed")], [["2"]], queryID: "c-1", type: 0x3100) }
        server.on("/queries/c-2/result") { _ in Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["5"]], queryID: "c-2") }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let result = try await events(connection.run("INSERT INTO T VALUES (1), (2); SELECT 5 AS N; -- done"))
        #expect(result.first == .rowsAffected(2, summary: "2 rows inserted"))
        #expect(rows(result) == [["5"]])
        let parameters = Server.json(try #require(server.requests(to: Server.queryPath).last))["parameters"] as? [String: Any]
        #expect(parameters?["MULTI_STATEMENT_COUNT"] as? Int == 0)
        await connection.close()
        await session.disconnect()
    }

    @Test("A submitted statement returns its query ID at once, and its result is read by that ID")
    func submitted() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { _ in Server.running("q-async", code: "333334") }
        server.on("/queries/q-async/result") { _ in Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["9"]], queryID: "q-async") }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let queryID = try await connection.submit("CALL BIG()", parameters: [])
        #expect(queryID == "q-async")
        #expect(Server.json(try #require(server.requests(to: Server.queryPath).first))["asyncExec"] as? Bool == true)
        #expect(rows(try await events(connection.result(ofQuery: queryID, options: RelationalExecuteOptions()))) == [["9"]])
        await connection.close()
        await session.disconnect()
    }

    // MARK: The pool

    @Test("The pool signs in another session only when work waits, works in the database asked for, and closes one left in a transaction")
    func pool() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            if sql.hasPrefix("USE DATABASE ") {
                return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x4310,
                                   extra: ["finalDatabaseName": String(sql.dropFirst("USE DATABASE ".count))])
            }
            if sql == "BEGIN" { return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x5100) }
            return Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["1"]])
        }
        let session = try await SnowflakeConnector().open(server.profile(keepsSessionAlive: true), secrets: ConnectionSecrets(password: "x"))
        _ = try await session.query("SELECT 1", in: "")
        #expect(server.requests(to: Server.loginPath).count == 1)

        async let slow: Int = session.withConnection(to: "") { connection in
            try await Task.sleep(for: .milliseconds(300))
            return 1
        }
        try await Task.sleep(for: .milliseconds(50))
        let quick = try await session.withConnection(to: "OTHER") { connection in connection.database }
        #expect(try await slow == 1)
        #expect(quick == "OTHER")
        #expect(server.requests(to: Server.loginPath).count == 2)
        #expect(server.statements.contains("USE DATABASE OTHER"))

        let deletes = server.requests(to: Server.sessionPath).count
        _ = try await session.withConnection(to: "") { connection in try await connection.execute("BEGIN") }
        try await eventually { server.requests(to: Server.sessionPath).count > deletes }
        #expect(server.requests(to: Server.sessionPath).count == deletes + 1)

        // Idle sessions are kept alive.
        await (session as? SnowflakeClientSession)?.beat(idleFor: .zero)
        #expect(server.requests(to: Server.heartbeatPath).count == 1)
        await session.disconnect()
    }

    static func gzip(_ text: String) -> Data {
        let body = Data(text.utf8)
        var member = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        member.append(SnowflakeStatementTests.deflate(body) ?? Data())
        var crc = CRC32()
        crc.update(Array(body))
        withUnsafeBytes(of: crc.value.littleEndian) { member.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { member.append(contentsOf: $0) }
        return member
    }
}
