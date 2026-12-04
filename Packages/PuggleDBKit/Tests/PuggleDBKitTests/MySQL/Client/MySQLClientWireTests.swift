import CryptoKit
import Foundation
import Security
import Testing
@testable import PuggleDBKit

@Suite("MySQL client wire", .timeLimit(.minutes(1)))
struct MySQLClientWireTests {
    // MARK: Packets

    @Test("A short payload is one packet with its length and sequence ID: catches a wrong header")
    func framesShortPayload() {
        let (bytes, next) = MySQLPackets.frame([0x03, 0x41, 0x42], sequenceID: 7)
        #expect(bytes == [3, 0, 0, 7, 0x03, 0x41, 0x42])
        #expect(next == 8)
    }

    @Test("A payload that fills a packet exactly is followed by an empty one, and a longer one continues: catches a 16 MB boundary the server reads wrong")
    func framesLongPayloads() throws {
        let exact = [UInt8](repeating: 0x61, count: MySQLPackets.maximumPayload)
        let (framed, next) = MySQLPackets.frame(exact, sequenceID: 0)
        #expect(framed.count == 4 + exact.count + 4)
        #expect(Array(framed[0..<4]) == [0xFF, 0xFF, 0xFF, 0])
        #expect(Array(framed.suffix(4)) == [0, 0, 0, 1])
        #expect(next == 2)
        var assembler = MySQLPacketAssembler()
        assembler.append(framed)
        let packet = try #require(try assembler.next())
        #expect(packet.payload.count == exact.count)
        #expect(packet.sequenceID == 1)
        #expect(try assembler.next() == nil)

        let longer = [UInt8](repeating: 0x62, count: MySQLPackets.maximumPayload + 5)
        let (pieces, after) = MySQLPackets.frame(longer, sequenceID: 255)
        #expect(after == 1, "sequence IDs wrap from 255 to 0")
        var reader = MySQLPacketAssembler()
        // Bytes arrive in small chunks.
        var offset = 0
        var result: MySQLPacket?
        while offset < pieces.count, result == nil {
            let end = min(offset + 65_536, pieces.count)
            reader.append(Array(pieces[offset..<end]))
            offset = end
            result = try reader.next()
        }
        #expect(result?.payload.count == longer.count)
        #expect(result?.sequenceID == 0)
    }

    @Test("A long packet whose pieces come out of order is refused: catches reassembling the wrong bytes")
    func refusesOutOfOrderPieces() {
        var assembler = MySQLPacketAssembler()
        var bytes: [UInt8] = [0xFF, 0xFF, 0xFF, 3] + [UInt8](repeating: 1, count: MySQLPackets.maximumPayload)
        bytes += [1, 0, 0, 9, 2]
        assembler.append(bytes)
        #expect(throws: MySQLProtocolError.self) { _ = try assembler.next() }
    }

    @Test("A long packet’s first piece is numbered from its last and its length, and what’s sent ends with its last packet’s number: catches a long reply, or one after a long write, taken for one numbered wrongly")
    func sequenceIDs() throws {
        #expect(MySQLPacket(sequenceID: 4, payload: [1, 2]).firstSequenceID == 4)
        #expect(MySQLPacket(sequenceID: 1, payload: [UInt8](repeating: 0, count: MySQLPackets.maximumPayload)).firstSequenceID == 0)
        let (pieces, next) = MySQLPackets.frame([UInt8](repeating: 0x62, count: MySQLPackets.maximumPayload + 5), sequenceID: 255)
        var assembler = MySQLPacketAssembler()
        assembler.append(pieces)
        let packet = try #require(try assembler.next())
        #expect(packet.sequenceID == 0)
        #expect(packet.firstSequenceID == 255)
        #expect(MySQLPacket.lastSequenceID(in: pieces) == 0)
        #expect(next == 1)
        #expect(MySQLPacket.lastSequenceID(in: MySQLPackets.frame([3], sequenceID: 0).bytes + MySQLPackets.frame([], sequenceID: 7).bytes) == 7)
        #expect(MySQLPacket.lastSequenceID(in: []) == nil)
    }

