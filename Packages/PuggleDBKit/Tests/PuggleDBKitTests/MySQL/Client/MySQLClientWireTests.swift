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

    // MARK: Values

    @Test("Text-protocol values: binary strings as 0x…, BIT as its bits, JSON as text whatever its character set, values cut at the limit: catches bytes shown as text")
    func textValues() {
        let blob = MySQLColumnDefinition(name: "b", characterSetID: MySQLCharacterSet.binaryID, type: .blob)
        #expect(MySQLClientValues.text(fromTextProtocol: [0xCA, 0xFE], column: blob, limit: nil).text == "0xCAFE")
        #expect(MySQLClientValues.text(fromTextProtocol: [1, 2, 3], column: blob, limit: 2) == ("0x0102", true))
        let bit = MySQLColumnDefinition(name: "bt", characterSetID: MySQLCharacterSet.binaryID, columnLength: 10, type: .bit)
        #expect(MySQLClientValues.text(fromTextProtocol: [0x02, 0xAA], column: bit, limit: nil).text == "1010101010")
        let json = MySQLColumnDefinition(name: "j", characterSetID: MySQLCharacterSet.binaryID, type: .json)
        #expect(MySQLClientValues.text(fromTextProtocol: Array(#"{"a": 1}"#.utf8), column: json, limit: nil).text == #"{"a": 1}"#)
        let number = MySQLColumnDefinition(name: "n", characterSetID: MySQLCharacterSet.binaryID, type: .longLong)
        #expect(MySQLClientValues.text(fromTextProtocol: Array("-42".utf8), column: number, limit: 1).text == "-42", "numbers are never cut")
        let text = MySQLColumnDefinition(name: "t", type: .varString)
        #expect(MySQLClientValues.text(fromTextProtocol: Array("héllo".utf8), column: text, limit: 2) == ("hé", true))
        #expect(MySQLClientValues.text(fromTextProtocol: nil, column: text, limit: nil).text == nil)
    }

    @Test("Binary-protocol values read as the text protocol writes them: signed and unsigned integers, dates, times past 24 hours, fractional seconds by the column’s digits: catches wrong signs or digits")
    func binaryValues() throws {
        func value(_ bytes: [UInt8], _ type: MySQLFieldType, flags: MySQLColumnFlags = [], decimals: UInt8 = 0) throws -> String? {
            try MySQLClientValues.text(fromBinaryProtocol: bytes, column: MySQLColumnDefinition(name: "v", type: type, flags: flags, decimals: decimals), limit: nil).text
        }
        #expect(try value([0xFF], .tiny) == "-1")
        #expect(try value([0xFF], .tiny, flags: .unsigned) == "255")
        #expect(try value([0x00, 0x80], .short) == "-32768")
        #expect(try value([UInt8](repeating: 0xFF, count: 8), .longLong, flags: .unsigned) == "18446744073709551615")
        #expect(try value([0xEA, 0x07], .year) == "2026")
        #expect(try value([0xEA, 0x07, 12, 1], .date) == "2026-12-01")
        #expect(try value([], .date) == "0000-00-00")
        #expect(try value([0xEA, 0x07, 12, 1, 10, 20, 30], .dateTime, decimals: 3) == "2026-12-01 10:20:30.000")
        #expect(try value([0xEA, 0x07, 12, 1, 10, 20, 30, 0x40, 0xE2, 0x01, 0x00], .dateTime, decimals: 6) == "2026-12-01 10:20:30.123456")
        #expect(try value([1, 34, 0, 0, 0, 22, 59, 59], .time) == "-838:59:59")
        #expect(try value([0, 0, 0, 0, 0, 1, 2, 3, 0x01, 0, 0, 0], .time, decimals: 6) == "01:02:03.000001")
        #expect(try value(Array((1.5 as Float).bitPattern.littleEndianBytes), .float) == "1.5")
        #expect(try value(Array((0.1 as Double).bitPattern.littleEndianBytes), .double) == "0.1")
        #expect(try value(Array((1e20 as Double).bitPattern.littleEndianBytes), .double) == "1e20")
        #expect(throws: MySQLProtocolError.self) { _ = try value([1, 2, 3], .long) }
    }

    @Test("Result columns get MySQL’s type names and categories: catches DECIMAL or TEXT reported as something else")
    func columnTypes() {
        func type(_ column: MySQLColumnDefinition) -> RelationalColumnType { MySQLClientValues.columnType(for: column) }
        #expect(type(MySQLColumnDefinition(name: "i", type: .long, flags: [.unsigned])).name == "int unsigned")
        #expect(type(MySQLColumnDefinition(name: "d", columnLength: 12, type: .newDecimal, decimals: 2)).name == "decimal(10,2)")
        #expect(type(MySQLColumnDefinition(name: "d", columnLength: 12, type: .newDecimal, decimals: 2)).category == .decimal)
        #expect(type(MySQLColumnDefinition(name: "t", type: .dateTime, decimals: 6)).name == "datetime(6)")
        #expect(type(MySQLColumnDefinition(name: "v", characterSetID: 63, type: .varString)).category == .binary)
        #expect(type(MySQLColumnDefinition(name: "v", type: .varString)).category == .text)
        #expect(type(MySQLColumnDefinition(name: "e", type: .string, flags: [.enumeration])).category == .enumeration)
        #expect(type(MySQLColumnDefinition(name: "x", columnLength: 262_140, type: .blob)).name == "mediumtext")
        #expect(type(MySQLColumnDefinition(name: "j", characterSetID: 63, type: .json)).category == .json)
        #expect(type(MySQLColumnDefinition(name: "i", type: .long)).nativeID == "3:0:45")
    }

    @Test("Parameters go as strings, binary ones written 0x… as bytes, NULL as nothing: catches a value sent in the wrong form")
    func parameters() throws {
        let string = try MySQLClientValues.parameter("it’s", type: nil)
        #expect(string.type == .varString)
        #expect(string.data == [UInt8(Array("it’s".utf8).count)] + Array("it’s".utf8))
        let binary = try MySQLClientValues.parameter("0xCAFE", type: RelationalColumnType(name: "blob", category: .binary))
        #expect(binary.type == .blob)
        #expect(binary.data == [2, 0xCA, 0xFE])
        let null = try MySQLClientValues.parameter(nil, type: nil)
        #expect(null.type == .null)
        #expect(null.data == nil)
        #expect(MySQLClientValues.hexBytes("0xABC") == nil)
        #expect(MySQLClientValues.hexBytes("CAFE") == nil)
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

    @Test("Session settings join into one SET, with the isolation level apart: catches a SET the server can’t read")
    func combinesSessionSettings() {
        let statements = MySQLClientConnection.combined(MySQLSessionOptions(isolationLevel: .readCommitted, sqlMode: "ANSI").setStatements)
        #expect(statements == ["SET autocommit = 1, sql_safe_updates = 0, foreign_key_checks = 1, unique_checks = 1, sql_mode = 'ANSI'",
                               "SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED"])
        #expect(MySQLConnectionFactory.setupStatements(MySQLProfile(sessionTimeZone: "+00:00", sqlMode: "it's", initStatements: "SET @x = 1; SET @y = 2"))
            == ["SET time_zone = '+00:00', sql_mode = 'it''s'", "SET @x = 1", "SET @y = 2"])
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
        guard case .connection = words(1040) else { Issue.record("1040 is the server being busy"); return }
        guard case .connection(let other) = words(9999) else { Issue.record("other"); return }
        #expect(other.contains("raw (error 9999)"))
    }

    @Test("Errors people get stuck on carry advice: local files off, a privilege Aurora’s master user lacks: catches raw refusals")
    func explainedErrors() {
        let localFiles = MySQLRunOperation.explained(MySQLErrorPacket(code: 3948, sqlState: "42000", message: "Loading local data is disabled"), allowsLocalFiles: true)
        #expect(localFiles.hint?.contains("local_infile") == true)
        let off = MySQLRunOperation.explained(MySQLErrorPacket(code: 3948, message: "x"), allowsLocalFiles: false)
        #expect(off.hint?.contains("connection’s settings") == true)
        let privilege = MySQLRunOperation.explained(MySQLErrorPacket(code: 1227, sqlState: "42000", message: "Access denied; you need SUPER"), allowsLocalFiles: true)
        #expect(privilege.hint?.contains("parameter group") == true)
        #expect(MySQLRunOperation.explained(MySQLErrorPacket(code: 1146, message: "x"), allowsLocalFiles: true).hint == nil)
    }

    @Test("Aurora connections wait longer for a greeting than plain MySQL ones: catches a serverless wake-up cut off by the connect timeout")
    func greetingLimits() {
        let connector = MySQLConnector(appVersion: "test")
        #expect(connector.greetingLimit(MySQLProfile(kind: .auroraMySQL, host: "x"), host: "x") == .seconds(90))
        #expect(connector.greetingLimit(MySQLProfile(host: "db.abc123.us-east-1.rds.amazonaws.com"), host: "db.abc123.us-east-1.rds.amazonaws.com") == .seconds(90))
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

private extension FixedWidthInteger {
    var littleEndianBytes: [UInt8] {
        withUnsafeBytes(of: self.littleEndian) { Array($0) }
    }
}