    @Test("A greeting not numbered 0 is refused with a sentence before PuggleDB signs in: catches a server or proxy that lost count taken at its word")
    func refusesMisnumberedGreeting() async throws {
        let server = try await ScriptedMySQLServer.start { $0.greetingSequence = 5 }
        defer { server.stop() }
        let refused = await #expect(throws: DatabaseError.self) { _ = try await server.session() }
        #expect(refused?.errorDescription?.contains("didn’t answer like a MySQL server (its greeting was numbered 5 where 0 was due)") == true,
                "\(refused?.errorDescription ?? "")")
        #expect(server.signIns.isEmpty)
    }

    @Test("A sign-in reply numbered past where it’s due ends the connection with a sentence: catches a server or proxy that lost count taken as signing PuggleDB in")
    func refusesMisnumberedSignInReply() async throws {
        let server = try await ScriptedMySQLServer.start { $0.signInOKShift = 3 }
        defer { server.stop() }
        let refused = await #expect(throws: DatabaseError.self) { _ = try await server.session() }
        #expect(refused?.errorDescription?.contains("sent a sign-in reply PuggleDB couldn’t read (a reply was numbered ") == true, "\(refused?.errorDescription ?? "")")
    }

    @Test("A reply numbered past where it’s due ends the connection with a sentence, and an error numbered so is the server ending it, while the session goes on: catches rows from a server or proxy that lost count taken as the statement’s",
          arguments: [false, true])
    func refusesMisnumberedReply(isError: Bool) async throws {
        let farewell = "The client was disconnected by the server because of inactivity. See wait_timeout and interactive_timeout for configuring this behavior."
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                guard request.sql == "SELECT lost" else { return .text(["v"], [["1"]]) }
                // An error a server sent before it read the statement is numbered 0; the reply was due as 1.
                return isError ? .misnumbered(.error(4031, farewell), by: 255) : .misnumbered(.text(["v"], [["2"]]), by: 76)
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(to: "")
        let refused = await #expect(throws: DatabaseError.self) { _ = try await connection.query("SELECT lost") }
        let sentence = isError ? "ended the connection: \(farewell)" : "sent data PuggleDB couldn’t read (a reply was numbered 77 where 1 was due), so the connection was closed."
        #expect(refused?.errorDescription?.contains(sentence) == true, "\(refused?.errorDescription ?? "")")
        #expect(refused?.isConnectionFailure == true)
        await #expect(throws: DatabaseError.self) { _ = try await connection.query("SELECT 1") }
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("While signing in, a packet that says it’s larger than a megabyte is refused as soon as it says so, before its bytes come, and so is one put together from pieces: catches a hostile server filling the Mac’s memory before anyone signed in")
    func refusesLargeSignInPackets() throws {
        var signIn = MySQLPacketAssembler(limit: MySQLPackets.largestSignInPayload)
        signIn.append([0x01, 0x00, 0x10, 2])
        #expect(throws: MySQLProtocolError("a packet is larger than 1 MB")) { _ = try signIn.next() }
        var fits = MySQLPacketAssembler(limit: MySQLPackets.largestSignInPayload)
        fits.append([0x00, 0x00, 0x10, 2] + [UInt8](repeating: 7, count: 1 << 20))
        #expect(try fits.next()?.payload.count == 1 << 20)
        var pieces = MySQLPacketAssembler(limit: MySQLPackets.maximumPayload + 10)
        pieces.append([0xFF, 0xFF, 0xFF, 1] + [UInt8](repeating: 7, count: MySQLPackets.maximumPayload))
        #expect(try pieces.next() == nil)
        pieces.append([11, 0, 0, 2])
        #expect(throws: MySQLProtocolError.self) { _ = try pieces.next() }
    }

    @Test("Length-encoded integers round-trip at every width boundary, and 0xFB reads as NULL: catches a wrong prefix")
    func lengthEncodedIntegers() throws {
        for value: UInt64 in [0, 250, 251, 65_535, 65_536, 16_777_215, 16_777_216, UInt64.max] {
            var writer = MySQLWriter()
            writer.writeLengthEncodedInteger(value)
            var reader = MySQLReader(writer.bytes)
            #expect(try reader.readLengthEncodedInteger() == value)
            #expect(reader.isAtEnd)
        }
        var null = MySQLReader([0xFB])
        #expect(try null.readLengthEncodedInteger() == nil)
        var short = MySQLReader([0xFC, 0x01])
        #expect(throws: MySQLProtocolError.self) { _ = try short.readLengthEncodedInteger() }
    }

    // MARK: The handshake

    @Test("A greeting reads back its version, connection ID, 20-byte scramble, capabilities and plug-in: catches a misread greeting")
    func readsGreeting() throws {
        let scramble = Array("abcdefghijklmnopqrst".utf8)
        let sent = MySQLGreeting(serverVersion: "8.0.42", connectionID: 4711, scramble: scramble,
                                 capabilities: [.protocol41, .secureConnection, .pluginAuth, .ssl, .deprecateEOF], authPlugin: "caching_sha2_password")
        let read = try MySQLGreeting(sent.packet)
        #expect(read.serverVersion == "8.0.42")
        #expect(read.connectionID == 4711)
        #expect(read.scramble == scramble)
        #expect(read.capabilities.contains(.ssl))
        #expect(read.capabilities.contains(.deprecateEOF))
        #expect(read.authPlugin == "caching_sha2_password")
        #expect(read.handshakeCollation == 255)
    }

    @Test("utf8mb4_0900_ai_ci is asked for from MySQL 8, utf8mb4_general_ci from older servers and MariaDB: catches a collation the server doesn’t know")
    func handshakeCollation() {
        func greeting(_ version: String) -> MySQLGreeting {
            MySQLGreeting(serverVersion: version, connectionID: 1, scramble: [], capabilities: [], authPlugin: "")
        }
        #expect(greeting("8.4.7").handshakeCollation == 255)
        #expect(greeting("5.7.44-log").handshakeCollation == 45)
        #expect(greeting("5.5.5-11.4.2-MariaDB").handshakeCollation == 45)
        #expect(greeting("5.5.5-11.4.2-MariaDB").isMariaDB)
    }

    @Test("A greeting that’s an error is the server refusing the connection, read without a SQLSTATE: catches a refusal read as a protocol error")
    func greetingRefusal() throws {
        var writer = MySQLWriter()
        writer.write(0xFF)
        writer.writeUInt16(1040)
        writer.write(Array("Too many connections".utf8))
        do {
            _ = try MySQLGreeting(writer.bytes)
            Issue.record("An error greeting should throw")
        } catch let refusal as MySQLGreetingRefusal {
            #expect(refusal.error.code == 1040)
            #expect(refusal.error.sqlState == "HY000")
            #expect(refusal.error.message == "Too many connections")
        }
        #expect(throws: MySQLProtocolError.self) { _ = try MySQLGreeting([9, 0x41, 0]) }
    }

    @Test("The handshake response carries the account, the answer, the database, the plug-in and the attributes, and the SSLRequest is its first 32 bytes: catches a misplaced field")
    func handshakeResponse() throws {
        let capabilities = MySQLHandshakeResponse.wanted(localFiles: true).union(.ssl)
        let answer = [UInt8](repeating: 7, count: 300)
        let packet = MySQLHandshakeResponse.packet(capabilities: capabilities, collation: 255, user: "admin", authResponse: answer, database: "shop",
                                                   plugin: "caching_sha2_password", attributes: [("_client_name", "PuggleDB"), ("program_name", "PuggleDB")])
        let parsed = try MySQLHandshakeResponse.parse(packet)
        #expect(!parsed.isSSLRequest)
        #expect(parsed.user == "admin")
        #expect(parsed.authResponse == answer, "answers over 250 bytes need the length-encoded form")
        #expect(parsed.database == "shop")
        #expect(parsed.plugin == "caching_sha2_password")
        #expect(parsed.attributes == ["_client_name": "PuggleDB", "program_name": "PuggleDB"])
        #expect(parsed.capabilities.contains(.foundRows))
        #expect(parsed.capabilities.contains(.localFiles))
        #expect(!parsed.capabilities.contains(.multiStatements))
        let ssl = MySQLHandshakeResponse.sslRequest(capabilities: capabilities, collation: 255)
        #expect(ssl.count == 32)
        #expect(Array(packet.prefix(32)) == ssl)
        #expect(try MySQLHandshakeResponse.parse(ssl).isSSLRequest)
        #expect(!MySQLHandshakeResponse.wanted(localFiles: false).contains(.localFiles))
    }

    // MARK: Replies

    @Test("An OK packet reads its counts, status, warnings, info and the new database from session tracking: catches a lost USE or count")
    func readsOK() throws {
        var entry = MySQLWriter()
        entry.writeLengthEncodedString("shop")
        var block = MySQLWriter()
        block.write(1)
        block.writeLengthEncodedBytes(entry.bytes)
        var writer = MySQLWriter()
        writer.write(0)
        writer.writeLengthEncodedInteger(3)
        writer.writeLengthEncodedInteger(42)
        writer.writeUInt16(MySQLServerStatus([.autocommit, .inTransaction, .sessionStateChanged]).rawValue)
        writer.writeUInt16(2)
        writer.writeLengthEncodedString("Rows matched: 3")
        writer.writeLengthEncodedBytes(block.bytes)
        let ok = try MySQLOK(writer.bytes, capabilities: [.protocol41, .sessionTrack])
        #expect(ok.affectedRows == 3)
        #expect(ok.lastInsertID == 42)
        #expect(ok.status.contains(.inTransaction))
        #expect(ok.warnings == 2)
        #expect(ok.info == "Rows matched: 3")
        #expect(ok.sessionChanges == [.schema("shop")])
        let bare = try MySQLOK([0, 0, 0, 2, 0, 0, 0], capabilities: [.protocol41, .sessionTrack])
        #expect(bare.info.isEmpty)
    }

    @Test("ERR packets read their number, SQLSTATE and message; EOF packets their warnings and status: catches misread errors")
    func readsErrorsAndEOF() throws {
        let error = try MySQLErrorPacket(ScriptedMySQLError(code: 1146, sqlState: "42S02", message: "Table 'shop.t' doesn't exist").packet)
        #expect(error.code == 1146)
        #expect(error.sqlState == "42S02")
        #expect(error.message == "Table 'shop.t' doesn't exist")
        #expect(error.relationalMessage.number == 1146)
        #expect(error.relationalMessage.code == "42S02")
        let eof = try MySQLEOF([0xFE, 1, 0, 0x0A, 0])
        #expect(eof.warnings == 1)
        #expect(eof.status.contains(.moreResultsExist))
    }

    @Test("The response tracker follows a result with EOF packets, then another result, then an error: catches a client that loses its place")
    func tracksResponses() throws {
        var tracker = MySQLResponseTracker(capabilities: [.protocol41])
        func packet(_ payload: [UInt8]) -> MySQLPacket { MySQLPacket(sequenceID: 1, payload: payload) }
        guard case .columnCount(1) = try tracker.consume(packet([1]), readsColumns: true) else { Issue.record("column count"); return }
        guard case .column(let column?, isLast: false) = try tracker.consume(packet(MySQLColumnDefinition(name: "a", type: .long).packet), readsColumns: true)
        else { Issue.record("column"); return }
        #expect(column.name == "a")
        guard case .columnsEnded = try tracker.consume(packet([0xFE, 0, 0, 2, 0]), readsColumns: true) else { Issue.record("EOF"); return }
        guard case .row = try tracker.consume(packet([1, 0x31]), readsColumns: true) else { Issue.record("row"); return }
        guard case .endOfRows(let status, _, nil) = try tracker.consume(packet([0xFE, 0, 0, 0x0A, 0]), readsColumns: true) else { Issue.record("end"); return }
        #expect(status.contains(.moreResultsExist))
        #expect(tracker.phase == .response)
        guard case .error(let error) = try tracker.consume(packet(ScriptedMySQLError(code: 1317, message: "x").packet), readsColumns: true)
        else { Issue.record("error"); return }
        #expect(error.code == 1317)
        #expect(tracker.isFinished)
    }

    // MARK: Sign-in plug-ins

    @Test("mysql_native_password’s answer passes the check a server makes with only SHA1(SHA1(password)): catches a wrong scramble formula")
    func nativeScramble() {
        let scramble = Array("0123456789abcdefghij".utf8)
        let answer = MySQLAuthPlugin.nativeScramble(password: "Pug-Test-Pass-1", scramble: scramble)
        let stored = Array(Insecure.SHA1.hash(data: Array(Insecure.SHA1.hash(data: Array("Pug-Test-Pass-1".utf8)))))
        var hasher = Insecure.SHA1()
        hasher.update(data: scramble)
        hasher.update(data: stored)
        let stage1 = zip(answer, Array(hasher.finalize())).map { $0 ^ $1 }
        #expect(Array(Insecure.SHA1.hash(data: stage1)) == stored)
        #expect(MySQLAuthPlugin.nativeScramble(password: "", scramble: scramble).isEmpty)
    }

    @Test("caching_sha2_password’s answer passes the check a server makes with SHA256(SHA256(password)): catches a wrong fast-auth formula")
    func cachingSHA2Scramble() {
        let scramble = Array("klmnopqrstuvwxyz0123".utf8)
        let answer = MySQLAuthPlugin.cachingSHA2Scramble(password: "Pug-Test-Pass-1", scramble: scramble)
        let stored = Array(SHA256.hash(data: Array(SHA256.hash(data: Array("Pug-Test-Pass-1".utf8)))))
        var hasher = SHA256()
        hasher.update(data: stored)
        hasher.update(data: scramble)
        let stage1 = zip(answer, Array(hasher.finalize())).map { $0 ^ $1 }
        #expect(Array(SHA256.hash(data: stage1)) == stored)
        #expect(MySQLAuthPlugin.cachingSHA2Scramble(password: "", scramble: scramble).isEmpty)
    }

    @Test("The password encrypted with the server’s RSA key decrypts to itself XOR the scramble, from either PEM form: catches a wrong padding or key format")
    func rsaEncryption() throws {
        let scramble = Array("ABCDEFGHIJKLMNOPQRST".utf8)
        for pem in [ScriptedMySQLServer.publicKeyPEM, Self.pkcs1PEM()] {
            let encrypted = try MySQLAuthPlugin.rsaEncrypted(password: "s3cret", scramble: scramble, publicKeyPEM: pem)
            let plain = try #require(SecKeyCreateDecryptedData(ScriptedMySQLServer.rsaKey, .rsaEncryptionOAEPSHA1, Data(encrypted) as CFData, nil) as Data?)
            let unmasked = [UInt8](plain).enumerated().map { $0.element ^ scramble[$0.offset % scramble.count] }
            #expect(unmasked == Array("s3cret".utf8) + [0])
        }
        #expect(throws: MySQLAuthError.self) {
            _ = try MySQLAuthPlugin.rsaEncrypted(password: "x", scramble: scramble, publicKeyPEM: Array("not a key".utf8))
        }
    }

    private static func pkcs1PEM() -> [UInt8] {
        let key = SecKeyCopyPublicKey(ScriptedMySQLServer.rsaKey)!
        let der = SecKeyCopyExternalRepresentation(key, nil)! as Data
        return Array("-----BEGIN RSA PUBLIC KEY-----\n\(der.base64EncodedString(options: .lineLength64Characters))\n-----END RSA PUBLIC KEY-----\n".utf8)
    }

    // MARK: TLS

    @Test("Each TLS mode starts TLS, goes on without it or refuses, by whether the server offers it: catches Preferred refusing or Required going on in clear")
    func tlsDecisions() {
        #expect(MySQLTLSPlan.decision(mode: .disabled, serverOffersTLS: true) == .plain)
        #expect(MySQLTLSPlan.decision(mode: .preferred, serverOffersTLS: true) == .startTLS)
        #expect(MySQLTLSPlan.decision(mode: .preferred, serverOffersTLS: false) == .plain)
        for mode in [MySQLTLSMode.required, .verifyCA, .verifyIdentity] {
            #expect(MySQLTLSPlan.decision(mode: mode, serverOffersTLS: true) == .startTLS)
            #expect(MySQLTLSPlan.decision(mode: mode, serverOffersTLS: false) == .refuse)
        }
    }

    @Test("Preferred and Required don’t check certificates, Verify CA checks the authority and Verify Identity the name too, against the profile’s authorities: catches checks off when they should be on")
    func tlsPlans() throws {
        func plan(_ mode: MySQLTLSMode, _ authorities: MySQLCertificateAuthorities = .system) throws -> MySQLTLSPlan {
            try MySQLTLSPlan(profile: MySQLProfile(host: "db.example.com", tlsMode: mode, certificateAuthorities: authorities), secrets: ConnectionSecrets())
        }
        #expect(try plan(.disabled).options == nil)
        #expect(try plan(.preferred).options?.allowsInvalidCertificates == true)
        #expect(try plan(.required).options?.allowsInvalidCertificates == true)
        let ca = try plan(.verifyCA, .custom(try ScriptedMySQLServer.certificateAuthority()))
        #expect(ca.options?.allowsInvalidCertificates == false)
        #expect(ca.options?.allowsInvalidHostnames == true)
        #expect(ca.options?.trustedCertificates?.certificates.count == 1)
        let identity = try plan(.verifyIdentity, .amazonRDS)
        #expect(identity.options?.allowsInvalidHostnames == false)
        #expect((identity.options?.trustedCertificates?.certificates.count ?? 0) >= 100)
        #expect(throws: DatabaseError.self) {
            _ = try plan(.verifyCA, .custom(CACertificate(fileName: "bad.pem", pem: "nothing")))
        }
    }

    // MARK: Settings and sentences

    @Test("Init statements split at semicolons outside quotes, backticks and comments: catches a statement cut inside a string")
    func splitsInitStatements() {
        let statements = MySQLInitStatements.split("""
            SET @a = 'x;y'; SET @b = "it\\"s;" -- a comment; still a comment
            ;SELECT `we;ird` /* c;d */ FROM t; # trailing; comment
            """)
        #expect(statements == ["SET @a = 'x;y'", "SET @b = \"it\\\"s;\" -- a comment; still a comment", "SELECT `we;ird` /* c;d */ FROM t"])
        #expect(MySQLInitStatements.split("  ;; ").isEmpty)
        #expect(MySQLInitStatements.split("/* only a comment */; -- and another").isEmpty, "the server refuses an empty query")
        #expect(MySQLInitStatements.split("SET @a = 1 -- note") == ["SET @a = 1 -- note"])
    }

    @Test("A quote or a backslash is escaped whatever joins it: catches a time zone, SQL mode or password whose quote a combining mark hides")
    func quoting() {
        let mark = "\u{301}"
        let quote = "a'" + mark + "b", backslash = "a" + "\\" + mark + "b"
        #expect(MySQLConnectionFactory.literal(quote).unicodeScalars.elementsEqual(("'a''" + mark + "b'").unicodeScalars))
        #expect(MySQLConnectionFactory.literal(backslash).unicodeScalars.elementsEqual(("'a" + "\\" + "\\" + mark + "b'").unicodeScalars))
        #expect(MySQLConnectionFactory.literal(backslash, backslashEscapes: false).unicodeScalars.elementsEqual(("'" + backslash + "'").unicodeScalars))
        let zone = MySQLSessionOptions(timeZone: quote).setStatements.last ?? ""
        #expect(zone.unicodeScalars.elementsEqual(("SET time_zone = 'a''" + mark + "b'").unicodeScalars))
    }

    @Test("Init statements split where the server would end them: at a semicolon after a quote a combining mark follows, and after a comment that ends in a Windows line break: catches statements run together or lost")
    func initStatements() {
        let mark = "\u{301}"
        #expect(MySQLInitStatements.split("SET @a = 'x'" + mark + "; SET @b = 1").count == 2)
        #expect(MySQLInitStatements.split("-- note\r\nSET @a = 1;\r\nSET @b = 2") == ["-- note\r\nSET @a = 1", "SET @b = 2"])
    }

    @Test("Session settings join into one SET, with the isolation level apart: catches a SET the server can’t read")
    func combinesSessionSettings() {
        let statements = MySQLClientConnection.combined(MySQLSessionOptions(isolationLevel: .readCommitted, sqlMode: "ANSI").setStatements)
        #expect(statements == ["SET autocommit = 1, sql_safe_updates = 0, foreign_key_checks = 1, unique_checks = 1, sql_mode = 'ANSI'",
                               "SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED"])
        let start = MySQLClientSignInTests.setUp
        #expect(MySQLConnectionFactory.setupStatements(MySQLProfile()) == [start])
        #expect(MySQLConnectionFactory.setupStatements(MySQLProfile(sessionTimeZone: "+00:00", sqlMode: "it's", initStatements: "SET @x = 1; SET @y = 2"))
            == [start + ", time_zone = '+00:00', sql_mode = 'it''s'", "SET @x = 1", "SET @y = 2"])
        let backslash = MySQLSessionOptions(sqlMode: "ANSI", timeZone: "a\\b")
        #expect(backslash.setStatements.last == "SET time_zone = 'a\\\\b'")
        #expect(backslash.setStatements(backslashEscapes: false).last == "SET time_zone = 'a\\b'", "NO_BACKSLASH_ESCAPES keeps one backslash")
        #expect(MySQLConnectionFactory.setupStatements(MySQLProfile(isReadOnly: true)) == [start + ", transaction_read_only = ON"])
        let zone = MySQLProfile(sessionTimeZone: "a\\b")
        #expect(MySQLConnectionFactory.setupStatements(zone) == [start + ", time_zone = 'a\\\\b'"])
        #expect(MySQLConnectionFactory.setupStatements(zone, backslashEscapes: false) == [start + ", time_zone = 'a\\b'"], "NO_BACKSLASH_ESCAPES")
    }

    @Test("Refused sign-ins read as sentences: a wrong password, an IAM token, a missing database, TLS required, too many connections: catches raw server errors")
    func signInSentences() {
        func words(_ code: Int, _ signIn: MySQLSignIn? = nil) -> DatabaseError {
            MySQLSignInWords.refusal(MySQLServerError(code: code, message: "raw"), user: "jane", database: "shop", place: "db:3306", signIn: signIn)
        }
        #expect(words(1045) == .configuration(message: "db:3306 refused the sign-in as jane: the password is wrong, or the account can’t sign in from this Mac."))
        let iam = MySQLSignIn(method: .iam(user: "jane", host: "db", port: 3306, region: "us-east-1",
                                           credentials: AWSCredentials(accessKeyID: "AKIAEXAMPLE", secretAccessKey: "x")))
        guard case .configuration(let iamMessage) = words(1045, iam) else { Issue.record("IAM refusal"); return }
        #expect(iamMessage.contains("refused the IAM token for jane"))
        #expect(words(1049) == .configuration(message: "The database “shop” doesn’t exist on db:3306. Check the connection’s database."))
        guard case .configuration(let tls) = words(3159) else { Issue.record("3159"); return }
        #expect(tls.contains("takes only TLS connections"))
        guard case .connection(let blocked) = words(1129) else { Issue.record("1129"); return }
        #expect(blocked.contains("TRUNCATE TABLE performance_schema.host_cache") && !blocked.contains("FLUSH HOSTS"), "MySQL 8.4 has no FLUSH HOSTS")
        guard case .connection = words(1040) else { Issue.record("1040 is the server being busy"); return }
        guard case .connection(let other) = words(9999) else { Issue.record("other"); return }
        #expect(other.contains("raw (error 9999)"))
    }

    @Test("Errors people get stuck on carry advice on Aurora: local files off (in the instance’s DB parameter group), a privilege Aurora’s master user lacks: catches raw refusals, or local_infile sent to the cluster’s parameter group")
    func explainedErrorsOnAurora() {
        let localFiles = MySQLRunOperation.explained(MySQLErrorPacket(code: 3948, sqlState: "42000", message: "Loading local data is disabled"), allowsLocalFiles: true,
                                                     isAurora: true)
        #expect(localFiles.hint?.contains("local_infile") == true && localFiles.hint?.contains("instance’s DB parameter group") == true)
        #expect(localFiles.hint?.contains("cluster") == false)
        let off = MySQLRunOperation.explained(MySQLErrorPacket(code: 3948, message: "x"), allowsLocalFiles: false, isAurora: true)
        #expect(off.hint?.contains("connection’s settings") == true)
        let privilege = MySQLRunOperation.explained(MySQLErrorPacket(code: 1227, sqlState: "42000", message: "Access denied; you need SUPER"), allowsLocalFiles: true,
                                                    isAurora: true)
        #expect(privilege.hint?.contains("parameter group") == true)
        #expect(MySQLRunOperation.explained(MySQLErrorPacket(code: 1146, message: "x"), allowsLocalFiles: true, isAurora: true).hint == nil)
    }

    @Test("Errors a fresh MySQL install trips over carry MySQL’s own advice and never Aurora’s: local files (SET PERSIST), the privilege 1227 names, another account’s connection, functions under the binary log, a plug-in that isn’t loaded: catches Aurora’s parameter groups offered on MySQL")
    func explainedErrorsOnMySQL() {
        func hint(_ code: Int, _ message: String, allowsLocalFiles: Bool = true) -> String {
            MySQLRunOperation.explained(MySQLErrorPacket(code: code, sqlState: "HY000", message: message), allowsLocalFiles: allowsLocalFiles, account: "jane@%",
                                        isAurora: false).hint ?? ""
        }
        let words = [
            hint(3948, "Loading local data is disabled; this must be enabled on both the client and server sides"),
            hint(1227, "Access denied; you need (at least one of) the SUPER or SYSTEM_VARIABLES_ADMIN privilege(s) for this operation"),
            hint(1095, "You are not owner of thread 42"),
            hint(1418, "This function has none of DETERMINISTIC, NO SQL, or READS SQL DATA in its declaration and binary logging is enabled"),
            hint(1419, "You do not have the SUPER privilege and binary logging is enabled (you *might* want to use the less safe log_bin_trust_function_creators variable)"),
            hint(1524, "Plugin 'mysql_native_password' is not loaded"),
            hint(1290, "The MySQL server is running with the --super-read-only option so it cannot execute this statement"),
        ]
        #expect(words[0] == "The server doesn’t take LOAD DATA LOCAL INFILE: its local_infile setting is off, as it is by default. An administrator can turn it on with SET PERSIST local_infile = ON (which needs SYSTEM_VARIABLES_ADMIN).")
        #expect(words[1] == "The account lacks SYSTEM_VARIABLES_ADMIN (or SUPER), which this statement needs. An administrator can grant it with GRANT SYSTEM_VARIABLES_ADMIN ON *.* TO `jane`@`%`.")
        #expect(words[2].contains("CONNECTION_ADMIN (or SUPER)") && words[2].hasSuffix("with GRANT CONNECTION_ADMIN ON *.* TO `jane`@`%`."))
        #expect(words[3].contains("DETERMINISTIC, NO SQL or READS SQL DATA") && words[3].contains("SET PERSIST log_bin_trust_function_creators = ON"))
        #expect(words[4].hasPrefix("The binary log is on, so making or changing a stored function or trigger needs SUPER, which this account doesn’t have."))
        #expect(words[4].contains("SET PERSIST log_bin_trust_function_creators = ON") && words[4].contains("DETERMINISTIC, NO SQL or READS SQL DATA"))
        #expect(words[5].contains("MySQL 8.4 turns it off by default, and MySQL 9.0 removed it") && words[5].contains("caching_sha2_password"))
        #expect(words[6].contains("read_only or super_read_only"))
        for word in words {
            #expect(!word.contains("Aurora") && !word.contains("parameter group") && !word.contains("rds_"), "\(word)")
        }
        #expect(hint(1227, "Access denied; you need (at least one of) the RELOAD privilege(s) for this operation")
            == "The account lacks RELOAD, which this statement needs. An administrator can grant it with GRANT RELOAD ON *.* TO `jane`@`%`.")
        #expect(hint(1524, "Plugin 'authentication_ldap_sasl' is not loaded").contains("authentication_ldap_sasl"))
        #expect(MySQLAdvice.privileges(in: "Access denied; you need (at least one of) the SUPER, SYSTEM_VARIABLES_ADMIN or SESSION_VARIABLES_ADMIN privilege(s) for this operation")
            == ["SUPER", "SYSTEM_VARIABLES_ADMIN", "SESSION_VARIABLES_ADMIN"])
        // An option of a role’s grant isn’t a privilege to grant, and an account that isn’t known yet isn’t named.
        #expect(hint(1227, "Access denied; you need (at least one of) the WITH ADMIN, ROLE_ADMIN, SUPER privilege(s) for this operation")
            == "The account lacks ROLE_ADMIN (or SUPER), which this statement needs. An administrator can grant it with GRANT ROLE_ADMIN ON *.* TO `jane`@`%`.")
        #expect(MySQLAdvice.missingPrivilege("Access denied; you need (at least one of) the RELOAD privilege(s) for this operation", account: "", isAurora: false)
            == "The account lacks RELOAD, which this statement needs. An administrator can grant it.")
        #expect(MySQLAdvice.grant("PROCESS", to: "o`connor@work@10.0.%") == " with GRANT PROCESS ON *.* TO `o``connor@work`@`10.0.%`")
        // On Aurora the same errors name its own ways.
        let aurora1419 = MySQLRunOperation.explained(MySQLErrorPacket(code: 1419, message: "You do not have the SUPER privilege and binary logging is enabled"),
                                                     allowsLocalFiles: true, isAurora: true).hint ?? ""
        #expect(aurora1419.contains("Amazon Aurora’s master user") && aurora1419.contains("parameter group"))
    }

    @Test("Aurora connections wait longer for a greeting than plain MySQL ones: catches a serverless wake-up cut off by the connect timeout")
    func greetingLimits() {
        let connector = MySQLConnector(appVersion: "test")
        #expect(connector.greetingLimit(MySQLProfile(kind: .auroraMySQL, host: "x"), host: "x") == .seconds(90))
        #expect(connector.greetingLimit(MySQLProfile(host: "db.abc123.us-east-1.rds.amazonaws.com"), host: "db.abc123.us-east-1.rds.amazonaws.com") == .seconds(30))
        #expect(connector.greetingLimit(MySQLProfile(host: "db.example.com"), host: "db.example.com") == .seconds(30))
        #expect(connector.greetingLimit(MySQLProfile(host: "db", connectTimeoutSeconds: 120), host: "db") == .seconds(120))
        #expect(MySQLConnector.connectTimeout(MySQLProfile(connectTimeoutSeconds: 0)) == nil)
        #expect(MySQLConnector.connectTimeout(MySQLProfile(connectTimeoutSeconds: 1)) == .seconds(2))
        #expect(MySQLConnector.commandTimeout(MySQLProfile(commandTimeoutSeconds: 0)) == nil)
    }

    @Test("IAM tokens are reused for ten minutes per endpoint, user and keys, and made again when asked: catches a token per connection or one kept too long")
    func tokenCache() {
        let cache = MySQLIAMTokenCache()
        let keys = AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = cache.token(host: "db.abc.us-east-1.rds.amazonaws.com", port: 3306, user: "jane", region: "us-east-1", credentials: keys, now: start)
        let again = cache.token(host: "DB.abc.us-east-1.rds.amazonaws.com", port: 3306, user: "jane", region: "us-east-1", credentials: keys,
                                now: start.addingTimeInterval(599))
        #expect(again == first)
        let later = cache.token(host: "db.abc.us-east-1.rds.amazonaws.com", port: 3306, user: "jane", region: "us-east-1", credentials: keys,
                                now: start.addingTimeInterval(601))
        #expect(later != first)
        let fresh = cache.token(host: "db.abc.us-east-1.rds.amazonaws.com", port: 3306, user: "jane", region: "us-east-1", credentials: keys,
                                now: start.addingTimeInterval(602), fresh: true)
        #expect(fresh != later)
        let other = cache.token(host: "db.abc.us-east-1.rds.amazonaws.com", port: 3306, user: "joe", region: "us-east-1", credentials: keys,
                                now: start.addingTimeInterval(602))
        #expect(other.contains("DBUser=joe"))
        #expect(first.hasPrefix("db.abc.us-east-1.rds.amazonaws.com:3306/?Action=connect&DBUser=jane&"))
    }
}
